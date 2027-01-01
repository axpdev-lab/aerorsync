# Contributing

## Clean-room rule

The rsync source code may be read as a **protocol reference**: the wire
format (bytes on wire, handshake sequence, file-list format) is an interface
specification. **Copying rsync source code into this crate is forbidden.**
This is the same rule stated in the crate README and in `LICENSING.md`.

The claim is about the protocol only. An extraction or re-emission of these
files is a mechanical copy, a build step, not an independent
re-implementation.

## Developer Certificate of Origin

Every commit must carry a `Signed-off-by` line certifying the
[DCO](https://developercertificate.org/):

```
Signed-off-by: Your Name <you@example.com>
```

## Commit messages

Conventional Commits, imperative mood, lowercase type and scope, for example
`feat(sync): add filter subset support`. No emojis. Reference issues where
relevant.

## Tests

Run `cargo fmt --all -- --check`, `cargo check --workspace --all-targets`,
`cargo clippy --workspace --all-targets -- -D warnings -A dead_code` and
`cargo test --workspace` before opening a pull request (`-A dead_code` covers
internal entry points called by the AeroFTP adapter until the public API
facade is finalized). The frozen-transcript oracle tests must actually run: a
green suite that skipped them proves nothing.
