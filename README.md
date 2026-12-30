![aerorsync](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/banner.jpg)

[![CI](https://github.com/axpdev-lab/aerorsync/actions/workflows/ci.yml/badge.svg)](https://github.com/axpdev-lab/aerorsync/actions/workflows/ci.yml)
[![license: MPL-2.0](https://img.shields.io/badge/license-MPL--2.0-blue)](LICENSE-MPL-2.0)
[![license: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue)](LICENSE-GPL-3.0)

> **Status: `0.1.0`, not yet published on crates.io.**
>
> | Supported | Not yet |
> |---|---|
> | Single-file delta transfer, both directions | Upload of a tree |
> | Tree download (`AerorsyncDriver::drive_download_tree`) | Hard links: an entry that needs one is refused by name |
> | Stock `rsync --server`, protocol 31, over SSH | Peers below protocol 31 (rsync older than 3.1.0) |
> | Literals compressed with `zstd` or `zlibx`, or sent raw | `lz4` and plain `zlib` |
> | Checksums `xxh128 xxh3 xxh64 md5 md4`, `sha1` on request | Filter rules and delete propagation |
> | `user.*` xattrs on Unix, POSIX access ACLs on Linux | Default ACLs of directories, owner and group, devices |
>
> See [Limitations and roadmap](#limitations-and-roadmap).

## What it is

`aerorsync` is a native Rust implementation of the rsync wire protocol 31,
client side, over an SSH channel. It interoperates with stock
`rsync --server` 3.2.7 and is written from wire transcripts captured from
real rsync sessions: no rsync binary is invoked and no rsync source code is
copied (see `aerorsync/LICENSING.md` and `CONTRIBUTING.md` for the clean-room rule).

Note: the crate links C dependencies (`ssh2` with vendored OpenSSL, `zstd`,
`acl-sys` on Linux); "native Rust" refers to the protocol implementation.

## Installation

The crate is not on crates.io yet. From a checkout:

```toml
[dependencies]
aerorsync = { path = "aerorsync" }
```

## Library usage

```rust,no_run
use std::path::Path;

use aerorsync::aerorsync::engine_adapter::CurrentDeltaSyncBridge;
use aerorsync::aerorsync::events::CollectingSink;
use aerorsync::aerorsync::native_driver::AerorsyncDriver;
use aerorsync::aerorsync::remote_command::RemoteCommandSpec;
use aerorsync::aerorsync::russh_session_transport::RusshSessionTransport;
use aerorsync::aerorsync::ssh_transport::{SshHostKeyPolicy, SshTransportConfig};
use aerorsync::aerorsync::transport::CancelHandle;
use aerorsync::aerorsync::tree_driver::{EntryResult, TreeDownloadOptions};
use aerorsync::aerorsync::types::AerorsyncError;

#[tokio::main]
async fn main() -> Result<(), AerorsyncError> {
    // The server's host key, pinned: SHA-256 of the key, in hex.
    let server = SshHostKeyPolicy::PinnedFingerprintSha256 {
        sha256_hex: "<64 hex digits>".into(),
    };
    let config = SshTransportConfig::new("example.org", "me", "/home/me/.ssh/id_ed25519", server);
    let transport = RusshSessionTransport::connect(config).await?;
    let mut driver = AerorsyncDriver::new(transport, CancelHandle::inert());

    // The trailing slash means the contents of the directory, as in rsync.
    // What is already in ./photos is the basis: only the changes travel.
    let outcome = driver
        .drive_download_tree(
            RemoteCommandSpec::download("/srv/photos/"),
            Path::new("photos"),
            TreeDownloadOptions::default(),
            &CurrentDeltaSyncBridge::new(),
            &mut CollectingSink::default(),
        )
        .await?;

    // `Ok` means the walk completed, not that every entry did.
    let failed = outcome
        .results
        .iter()
        .filter(|(_, result)| !matches!(result, EntryResult::Committed))
        .count();
    println!("{} entries, {failed} not downloaded", outcome.results.len());
    println!("remote I/O error flags: {}", outcome.io_error);
    for warning in &outcome.warnings {
        println!("warning: {warning}");
    }
    Ok(())
}
```

Single files go through `drive_upload_through_delta_streaming` and
`drive_download_through_delta_streaming`, each followed by `finish_session`:
`bench/src/main.rs` is a small client for both, and publishes a download only
once the session has ended well.

## How it works

### Rolling weak checksum

Each file is split into fixed-size blocks. Every block gets a 32-bit rolling
checksum built from two 16-bit accumulators over **signed** bytes
(`delta_engine.rs:46-70`):

```math
a = \sum_{i=0}^{n-1} s(b_i), \qquad b = \sum_{i=0}^{n-1} (n-i)\, s(b_i), \qquad s(b) = (b \bmod 256) \text{ reinterpreted as } i8
```

```math
\text{value} = (b \bmod 65536) \cdot 65536 + (a \bmod 65536)
```

When the comparison window slides one byte, the sums update in O(1)
(`delta_engine.rs:73-82`):

```math
a' = a + s(b_{\text{new}}) - s(b_{\text{old}}), \qquad
b' = b + a' - n \cdot s(b_{\text{old}})
```

Tests: `test_rolling_checksum`, `test_rolling_checksum_roll`,
`assert_streaming_matches_bulk` in `delta_engine.rs`.

### Block size

The block size adapts to the file size as the square root, clamped
(`delta_engine.rs:23-36`):

```math
B = \operatorname{clamp}\!\left(\lfloor \sqrt{S} \rfloor,\; 512,\; 8192\right)
\quad \text{bytes, for a file of } S \text{ bytes}
```

Test: `test_block_size_computation` (`delta_engine.rs:460`).

### Strong checksum length

Each block signature carries the 32-bit rolling checksum plus the first
`s2length` bytes of a strong digest. The digest algorithm is the one the two
sides negotiate (`xxh128` when both have it); `s2length` is not negotiated,
the side that sends the signatures states it in the header (`SumHead` in
`real_wire.rs`). On a download the crate is that side and uses
rsync's own length for the file and block size, 2 bytes or more; on an upload
the server chooses. A short digest can match a wrong block, and the whole-file
checksum at the end of the stream is what catches it.

### Wire cost model of a delta

For a file of `S` bytes and block size `B`, with `N = \lceil S/B \rceil`
blocks and `s2` the strong length:

```math
\text{signatures} = 16 + N \cdot (4 + s2) \;\text{bytes}
```

The delta stream is a sequence of records. A literal record costs a 2-byte
header plus at most 16383 bytes of payload, compressed with the negotiated
codec. A run of consecutive matched blocks is one record, whatever its length
up to 65536 blocks, and its size depends on the distance from the previous
run and on whether it names one block or more:

```math
\text{delta stream} = \underbrace{C + 2D}_{\text{literal records}} +
\underbrace{\sum_{r} t_r}_{\text{matched runs}} + 1 + 16
\;\text{bytes}, \qquad t_r \in \{1, 3, 5, 7\}
```

where `C` is the compressed literal bytes, `D` the number of literal records
and `r` the matched runs; then one end marker and the 16 bytes of the
whole-file checksum (`xxh128`). The token sizes are those of
`encode_copy_run_record` in `real_wire.rs`. This is the compressed grammar;
when no codec is agreed the stream uses rsync's raw 4-byte tokens instead.
Framing on the multiplexed channel is extra.

## Diagrams

- [Architecture](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/01-architecture.png)
  ([svg](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/01-architecture.svg)):
  module map and the application boundary.
- [Session phases](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/02-session-phases.png)
  ([svg](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/02-session-phases.svg)):
  handshake, segmented file list, delta phases, NDX_DONE counts (S+5 / S+3 / S+4).
- [Incremental recursion](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/03-incremental-recursion.png)
  ([svg](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/03-incremental-recursion.svg)):
  sorted ndx, the parent-dir hole and why missing NDX_DONE stalls the tree.
- [Delta encoding](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/04-delta.png)
  ([svg](https://raw.githubusercontent.com/axpdev-lab/aerorsync/main/docs/img/04-delta.svg)):
  the sliding window, weak then strong check, tokens and literals.

## Tests

Measured on the crate emission of AeroFTP `94378efc1`, v4.3.1 (manifest
`884ef7a91abc0899fd98796049e0662b842fdea1780d2f6d6fc47384d4c2ccb7`),
2026-12-31, `cargo fmt --all -- --check`, `cargo clippy --workspace
--all-targets -- -D warnings -A dead_code` and `cargo test --workspace` on
Linux, all green:

| Suite | Passed | Failed | Ignored |
| --- | --- | --- | --- |
| `aerorsync` lib | 1062 | 0 | 16 |
| `aerorsync-bench` | 0 | 0 | 0 |
| doc-tests | 1 | 0 | 0 |

Most ignored tests are live tests that need the real-rsync harness
(`docker-compose.real-rsync.yml`, ssh keys, `RSNP_TEST_REAL_*` env), which
this repository does not ship yet; the others are manual benchmarks, a memory
acceptance run and byte-dump aids. A further set, compiled only with
`--cfg ci_lane3`, runs against rsync 3.2.7 in Docker; until the harness moves
here, both run in AeroFTP's CI on the same source.

The frozen-transcript oracle tests run everywhere. Their recordings of real
rsync sessions are under `aerorsync/src/aerorsync/capture/artifacts_real/frozen/`: 38
runs in `b0c0/`, 18 in `b1/` (rsync 3.2.7 and 3.1.3) and 5 in `legacy-peer/`.

## Compatibility

- Wire protocol: rsync protocol **31** (negotiated down from the server's
  maximum; protocol 32 servers are supported by negotiation).
- Verified against stock `rsync --server` **3.2.7** (Debian bookworm) in
  both directions, and against **3.1.3**, which has neither `zstd` nor the
  algorithm negotiation, for the `zlibx` path.
- The client announces the compressors `zstd zlibx none` and the checksums
  `xxh128 xxh3 xxh64 md5 md4`: only names it can really drive. `sha1` is
  implemented and has to be asked for.

## Limitations and roadmap

- Tree **upload** is not implemented yet.
- A tree download runs through the driver (`drive_download_tree`); there is
  no higher-level transport wrapper for it yet. Memory use grows with the
  file list.
- A tree download compares the content of every file, as `rsync
  --ignore-times` does: there is no shortcut yet for a file whose size and
  time already match, so repeating a finished download still reads every file
  on both sides.
- Hard links, filter rules and delete propagation are not implemented yet.
- `lz4` and plain `zlib` are not announced and not decoded.

See [CHANGELOG.md](CHANGELOG.md), [SECURITY.md](SECURITY.md),
[CONTRIBUTING.md](CONTRIBUTING.md).

## License

`MPL-2.0 OR GPL-3.0-or-later`. The dual license lets downstream Rust
projects consume the crate under MPL-2.0 while the same files can also
compile into GPL applications; see `aerorsync/LICENSING.md` for the full
rationale.
