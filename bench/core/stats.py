#!/usr/bin/env python3
"""bench/core/stats.py — frame-time / sampling statistics for the A/B harness.

Subcommands (all pure-stdlib):
  stats <file> --units ms|us|pct|hz [--percentiles 10,50,90,99]
      file: one value per line (any whitespace columns)
  jsonl-stats <sample.jsonl> --field gpu_busy_pct --units pct
      JSONL with numeric fields (NA strings are skipped)
  frame-rate <sf-frame-times-ms.txt>
      converts per-frame deltas (ms) to fps: median/min/1%low
"""
import argparse
import json
import statistics
import sys

PERC_DEFAULTS = [10, 50, 90, 99]


def load_values(path):
    vals = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                vals.append(float(line.split()[0]))
            except ValueError:
                continue
    return vals


def load_jsonl_field(path, field):
    vals = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                v = json.loads(line).get(field)
            except (json.JSONDecodeError, AttributeError):
                continue
            if v is None or v == "NA":
                continue
            try:
                vals.append(float(v))
            except (TypeError, ValueError):
                continue
    return vals


def percentile(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    k = (len(s) - 1) * (p / 100.0)
    f, c = int(k), min(int(k) + 1, len(s) - 1)
    return s[f] + (s[c] - s[f]) * (k - f)


def report(vals, units, percs):
    if len(vals) < 2:
        print(f"insufficient data: {len(vals)} values", file=sys.stderr)
        sys.exit(1)
    print(f"n={len(vals)} median={statistics.median(vals):.2f} "
          f"mean={statistics.fmean(vals):.2f} min={min(vals):.2f} max={max(vals):.2f} {units}")
    for p in percs:
        print(f"p{p}={percentile(vals, p):.2f} {units}")


def frame_rate(path):
    deltas = load_values(path)  # ms per frame
    if len(deltas) < 2:
        print("insufficient frame deltas", file=sys.stderr)
        sys.exit(1)
    fps = [1000.0 / d for d in deltas if d > 0]
    if not fps:
        sys.exit(1)
    p1 = percentile(fps, 1)
    print(f"frames={len(deltas)} median_fps={statistics.median(fps):.1f} "
          f"mean_fps={statistics.fmean(fps):.1f} low1pct_fps={p1:.1f}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("stats")
    a.add_argument("file")
    a.add_argument("--units", default="")
    a.add_argument("--percentiles", default=",".join(map(str, PERC_DEFAULTS)))

    a = sub.add_parser("jsonl-stats")
    a.add_argument("file")
    a.add_argument("--field", required=True)
    a.add_argument("--units", default="")
    a.add_argument("--percentiles", default=",".join(map(str, PERC_DEFAULTS)))

    a = sub.add_parser("frame-rate")
    a.add_argument("file")

    args = ap.parse_args()
    if args.cmd == "stats":
        report(load_values(args.file), args.units, [int(x) for x in args.percentiles.split(",")])
    elif args.cmd == "jsonl-stats":
        report(load_jsonl_field(args.file, args.field), args.units,
               [int(x) for x in args.percentiles.split(",")])
    elif args.cmd == "frame-rate":
        frame_rate(args.file)


if __name__ == "__main__":
    main()
