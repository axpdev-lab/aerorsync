# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| `0.1.x` | yes |
| `0.0.x` (reserved placeholder) | no |

## Reporting a vulnerability

Report security issues privately through GitHub: open https://github.com/axpdev-lab/aerorsync/security/advisories/new (repository tab "Security", then "Report a vulnerability").
Do not open a public issue, pull request or discussion for a security report.

Please include:

- the affected version or commit,
- a description of the issue and its impact,
- reproduction steps or a proof of concept,
- whether the issue is reachable through the public API of this crate.

## Scope notes

- SSH host keys are pinned by the caller: this crate does not implement a
  trust-on-first-use policy of its own.
- Environment variables `AEROFTP_RSYNC_CSUM_ALGOS`,
  `AEROFTP_RSYNC_COMPRESS_ALGOS`, `AEROFTP_RSYNC_SERVER_FLAGS` and
  `AEROFTP_WIRE_DUMP_DIR` are still read directly by this crate in `0.1.0`
  (carried over from the AeroFTP module). Callers running in an untrusted
  environment should sanitize them from the process environment; moving them
  to typed crate configuration is planned for a later minor release.
- POSIX metadata privileges (ACL, xattr) are applied only through the opt-in
  policies exposed by the crate; defaults are conservative.
