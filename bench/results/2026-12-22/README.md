# Historical baseline (2026-12-22, pre-v4.3.0): downloads kept pace, uploads lagged

> **Superseded:** these figures were measured on pre-v4.3.0 emission `eac75fc8`
> (AeroFTP `b549e54e0` plus strong-sum length fix `031bcf8f3`). The upload gap
> noted below was subsequently closed before AeroFTP v4.3.0 by PR #1773
> (filling SSH packets with `data_bytes`, `TCP_NODELAY`, and a fast block
> prefilter) and PR #1775 (faster downloads and public `drive_download_tree`).
> Fresh numbers for the v4.3.1 emission are pending the next benchmark pass.

The rule in `bench/README.md` is met: on `delta-down-f100` aerorsync takes 1.25 times rsync's time (limit 1.5), and `f100` takes 1.26 times as long as `f50` (limit 2.2). The download decoder is linear in the data.

50 MiB payload, 5 passes after a discarded one, both engines alternating, wall time in ms, median (min to max). All 170 cells ended with code 0 and every delta result had the SHA-256 of its source.

| Scenario | aerorsync | rsync 3.5.2 | Ratio |
|---|---|---|---|
| download, unchanged (`f0`) | 510 (506 to 549) | 291 (270 to 295) | 1.75 |
| download, 10% changed | 563 (527 to 570) | 335 (317 to 338) | 1.68 |
| download, 50% changed | 725 (717 to 733) | 530 (495 to 545) | 1.37 |
| download, all changed | 913 (908 to 938) | 731 (723 to 763) | 1.25 |
| upload, unchanged (`f0`) | 299 (288 to 300) | 303 (301 to 306) | 0.99 |
| upload, 10% changed | 726 (665 to 809) | 357 (357 to 363) | 2.03 |
| upload, 50% changed | 1138 (1023 to 1182) | 570 (552 to 590) | 2.00 |
| upload, all changed | 1598 (1512 to 1608) | 818 (800 to 840) | 1.95 |
| first upload, no remote copy | 748 (710 to 782) | 433 (418 to 438) | 1.73 |

What the other cells show:

- A download costs aerorsync about 0.2 s more than rsync whatever changed; the cost of the data itself is about the same (`f100` minus `f0`: 403 ms against 440 ms).
- An upload costs about twice as much as soon as 10% has changed. The cause is not known yet.
- For an identical file aerorsync uploads the last, shorter block again (3960 bytes).

**The two sides did not use the same compression.** aerorsync asks for it as AeroFTP does (`-z`), the runner's rsync does not, and the payload is random, so it does not compress. A second series with both settings on both sides (`compression.csv`, 5 passes, hashes checked) gives these ratios with compression on for both, and off for both: upload all changed 1.80 and 1.91, upload 10% changed 1.97 and 1.80, first upload 1.74 and 1.69, download all changed 1.16 and 1.13. The conclusions stand.

Limits: one machine, a container on the same host, no network latency or bandwidth limit, one file size. The byte columns of `runs.csv` are the sender's view for aerorsync and the client's for rsync, so on downloads "sent" and "received" are swapped between the two.

Source: emission `eac75fc8`, AeroFTP `b549e54e0` plus the strong-sum length fix (`031bcf8f3`). It differs from the `aerorsync/` committed on this branch by that fix and its test only.
