#!/usr/bin/env python3
"""bench/core/report.py — turn a run dir into CSVs and a comparison table.

Usage: report.py <run-dir> [workload-stdout-glob] [--metric <name> <parse-expr>]

Reads <run-dir>/out/runs.jsonl (one row per run, emitted by the workload's
wl_collect + core sampling) and the per-run artifact dirs, then writes:
  <run-dir>/out/<workload>.csv     one row per run (existing on-duo format:
                                   columns = workload fields; see 15.2.1.md)
  <run-dir>/out/comparison.md      median/mean per driver side + delta
  <run-dir>/out/sampling.md        GPU busy/clock/temp/power summary per run

Metric rows are added to runs.jsonl by the workload's wl_collect (k=v lines
captured into <tdir>/extra.jsonl and merged here). No magic: whatever keys
wl_collect emits become CSV columns.
"""
import argparse
import csv
import glob
import json
import os
import re
import statistics
import sys


def median(vals):
    return statistics.median(vals) if vals else None


def mean(vals):
    return statistics.fmean(vals) if vals else None


def fmt(v, nd=1):
    if v is None:
        return ""
    return f"{v:.{nd}f}"


def load_jsonl(path):
    rows = []
    if not os.path.exists(path):
        return rows
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows


def summarize_sampling(tdir):
    """Aggregate one run's sample.jsonl into a compact dict."""
    rows = load_jsonl(os.path.join(tdir, "sample.jsonl"))
    if not rows:
        return {}
    def col(name):
        vals = []
        for r in rows:
            v = r.get(name)
            if v is None or (isinstance(v, str) and v.upper() == "NA"):
                continue
            try:
                vals.append(float(v))
            except (TypeError, ValueError):
                pass
        return vals
    out = {"samples": len(rows)}
    for name, key in (("gpu_busy_pct", "gpu_busy_pct"),
                      ("gpu_clk_khz", "gpu_clk_khz"),
                      ("gpu_temp_c", "gpu_temp_c"),
                      ("pwr_current_uA", "pwr_current_uA"),
                      ("pwr_voltage_uV", "pwr_voltage_uV")):
        vals = col(name)
        if not vals:
            continue
        if name == "gpu_temp_c" and max(vals) >= 1000.0:
            vals = [v / 1000.0 for v in vals]  # thermal zone reports mK
        out[key + "_median"] = round(median(vals), 2)
        out[key + "_max"] = round(max(vals), 2)
    return out


def gfxinfo_summary(tdir):
    """Frame-time stats from dumpsys gfxinfo (app-window pipeline)."""
    path = os.path.join(tdir, "gfxinfo.txt")
    if not os.path.exists(path):
        return {}
    text = open(path, encoding="utf-8", errors="replace").read()
    frames = re.search(r"Total frames rendered:\s*(\d+)", text)
    janky = re.search(r"Janky frames:\s*(\d+) \((\d+(?:\.\d+)?)%", text)
    h90 = re.search(r"90th percentile:\s*(\d+)\s*ms", text)
    out = {}
    if frames:
        out["gfxinfo_total_frames"] = int(frames.group(1))
    if janky:
        out["gfxinfo_janky_pct"] = float(janky.group(2))
    if h90:
        out["gfxinfo_p90_ms"] = float(h90.group(1))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("rundir")
    args = ap.parse_args()

    out = os.path.join(args.rundir, "out")
    manifest = {}
    for row in load_jsonl(os.path.join(args.rundir, "manifest.jsonl")):
        manifest.update(row)
    workload = manifest.get("workload", "workload")

    # Collect per-run rows: runs.jsonl (core + workload extras) + per-run dirs.
    base_rows = load_jsonl(os.path.join(out, "runs.jsonl"))
    # runs.jsonl rows are keyed by run (run_index, driver_side); also enrich
    # from per-run artifact dirs (r<N>_<side>).
    run_dirs = {}
    for d in glob.glob(os.path.join(out, "r*_*")):
        m = re.match(r"r(\d+)_([ab])$", os.path.basename(d))
        if m:
            run_dirs[(int(m.group(1)), m.group(2))] = d

    rows = []
    for i, r in enumerate(base_rows, start=1):
        side = r.get("driver_side") or ("a" if i % 2 == 1 else "b")
        idx = int(r.get("run_index") or ((i - 1) // 2) + 1)
        row = {**r, "run_index": idx, "driver_side": side}
        tdir = run_dirs.get((idx, side))
        if tdir:
            row.update(summarize_sampling(tdir))
            row.update(gfxinfo_summary(tdir))
            extra = load_jsonl(os.path.join(tdir, "extra.jsonl"))
            if extra:
                row.update(extra[-1] if len(extra) == 1 else {
                    f"{k}": [e.get(k) for e in extra if k in e]
                    for k in set().union(*[e.keys() for e in extra])})
        rows.append(row)

    if not rows:
        print(f"no runs found under {out}", file=sys.stderr)
        sys.exit(1)

    # --- per-workload CSV (existing on-duo style: one row per run) ---
    cols = ["run_index", "driver_side"]
    for r in rows:
        for k in r:
            if k not in cols and k != "driver_id" and not k.startswith("driver"):
                cols.append(k)
    csv_path = os.path.join(out, f"{workload}.csv")
    with open(csv_path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow(r)

    # --- comparison table: medians per side for every numeric column ---
    def by_side(v):
        return [r.get(v) for r in rows if isinstance(r.get(v), (int, float))]
    numeric = [c for c in cols[2:] if len(by_side(c)) >= 2]

    lines = [
        f"# A/B comparison — {workload}",
        "",
        f"- driver A: {manifest.get('driver_a_id','?')} ({manifest.get('driver_a_ver','')}) sha {str(manifest.get('driver_a_sha',''))[:12]}",
        f"- driver B: {manifest.get('driver_b_id','?')} ({manifest.get('driver_b_ver','')}) sha {str(manifest.get('driver_b_sha',''))[:12]}",
        f"- runs/driver: {len(rows) // 2}",
        "",
        "| metric | A median | B median | B vs A |",
        "|---|---:|---:|---:|",
    ]
    for v in numeric:
        a = [r[v] for r in rows if r["driver_side"] == "a" and isinstance(r.get(v), (int, float))]
        b = [r[v] for r in rows if r["driver_side"] == "b" and isinstance(r.get(v), (int, float))]
        if not a or not b:
            continue
        ma, mb = median(a), median(b)
        delta = (mb - ma) / ma * 100.0 if ma else None
        lines.append(f"| {v} | {fmt(ma, 2)} | {fmt(mb, 2)} | {fmt(delta, 1)}% |")

    comp_path = os.path.join(out, "comparison.md")
    with open(comp_path, "w") as f:
        f.write("\n".join(lines) + "\n")

    # --- sampling summary ---
    s = ["# GPU sampling per run", "", "| run | side | samples | busy% (med/max) | clk MHz (med) | GPU °C (max) |",
         "|---|---|---:|---|---:|---:|"]
    for r in sorted(rows, key=lambda x: (x["run_index"], x["driver_side"])):
        clk = r.get("gpu_clk_khz_median")
        s.append("| {i} | {sd} | {n} | {b} | {c} | {t} |".format(
            i=r["run_index"], sd=r["driver_side"],
            n=r.get("samples", ""),
            b=f"{fmt(r.get('gpu_busy_pct_median'))}/{fmt(r.get('gpu_busy_pct_max'))}",
            c=fmt(clk / 1000.0, 0) if clk else "",
            t=fmt(r.get("gpu_temp_c_max"))))
    with open(os.path.join(out, "sampling.md"), "w") as f:
        f.write("\n".join(s) + "\n")

    print(comp_path)
    print(f"wrote {csv_path}, {comp_path}, sampling.md ({len(rows)} runs)")


if __name__ == "__main__":
    main()
