# Changelog

All notable changes to the `aerorsync` crate are documented here.

## [0.1.0] - Unreleased

First release of the `aerorsync` crate: a native Rust implementation of the
rsync wire protocol 31, client side, over an SSH channel.

### Added

- Single-file delta transfer in both directions and multi-entry tree
  download against stock `rsync --server` 3.2.7 (protocol 31).
- Incremental decoding of the delta stream on download: received bytes are
  scanned once, and the memory held for them is bounded.
- Literals compressed with `zstd` or `zlibx`, and raw literals when the two
  sides share no compressor.
- `user.*` extended attributes on Unix and POSIX access ACLs on Linux, both
  opt-in.
- Rolling weak checksum plus strong block checksums, literal/match token
  encoding, and the incremental-recursion file-list segments used by modern
  rsync.
- Frozen wire-transcript oracle tests captured from real rsync sessions, so
  the protocol implementation is checked byte for byte against the reference
  implementation without copying its source code.
- SSH transport over `russh` and `ssh2`, with caller-pinned host keys and
  `SshTransportConfig::connect_timeout_ms` bounding connect/handshake (`0`
  disables the explicit connect timeout on both legs).

### Security and behavior notes

- On Unix, atomic download temporaries (`write_atomic_chunked`,
  `StreamingAtomicWriter::new`, and `StreamingAtomicWriter::create_exclusive_in`)
  are created and reused with mode `0o600`. When `mode` / `preserve_mode` is
  `None`, the published file intentionally keeps mode `0o600` on Unix rather
  than querying or mutating the process-wide `umask`; callers that want group
  or world read bits pass an explicit mode.
- `RusshRawStream::write_piece` buffers up to `EARLY_BYTES` (16 MiB, twice the
  8 MiB channel window) of unread server output while waiting for write room,
  then stops polling `incoming` so `russh` applies SSH receive-window
  backpressure instead of erroring. Known limit: past 16 MiB of unread output,
  a channel `Close` is not observed until the write gets room, the connection
  ends, or the caller cancels.
