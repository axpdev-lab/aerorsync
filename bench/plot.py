#!/usr/bin/env python3
"""Plot bench runs.csv to SVG using only the Python standard library.

Usage: plot.py <results_dir> [<bytes.svg> [<time.svg>]]
Reads `runs.csv` produced by `bench/run_pilot.sh`:
  scenario,impl,wall_ms,bytes_sent,bytes_received,...,rc,ts_utc
Computes medians per (direction, impl, changed-block fraction) for delta-up-f*
and delta-down-f* scenarios with rc == 0, and emits SVG line charts.
PNG export is a separate inkscape step, see bench/README.md.
"""
from collections import defaultdict
import csv
import re
from statistics import median
import sys
from pathlib import Path

W, H = 800, 480
ML, MR, MT, MB = 80, 150, 36, 50
DELTA_RE = re.compile(r"^delta-(up|down)-f(\d+)$")


def read_series(results_dir: Path):
    csv_path = results_dir / "runs.csv"
    if not csv_path.is_file():
        raise FileNotFoundError(f"missing {csv_path}")

    bytes_buckets = defaultdict(list)
    time_buckets = defaultdict(list)
    with csv_path.open(newline="") as fh:
        for row in csv.DictReader(fh):
            if row.get("rc") != "0":
                continue
            m = DELTA_RE.match(row.get("scenario", ""))
            if not m:
                continue
            direction, pct = m.group(1), float(m.group(2))
            impl = row.get("impl", "")
            if impl not in ("aero", "rsync"):
                continue
            key = (direction, impl, pct)
            wall = row.get("wall_ms", "")
            if wall:
                time_buckets[key].append(float(wall))
            sent = row.get("bytes_sent", "")
            recv = row.get("bytes_received", "")
            if sent and recv:
                bytes_buckets[key].append(float(sent) + float(recv))

    bytes_series = defaultdict(list)
    for (direction, impl, pct), vals in bytes_buckets.items():
        bytes_series[(direction, impl)].append((pct, median(vals)))

    time_series = defaultdict(list)
    for (direction, impl, pct), vals in time_buckets.items():
        time_series[(direction, impl)].append((pct, median(vals)))

    return bytes_series, time_series


def svg_line(series, title, y_label, out: Path):
    all_pts = [pt for pts in series.values() for pt in pts]
    if not all_pts:
        return
    xs = [x for x, _ in all_pts]
    ys = [y for _, y in all_pts]
    x0, x1 = min(xs), max(xs) or 1.0
    y0, y1 = 0.0, max(ys) or 1.0

    def px(x):
        return ML + (x - x0) / (x1 - x0 or 1.0) * (W - ML - MR)

    def py(y):
        return H - MB - (y - y0) / (y1 - y0 or 1.0) * (H - MT - MB)

    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" '
        f'font-family="monospace" font-size="12">',
        f'<rect width="{W}" height="{H}" fill="white"/>',
        f'<text x="{(ML + W - MR) / 2:.0f}" y="22" text-anchor="middle" font-size="14">{title}</text>',
        f'<text x="16" y="{(MT + H - MB) / 2:.0f}" text-anchor="middle" '
        f'transform="rotate(-90 16 {(MT + H - MB) / 2:.0f})">{y_label}</text>',
    ]
    for i in range(6):
        gy = MT + i * (H - MT - MB) / 5
        val = y1 - i * (y1 - y0) / 5
        parts.append(f'<line x1="{ML}" y1="{gy:.0f}" x2="{W - MR}" y2="{gy:.0f}" stroke="#ddd"/>')
        parts.append(f'<text x="{ML - 6}" y="{gy + 4:.0f}" text-anchor="end">{val:.0f}</text>')
    for i in range(6):
        gx = ML + i * (W - ML - MR) / 5
        val = x0 + i * (x1 - x0) / 5
        parts.append(f'<text x="{gx:.0f}" y="{H - MB + 18}" text-anchor="middle">{val:.0f}%</text>')

    styles = {
        ("up", "aero"): ("#1f77b4", "", "aerorsync up"),
        ("up", "rsync"): ("#d62728", "", "rsync up"),
        ("down", "aero"): ("#1f77b4", ' stroke-dasharray="6,4"', "aerorsync down"),
        ("down", "rsync"): ("#d62728", ' stroke-dasharray="6,4"', "rsync down"),
    }
    legend_y = MT + 14
    for key in [("up", "aero"), ("up", "rsync"), ("down", "aero"), ("down", "rsync")]:
        pts = sorted(series.get(key, []))
        if not pts:
            continue
        color, dash, label = styles[key]
        coords = " ".join(f"{px(x):.1f},{py(y):.1f}" for x, y in pts)
        parts.append(
            f'<polyline points="{coords}" fill="none" stroke="{color}" stroke-width="2"{dash}/>'
        )
        for x, y in pts:
            parts.append(f'<circle cx="{px(x):.1f}" cy="{py(y):.1f}" r="3" fill="{color}"/>')
        lx = W - MR + 12
        parts.append(
            f'<line x1="{lx}" y1="{legend_y - 4}" x2="{lx + 20}" y2="{legend_y - 4}" '
            f'stroke="{color}" stroke-width="2"{dash}/>'
        )
        parts.append(f'<text x="{lx + 26}" y="{legend_y}">{label}</text>')
        legend_y += 18

    parts.append("</svg>")
    out.write_text("\n".join(parts) + "\n")


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: plot.py <results_dir> [<bytes.svg> [<time.svg>]]")
    d = Path(sys.argv[1])
    outs = [Path(p) for p in sys.argv[2:]] or [Path("measure-bytes.svg"), Path("measure-time.svg")]
    bytes_series, time_series = read_series(d)
    svg_line(bytes_series, "wire bytes vs changed-block fraction", "bytes", outs[0])
    if len(outs) > 1:
        svg_line(time_series, "median wall time vs changed-block fraction", "ms", outs[1])


if __name__ == "__main__":
    main()
