<p align="center">
  <img src="docs/img/banner.jpg" alt="aerorsync: native rsync protocol 31, written in Rust" width="100%" />
</p>

# aerorsync

[![Crates.io](https://img.shields.io/crates/v/aerorsync)](https://crates.io/crates/aerorsync)
[![License: MPL-2.0](https://img.shields.io/badge/license-MPL--2.0-blue)](LICENSE-MPL-2.0)
[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue)](LICENSE-GPL-3.0)

Native Rust implementation of the rsync wire protocol 31.

## Status: reserved namespace

This crate is currently a **reserved placeholder**. The `0.0.x` series
secures the `aerorsync` name on crates.io while the implementation
matures inside [AeroFTP](https://github.com/axpdev-lab/aeroftp), where
it ships as a first-class component of the Aero family (working module
at `src-tauri/src/aerorsync/`).

A first usable public API will land once wire-level parity with stock
`rsync --server` is proven end-to-end. Until then this crate exports no
public items.

## Target scope

- rsync wire protocol 31 over SSH remote-shell
- single-file delta transfer via xxh128 file-level checksum and classic
  `sum_head` / `sum_block` signature phase
- byte-level parity with stock `rsync 3.2.x` / `3.4.x`

Explicitly out of scope for the initial milestones: recursive tree
sync, symlink / hardlink, xattrs, ACL, session reuse, daemon mode.

## Licensing

`MPL-2.0 OR GPL-3.0-or-later`, at your choice. Take aerorsync under [MPL-2.0](LICENSE-MPL-2.0) as a dependency (file-level copyleft: it can be used inside proprietary software, and modifications to aerorsync's own files must be made available under the MPL when you distribute them), or under [GPL-3.0-or-later](LICENSE-GPL-3.0). The same source compiles into AeroFTP, which is GPL-3.0-or-later, and the dual expression keeps both uses consistent. The implementation of the wire protocol is clean-room: no rsync source code is included in this crate. The rsync wire protocol (bytes on wire,
handshake sequence, file-list format) is an interface specification and
not copyrightable subject matter (Sega v. Accolade, Oracle v. Google).

Precedent of independent rsync-named clean-room reimplementations in
different languages: OpenBSD's [`openrsync`](https://github.com/kristapsdz/openrsync)
(2019→, BSD-licensed, default on OpenBSD).

The upstream rsync project (rsync.samba.org) is GPL-3.0-or-later and is
acknowledged as the protocol reference; no affiliation or endorsement
is claimed.

## Sibling crates in the Aero family

- [`aerovault`](https://github.com/axpdev-lab/aerovault): encrypted
  vault format (AES-256-GCM-SIV / Argon2id / AES-KW / HMAC-SHA512)

## Contact

AXP Development Lab, dev@axpdev.it
