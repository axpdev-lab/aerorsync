#!/usr/bin/env bash
# Benchmark runner: runs the scenario matrix of bench/README.md with aerorsync
# and stock rsync side by side against the capture Docker fixture (rsync 3.2.7,
# sshd on loopback port 2234):
#
#   AEROBENCH_CAPTURE_DIR=<dir with b0c0_wire_campaign.py, keys/, workspace/>
#     bench/run_pilot.sh [--keep-stack] [--clean-work]
#
# The capture dir is the aerorsync capture tooling of the AeroFTP repo
# (src-tauri/src/aerorsync/capture in a worktree that carries it); the crate
# repo does not ship the harness yet.
#
# Results land in bench/results/<AEROBENCH_RUN or UTC date>/:
#   env.txt    machine, kernel, docker and rsync versions, crate and
#              AeroFTP SHAs
#   runs.csv   one row per run: scenario, impl, wall_ms, wire counters
#   work/      fixtures, per-cell logs and per-run scratch; KEPT by default
#              so a failed cell leaves its log for diagnosis (--clean-work
#              removes it on success)
#
# Scenarios (pilot = 1 run per cell; the published pass is >=5 runs per cell
# with fresh remote names per run):
#   cold-up-50m        50 MiB incompressible upload, no remote baseline
#   delta-up-f<B>      remote holds v1, upload v2 with B MiB blocks changed
#   delta-down-f<B>    remote holds v2, local baseline is v1, download
#   noop-up/down       identical file and mtime on both sides
#   tree-down-p9       SKIPPED: `aerorsync-bench tree` drives a tree download,
#                      this runner does not time it yet.
set -euo pipefail

CRATE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CAPTURE="${AEROBENCH_CAPTURE_DIR:?set AEROBENCH_CAPTURE_DIR to the capture tooling dir}"
DATE="$(date -u +%F)"
# AEROBENCH_RUN names the run when one day has more than one.
RESULTS="$CRATE_ROOT/bench/results/${AEROBENCH_RUN:-$DATE}"
WORK="$RESULTS/work"
CSV="$RESULTS/runs.csv"
PORT="${B0C0_PORT:-2234}"
SSHE="ssh -i $CAPTURE/keys/id_ed25519 -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR"
REMOTE="testuser@127.0.0.1"
CONTAINER=aeroftp-rsync-b0c0
KEEP_STACK=0
KEEP_WORK=1
MISMATCH=0
for a in "$@"; do
    case "$a" in
        --keep-stack) KEEP_STACK=1 ;;
        --clean-work) KEEP_WORK=0 ;;
        *) echo "unknown flag: $a" >&2; exit 2 ;;
    esac
done

# -lacl link workaround: the crate links `-lacl` on Linux, but hosts without
# libacl1-dev ship only libacl.so.1. When LIBRARY_PATH is unset and
# AEROBENCH_LIBACL_DIR points at a directory containing libacl.so, use it.
if [ -z "${LIBRARY_PATH:-}" ] && [ -n "${AEROBENCH_LIBACL_DIR:-}" ]; then
    export LIBRARY_PATH="$AEROBENCH_LIBACL_DIR"
fi

mkdir -p "$WORK" "$RESULTS"
[ -f "$CSV" ] || echo "scenario,impl,wall_ms,bytes_sent,bytes_received,literal_bytes,matched_bytes,files_delta,files_full_copy,files_skipped,rc,ts_utc" > "$CSV"

stack_call() { python3 - "$CAPTURE" "$1" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import b0c0_wire_campaign as m
getattr(m, sys.argv[2])()
PY
}
cleanup() {
    [ "$KEEP_STACK" = 1 ] || stack_call stack_down || true
    [ "$KEEP_WORK" = 1 ] || rm -rf "$WORK"
}
trap cleanup EXIT

# Pre-flight: a bench compile error must abort before the fixture comes up,
# not surface as a cell failure.
cargo build --release -q -p aerorsync-bench --manifest-path "$CRATE_ROOT/Cargo.toml"

# --- bring the fixture up ----------------------------------------------------
stack_call stack_up
# The capture fixture runs every session behind a recording proxy that, once
# the server has exited, can wait a second before it closes the session. Only
# an engine that waits for that close pays it, so it does not belong in a
# measurement: here the server runs directly.
docker exec -i -u root "$CONTAINER" sh -c 'cat > /opt/rsync-tee/rsync_server_wrapper.sh' <<'WRAP'
#!/usr/bin/env bash
exec /bin/bash -c "$SSH_ORIGINAL_COMMAND"
WRAP
echo "[pilot] fixture up on port $PORT, results in $RESULTS"

# --- environment capture ---------------------------------------------------
{
    echo "date_utc: $(date -u +%FT%TZ)"
    echo "host: $(hostname)"
    echo "kernel: $(uname -srmo)"
    echo "cpu: $(lscpu | awk -F: '/Model name/{gsub(/^ +/,"",$2); print $2}')"
    echo "nproc: $(nproc)"
    echo "load_at_start: $(cat /proc/loadavg)"
    echo "docker: $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo n/a)"
    echo "rsync_client: $(rsync --version | head -1)"
    echo "server_session: direct, without the capture proxy"
    echo "rsync_server: $(docker exec "$CONTAINER" rsync --version 2>/dev/null | sed -n 1p)"
    echo "crate_head: $(git -C "$CRATE_ROOT" rev-parse HEAD 2>/dev/null || echo n/a)"
    echo "crate_changes: $(git -C "$CRATE_ROOT" status --porcelain -- aerorsync bench/src Cargo.lock | wc -l) files not committed"
    echo "emission: $(sha256sum < "$CRATE_ROOT/aerorsync/EMITTED.sha256" | cut -d' ' -f1)"
    echo "aeroftp_capture_head: $(git -C "$CAPTURE" rev-parse HEAD 2>/dev/null || echo n/a)"
    echo "port: $PORT"
} > "$RESULTS/env.txt"

# --- fixtures ---------------------------------------------------------------
# Incompressible 50 MiB payload. A delta variant replaces the first pct% of
# the payload with fresh random bytes: same size, pct% of blocks changed.
PAYLOAD="$WORK/payload-50m.bin"
[ -f "$PAYLOAD" ] || dd if=/dev/urandom of="$PAYLOAD" bs=1M count=50 status=none
TOTAL_BYTES=$((50 * 1048576))
make_variant() { # <percent> <out>
    local nbytes=$((TOTAL_BYTES * $1 / 100)) out=$2
    {
        head -c "$nbytes" /dev/urandom
        tail -c "+$((nbytes + 1))" "$PAYLOAD"
    } > "$out"
}

# Remote side: the container sees the capture workspace at /workspace.
# Directory creation goes through docker exec AS testuser: a root-owned
# directory under /workspace makes the rsync receiver fail with EACCES.
rmkdir() { for d in "$@"; do docker exec -u testuser "$CONTAINER" mkdir -p "/workspace/bench/$d" || return 1; done; }
rput()   { rsync -e "$SSHE" --protocol=31 -a "$1" "$REMOTE:/workspace/bench/$2"; }

export AEROBENCH_SSH_HOST=127.0.0.1 AEROBENCH_SSH_PORT=$PORT AEROBENCH_SSH_USER=testuser
export AEROBENCH_SSH_KEY="$CAPTURE/keys/id_ed25519"
# The built binary, not `cargo run`: cargo's own start-up would count as
# aerorsync's wall time.
AERO=("${CARGO_TARGET_DIR:-$CRATE_ROOT/target}/release/aerorsync-bench")

# Stock rsync comparison commands (same fixture, protocol 31). Match
# aerorsync's negotiated compression by default (`-z`); set
# AEROBENCH_RSYNC_COMPRESS="" to disable compression on the rsync side.
RSYNC_COMPRESS_FLAG="${AEROBENCH_RSYNC_COMPRESS--z}"
rsync_up()   { rsync -e "$SSHE" --protocol=31 -a ${RSYNC_COMPRESS_FLAG:+"$RSYNC_COMPRESS_FLAG"} --stats "$1" "$REMOTE:/workspace/bench/$2"; }
rsync_down() { rsync -e "$SSHE" --protocol=31 -a ${RSYNC_COMPRESS_FLAG:+"$RSYNC_COMPRESS_FLAG"} --stats "$REMOTE:/workspace/bench/$1" "$2"; }

LAST_CELL_RC=0
VERIFY_WANT=""
VERIFY_LOCAL=""
VERIFY_REMOTE=""

run_cell() { # <scenario> <impl:aero|rsync> <cmd...>
    local scenario=$1 impl=$2; shift 2
    local log="$WORK/$scenario-$impl.log" rc=0 wall_ms=0
    local want="$VERIFY_WANT" vlocal="$VERIFY_LOCAL" vremote="$VERIFY_REMOTE"
    VERIFY_WANT=""; VERIFY_LOCAL=""; VERIFY_REMOTE=""
    local t0 t1
    t0=$(date +%s%N)
    "$@" > "$log" 2>&1 || rc=$?
    t1=$(date +%s%N)
    wall_ms=$(( (t1 - t0) / 1000000 ))
    # Validate output integrity before committing the CSV row so a corrupted
    # transfer is never recorded with rc=0 or included in plot.py medians.
    if [ "$rc" = 0 ] && [ -n "$want" ]; then
        local got=""
        if [ -n "$vlocal" ]; then
            got=$(sha256sum < "$vlocal" 2>/dev/null || true)
            if [ "$got" != "$want" ]; then
                echo "[pilot] MISMATCH $vlocal"
                rc=99
                MISMATCH=1
            fi
        elif [ -n "$vremote" ]; then
            got=$(docker exec "$CONTAINER" cat "$vremote" 2>/dev/null | sha256sum || true)
            if [ "$got" != "$want" ]; then
                echo "[pilot] MISMATCH remote $vremote"
                rc=99
                MISMATCH=1
            fi
        fi
    fi
    # Every counter the CSV can carry is declared local: an undeclared
    # c_* would leak the previous cell's value into this row.
    local c_scenario="" c_wall_ms="" c_bytes_sent="" c_bytes_received="" \
        c_literal_bytes="" c_matched_bytes="" c_files_delta="" \
        c_files_full_copy="" c_files_skipped=""
    if [ "$impl" = aero ]; then
        local json
        json=$(grep -o '{.*}' "$log" | tail -1 || true)
        if [ -n "$json" ]; then
            eval "$(python3 - "$json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
for k, v in d.items():
    print(f"c_{k}={v}")
PY
)"
        fi
    elif [ "$impl" = rsync ]; then
        # rsync --stats block: "Total bytes sent: N", "Literal data: N bytes"
        c_bytes_sent=$(awk '/^Total bytes sent:/{gsub(/[.,]/,"",$4); print $4}' "$log")
        c_bytes_received=$(awk '/^Total bytes received:/{gsub(/[.,]/,"",$4); print $4}' "$log")
        c_literal_bytes=$(awk '/^Literal data:/{gsub(/[.,]/,"",$3); print $3}' "$log")
        c_matched_bytes=$(awk '/^Matched data:/{gsub(/[.,]/,"",$3); print $3}' "$log")
    fi
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$scenario" "$impl" "$wall_ms" "${c_bytes_sent:-}" "${c_bytes_received:-}" \
        "${c_literal_bytes:-}" "${c_matched_bytes:-}" "${c_files_delta:-}" \
        "${c_files_full_copy:-}" "${c_files_skipped:-}" "$rc" \
        "$(date -u +%FT%TZ)" >> "$CSV"
    echo "[pilot] $scenario/$impl rc=$rc wall=${wall_ms}ms"
    LAST_CELL_RC=$rc
    return 0
}

# Fixture seeds run through run_cell too: a failed seed lands in runs.csv
# and skips its dependent measurement cells instead of measuring a broken basis.
# Explicit `|| return 1` is required because `run_cell` calls the function on
# the left side of `||`, where Bash disables `set -e`.
# Each side uploads to its own remote name: on a shared one the second side
# finds the first side's result and has nothing left to send.
seed_cold() {
    docker exec -u testuser "$CONTAINER" rm -rf /workspace/bench/cold || return 1
    rmkdir cold || return 1
}
seed_cell() { # <cell> <v2-path>
    local cell=$1 v2=$2
    rmkdir "cells/$cell/up" "cells/$cell/down" || return 1
    rput "$PAYLOAD" "cells/$cell/up/target.bin"       || return 1 # remote basis for upload
    rput "$PAYLOAD" "cells/$cell/up/target-rsync.bin" || return 1 # the same for rsync
    rput "$v2"       "cells/$cell/down/target.bin"    || return 1 # remote v2 for download
}
seed_noop() {
    rmkdir noop || return 1
    rput "$PAYLOAD" "noop/target.bin" || return 1
}

SEED_FAILED=0
PAYLOAD_SHA=$(sha256sum < "$PAYLOAD")

# --- cold upload 50 MiB ------------------------------------------------------
run_cell seed-cold seed seed_cold
if [ "$LAST_CELL_RC" = 0 ]; then
    VERIFY_WANT="$PAYLOAD_SHA"; VERIFY_REMOTE="/workspace/bench/cold/cold.bin"
    run_cell cold-up-50m aero "${AERO[@]}" up "$PAYLOAD" "/workspace/bench/cold/cold.bin"
    VERIFY_WANT="$PAYLOAD_SHA"; VERIFY_REMOTE="/workspace/bench/cold/cold-rsync.bin"
    run_cell cold-up-50m rsync rsync_up "$PAYLOAD" "cold/cold-rsync.bin"
else
    echo "[pilot] skipping cold-up-50m: seed-cold failed (rc=$LAST_CELL_RC)"
    SEED_FAILED=1
fi

# --- delta cells -------------------------------------------------------------
# Remote seeds v1 once per cell; upload pushes v2 content to the same remote
# name so the receiver has a basis. Download pulls the v2 remote file with
# the v1 local baseline beside it.
for pct in 0 1 5 10 25 50 100; do
    cell="f$pct"; v2="$WORK/v2-$cell.bin"
    make_variant "$pct" "$v2"
    want=$(sha256sum < "$v2")
    run_cell "seed-$cell" seed seed_cell "$cell" "$v2"
    if [ "$LAST_CELL_RC" != 0 ]; then
        echo "[pilot] skipping delta-$cell: seed-$cell failed (rc=$LAST_CELL_RC)"
        SEED_FAILED=1
        continue
    fi
    # aerorsync upload: local name is the flist basename; remote_target is
    # the authoritative destination file path.
    VERIFY_WANT="$want"; VERIFY_REMOTE="/workspace/bench/cells/$cell/up/target.bin"
    run_cell "delta-up-$cell" aero "${AERO[@]}" up "$v2" "/workspace/bench/cells/$cell/up/target.bin"
    # stock rsync upload delta: same remote basis, fresh local file
    VERIFY_WANT="$want"; VERIFY_REMOTE="/workspace/bench/cells/$cell/up/target-rsync.bin"
    run_cell "delta-up-$cell" rsync rsync_up "$v2" "cells/$cell/up/target-rsync.bin"
    # aerorsync download delta: baseline = v1 under the local name the
    # receiver expects beside the output
    mkdir -p "$WORK/dl-$cell-aero"
    cp "$PAYLOAD" "$WORK/dl-$cell-aero/target.bin"  # v1 basis, same basename
    VERIFY_WANT="$want"; VERIFY_LOCAL="$WORK/dl-$cell-aero/out.bin"
    run_cell "delta-down-$cell" aero "${AERO[@]}" down \
        "/workspace/bench/cells/$cell/down/target.bin" \
        "$WORK/dl-$cell-aero/out.bin" "$WORK/dl-$cell-aero/target.bin"
    # stock rsync download delta: basis is the destination file itself
    mkdir -p "$WORK/dl-$cell-rsync"
    cp "$PAYLOAD" "$WORK/dl-$cell-rsync/target.bin"
    VERIFY_WANT="$want"; VERIFY_LOCAL="$WORK/dl-$cell-rsync/target.bin"
    run_cell "delta-down-$cell" rsync rsync_down "cells/$cell/down/target.bin" "$WORK/dl-$cell-rsync/"
done

# --- no-op --------------------------------------------------------------------
# rput preserves mtime: identical file and timestamp on both sides.
run_cell seed-noop seed seed_noop
if [ "$LAST_CELL_RC" = 0 ]; then
    VERIFY_WANT="$PAYLOAD_SHA"; VERIFY_REMOTE="/workspace/bench/noop/target.bin"
    run_cell noop-up aero "${AERO[@]}" up "$PAYLOAD" "/workspace/bench/noop/target.bin"
    VERIFY_WANT="$PAYLOAD_SHA"; VERIFY_REMOTE="/workspace/bench/noop/target.bin"
    run_cell noop-up rsync rsync_up "$PAYLOAD" "noop/target.bin"
    mkdir -p "$WORK/noop-dl"
    cp "$PAYLOAD" "$WORK/noop-dl/target.bin"
    VERIFY_WANT="$PAYLOAD_SHA"; VERIFY_LOCAL="$WORK/noop-dl/out.bin"
    run_cell noop-down aero "${AERO[@]}" down \
        "/workspace/bench/noop/target.bin" "$WORK/noop-dl/out.bin" "$WORK/noop-dl/target.bin"
    VERIFY_WANT="$PAYLOAD_SHA"; VERIFY_LOCAL="$WORK/noop-dl/target.bin"
    run_cell noop-down rsync rsync_down "noop/target.bin" "$WORK/noop-dl/"
else
    echo "[pilot] skipping noop: seed-noop failed (rc=$LAST_CELL_RC)"
    SEED_FAILED=1
fi

echo "[pilot] done. CSV: $CSV"
[ "$SEED_FAILED" = 0 ] || { echo "[pilot] FAILED: one or more fixture seeds failed"; exit 1; }
[ "$MISMATCH" = 0 ] || { echo "[pilot] FAILED: a result differs from its source"; exit 1; }
