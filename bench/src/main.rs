// aerorsync-bench: measurement driver for the aerorsync crate.
//
// One subcommand per direction against a stock `rsync --server` reached over
// SSH. The stock-rsync side of each cell is driven by the runner script with
// the system `rsync` binary; this binary only exercises the crate, so the two
// sides stay comparable: same server, same flags family, same fixtures.
//
//   aerorsync-bench up   <local-file> <remote-target>
//   aerorsync-bench down <remote-path>  <local-out> [baseline-file]
//   aerorsync-bench tree <remote-path>  <local-dir>
//
// Connection comes from the environment so the runner script owns the
// endpoint (the capture Docker stack by default):
//   AEROBENCH_SSH_HOST    default 127.0.0.1
//   AEROBENCH_SSH_PORT    default 2234
//   AEROBENCH_SSH_USER    default testuser
//   AEROBENCH_SSH_KEY     path to the private key (required)
//
// Output: one JSON object on stdout with wall time and the session counters
// the driver exposes (`bytes_sent`, `bytes_received`, `literal_bytes`,
// `matched_bytes`, `files_delta`, `files_full_copy`, `files_skipped`).

use std::path::{Path, PathBuf};
use std::time::Instant;

use aerorsync::aerorsync::engine_adapter::{
    BaselineSource, CurrentDeltaSyncBridge, FileBaseline, MemoryBaseline,
};
use aerorsync::aerorsync::events::CollectingSink;
use aerorsync::aerorsync::native_driver::AerorsyncDriver;
use aerorsync::aerorsync::real_wire::FileListEntry;
use aerorsync::aerorsync::remote_command::RemoteCommandSpec;
use aerorsync::aerorsync::russh_session_transport::RusshSessionTransport;
use aerorsync::aerorsync::ssh_transport::SshTransportConfig;
use aerorsync::aerorsync::transport::CancelHandle;
use aerorsync::aerorsync::tree_driver::{EntryResult, TreeDownloadOptions};
use tokio::io::AsyncWriteExt;

fn env_or(var: &str, default: &str) -> String {
    std::env::var(var).unwrap_or_else(|_| default.to_string())
}

fn ssh_config() -> Result<SshTransportConfig, String> {
    let key = std::env::var("AEROBENCH_SSH_KEY")
        .map_err(|_| "AEROBENCH_SSH_KEY must point at the SSH private key".to_string())?;
    let mut config = SshTransportConfig::localhost_test(PathBuf::from(key), 1 << 20);
    config.host = env_or("AEROBENCH_SSH_HOST", "127.0.0.1");
    config.port = env_or("AEROBENCH_SSH_PORT", "2234")
        .parse()
        .map_err(|_| "AEROBENCH_SSH_PORT must be a number".to_string())?;
    config.username = env_or("AEROBENCH_SSH_USER", "testuser");
    Ok(config)
}

async fn connect() -> Result<AerorsyncDriver<RusshSessionTransport>, String> {
    let transport = RusshSessionTransport::connect(ssh_config()?)
        .await
        .map_err(|e| format!("SSH connect to the rsync fixture: {e:?}"))?;
    Ok(AerorsyncDriver::new(transport, CancelHandle::inert()))
}

/// xxh3_128 of the file, streamed: the flist checksum the receiver reads is
/// the same digest `delta_transport_impl` computes for production uploads.
async fn file_xxh128(path: &Path) -> std::io::Result<Vec<u8>> {
    use tokio::io::AsyncReadExt;
    let mut file = tokio::fs::File::open(path).await?;
    let mut hasher = xxhash_rust::xxh3::Xxh3Default::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = file.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.digest128().to_le_bytes().to_vec())
}

fn file_entry(path: &Path, metadata: &std::fs::Metadata, checksum: Vec<u8>) -> FileListEntry {
    const MOD_NSEC: u32 = 1 << 13;
    let mtime = metadata
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    #[cfg(unix)]
    let (mtime_nsec, mode) = {
        use std::os::unix::fs::MetadataExt;
        (
            Some(metadata.mtime_nsec() as i32),
            (metadata.mode() & 0o7777) | 0o100_000,
        )
    };
    #[cfg(not(unix))]
    let (mtime_nsec, mode) = (None, 0o100_644);
    FileListEntry {
        flags: MOD_NSEC,
        path: path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("source.bin")
            .as_bytes()
            .to_vec(),
        size: metadata.len() as i64,
        mtime,
        mtime_nsec,
        mode,
        uid: None,
        uid_name: None,
        gid: None,
        gid_name: None,
        checksum,
        symlink_target: None,
        rdev: None,
        xattrs: None,
        acls: None,
    }
}

fn report(
    label: &str,
    wall: std::time::Duration,
    stats: &aerorsync::aerorsync::types::SessionStats,
) {
    println!(
        "{{\"scenario\":\"{label}\",\"wall_ms\":{},\"bytes_sent\":{},\"bytes_received\":{},\"literal_bytes\":{},\"matched_bytes\":{},\"files_delta\":{},\"files_full_copy\":{},\"files_skipped\":{}}}",
        wall.as_millis(),
        stats.bytes_sent,
        stats.bytes_received,
        stats.literal_bytes,
        stats.matched_bytes,
        stats.files_delta,
        stats.files_full_copy,
        stats.files_skipped,
    );
}

async fn upload(local: &Path, remote: &str) -> Result<(), String> {
    let metadata = tokio::fs::metadata(local)
        .await
        .map_err(|e| format!("stat {local:?}: {e}"))?;
    let checksum = file_xxh128(local)
        .await
        .map_err(|e| format!("hash {local:?}: {e}"))?;
    let entry = file_entry(local, &metadata, checksum);
    let file = tokio::fs::File::open(local)
        .await
        .map_err(|e| format!("open {local:?}: {e}"))?;
    let len = metadata.len();

    let mut driver = connect().await?;
    let mut sink = CollectingSink { events: Vec::new() };
    let adapter = CurrentDeltaSyncBridge::new();
    let spec = RemoteCommandSpec::upload(remote);
    let start = Instant::now();
    driver
        .drive_upload_through_delta_streaming(spec, entry, file, len, &adapter, &mut sink)
        .await
        .map_err(|e| format!("drive_upload: {e:?}"))?;
    driver
        .finish_session(&mut sink)
        .await
        .map_err(|e| format!("finish_session: {e:?}"))?;
    report("up", start.elapsed(), driver.session_stats());
    Ok(())
}

async fn download(remote: &str, out: &Path, baseline: Option<&Path>) -> Result<(), String> {
    // Rebuilt next to `out` and renamed at the end: a session that fails
    // leaves whatever was at `out` alone.
    let mut partial = out.as_os_str().to_owned();
    partial.push(format!(".{}.partial", std::process::id()));
    let partial = PathBuf::from(partial);
    let outcome = download_to(remote, &partial, baseline).await;
    let outcome = match outcome {
        Ok(()) => tokio::fs::rename(&partial, out)
            .await
            .map_err(|e| format!("rename to {out:?}: {e}")),
        Err(e) => Err(e),
    };
    if outcome.is_err() {
        let _ = tokio::fs::remove_file(&partial).await;
    }
    outcome
}

async fn download_to(remote: &str, partial: &Path, baseline: Option<&Path>) -> Result<(), String> {
    // A cold download has an empty basis: the receiver still checks the
    // whole-file checksum the sender reports.
    let mut base: Box<dyn BaselineSource> = match baseline {
        Some(path) => Box::new(
            FileBaseline::open(path)
                .await
                .map_err(|e| format!("baseline {path:?}: {e}"))?,
        ),
        None => Box::new(MemoryBaseline::new(Vec::new())),
    };
    let mut driver = connect().await?;
    let mut sink = CollectingSink { events: Vec::new() };
    let adapter = CurrentDeltaSyncBridge::new();
    let start = Instant::now();
    let mut writer = tokio::fs::File::create_new(partial)
        .await
        .map_err(|e| format!("create {partial:?}: {e}"))?;
    driver
        .drive_download_through_delta_streaming(
            RemoteCommandSpec::download(remote),
            base.as_mut(),
            &mut writer,
            &adapter,
            &mut sink,
        )
        .await
        .map_err(|e| format!("drive_download: {e:?}"))?;
    writer
        .flush()
        .await
        .map_err(|e| format!("flush {partial:?}: {e}"))?;
    driver
        .finish_session(&mut sink)
        .await
        .map_err(|e| format!("finish_session: {e:?}"))?;
    report("down", start.elapsed(), driver.session_stats());
    Ok(())
}

/// Download the tree at `remote` into `out`, which is also the basis. Fails
/// when an entry did or the sender reported an I/O error.
async fn download_tree(remote: &str, out: &Path) -> Result<(), String> {
    let mut driver = connect().await?;
    let start = Instant::now();
    let outcome = driver
        .drive_download_tree(
            RemoteCommandSpec::download(remote),
            out,
            TreeDownloadOptions::default(),
            &CurrentDeltaSyncBridge::new(),
            &mut CollectingSink::default(),
        )
        .await
        .map_err(|e| format!("drive_download_tree: {e:?}"))?;
    report("tree", start.elapsed(), driver.session_stats());
    for warning in &outcome.warnings {
        eprintln!("aerorsync-bench: warning: {warning}");
    }
    let mut failed = 0;
    for (ndx, result) in &outcome.results {
        if !matches!(result, EntryResult::Committed) {
            eprintln!("aerorsync-bench: entry {ndx}: {result:?}");
            failed += 1;
        }
    }
    if failed > 0 || outcome.io_error != 0 {
        return Err(format!(
            "{failed} of {} entries failed, remote I/O error flags {}",
            outcome.results.len(),
            outcome.io_error
        ));
    }
    Ok(())
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let result = match args.get(1).map(String::as_str) {
        Some("up") if args.len() == 4 => {
            upload(Path::new(&args[2]), &args[3]).await
        }
        Some("down") if args.len() == 4 || args.len() == 5 => {
            let baseline = args.get(4).map(|s| s.as_str()).filter(|s| *s != "-");
            download(&args[2], Path::new(&args[3]), baseline.map(Path::new)).await
        }
        Some("tree") if args.len() == 4 => download_tree(&args[2], Path::new(&args[3])).await,
        _ => Err(format!(
            "usage: {} up <local-file> <remote-target> | down <remote-path> <local-out> [baseline-file|-] | tree <remote-path> <local-dir>",
            args[0]
        )),
    };
    if let Err(e) = result {
        eprintln!("aerorsync-bench: {e}");
        std::process::exit(1);
    }
}
