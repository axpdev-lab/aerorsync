# bench: aerorsync measurements

Measurement bench for the `aerorsync` crate, run against stock `rsync
--server` 3.2.7 in the capture Docker container over SSH on loopback.
Every published number carries its data file, captured environment, and the
command that produced it.

## Status

`bench/src/main.rs` drives one file or tree per direction through the public
aerorsync API (`up`/`down`/`tree` subcommands, JSON report on stdout);
`bench/run_pilot.sh` runs the scenario matrix against the capture Docker
fixture and writes `results/<run>/{env.txt,runs.csv,work/}`.

`results/2026-12-22/` holds the historical 5-pass baseline measured before the
upload optimizations in AeroFTP PR #1773 and PR #1775. A fresh pass on the
v4.3.1 emission is pending.

## Building on this host

The emitted crate links `-lacl`, but the host ships `libacl.so.1` without
the `libacl.so` dev symlink (`libacl1-dev` is not installed). Point the
linker at a compat directory before building:

```sh
mkdir -p /tmp/libacl-compat && ln -sf /usr/lib/x86_64-linux-gnu/libacl.so.1 /tmp/libacl-compat/libacl.so
LIBRARY_PATH=/tmp/libacl-compat cargo build --release -p aerorsync-bench
```

`run_pilot.sh` honors `AEROBENCH_LIBACL_DIR`: when `LIBRARY_PATH` is
unset and the variable points at a directory containing the `libacl.so`
symlink, the script exports it as `LIBRARY_PATH`, and the effective
value lands in `env.txt`.

## Planned scenarios

- cold upload, 50 MiB incompressible;
- delta upload and delta download at changed-block fractions
  f in {0, 1, 5, 10, 25, 50, 100} %;
- no-op transfer;
- tree download shaped like capture `p9` (`aerorsync-bench tree`; the pilot
  runner does not time it yet).

Each cell runs with aerorsync and with stock rsync (`--protocol=31 -a
--stats`), same `--server` string. At least 5 runs per cell,
median and min-max; environment captured in `results/<date>/env.txt`, raw
data in `results/<date>/runs.csv` plus per-cell logs under `work/`.

`SessionStats.files_seen`/`files_delta`/`files_full_copy`/`files_skipped`
stay at their defaults on the crate driver: they are populated by the
application adapter layer, not by `AerorsyncDriver`. The CSV columns exist for
parity with that layer and read 0 until a higher-level wrapper populates them.
A tree download does not fill `literal_bytes` and `matched_bytes` either;
`bytes_sent` and `bytes_received` are the client's own, in both directions.

## Closing question for the download decoder (rule written before the runs)

Question: does the incremental delta decoder make a fully changed download
behave like stock rsync's? Before that decoder, a fully changed 50 MiB
download (`delta-down-f100`) took 15569 ms against 1849 ms for rsync.

Rule, on the median of 5 passes after a discarded one, both engines
alternating in every pass: yes if `delta-down-f100` stays within 1.5 times
rsync, and going from `f50` to `f100` (twice the changed data) takes at most
2.2 times as long, so the cost is linear in the data. Every downloaded and
uploaded file must have the SHA-256 of its source.

Earlier pilot runs that ran behind the fixture's recording proxy (which could
hold finished sessions open for a second) or predated the strong-sum length
fix were discarded and removed from the repository; `results/2026-12-22/`
records the direct-server series that answered this question.

## Regenerate the plots

```sh
python3 bench/plot.py bench/results/<date> docs/img/measure-*.svg
```

`plot.py` uses only the Python standard library and writes SVG; the PNG
export goes through inkscape (`--export-type=png --export-dpi=192`).
