#!/usr/bin/env bash
# bench/droiddeck/run-item100-followup.sh — item 100 follow-up, one scripted
# device pass (2026-12-24): the device goes back online, the item-102 worker
# runs first, then this script does everything in order:
#
#   0. preflight  — device reachable; linuxDriver pref == stock DD-Turnip
#                   (restore it if not — the owner's device must end stock)
#   1. Arm A      — one CLEAN run: fresh session + game scene gate (Art of
#                   Rally primary, BALL X PIT fallback — lighter titles per
#                   the 2026-12-24 owner decision; Sifu left the critical
#                   path), full 60 s sample window (GPU sampler / SF / pacing
#                   / gfxinfo), then the FULL session log bundle pulled
#   2. Arm B      — one run that captures the FULL crashed-session bundle
#                   (launcher session.log, guest entries, events.jsonl,
#                   device.txt, diagnostics manifest) + per-run logcat, so the
#                   item-99 SIGSEGV worker gets everything
#   3. restore    — linuxDriver back to stock, device IDLE
#   4. csv        — normalized per-arm metrics.csv + comparison table
#
# Usage:  run-item100-followup.sh <run-dir>
# Env:    release-defaults.env supplies ADB_SERIAL / DROIDDECKCTL / DD_*.
# The B arm's guest crashes at session start (item-99), so arm B is expected
# to FAIL — the failure and its logs are the deliverable. No `set -e`.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=core/common.sh
. "$HERE/../core/common.sh"
# shellcheck source=core/capture.sh
. "$HERE/../core/capture.sh"
# shellcheck source=driver.sh
. "$HERE/driver.sh"          # ddctl, dd_arm_a/b, dd_phase, AB_* (sources release-defaults.env)
# shellcheck source=workloads/light-scene.sh
. "$HERE/workloads/light-scene.sh"   # wl_reset / wl_gate / wl_collect + PRIMARY_ID/FALLBACK_ID

RUN_DIR="${1:?usage: run-item100-followup.sh <run-dir>}"
mkdir -p "$RUN_DIR"
OUT="$RUN_DIR/out"; A_DIR="$OUT/r1_a"; B_DIR="$OUT/r1_b"
DURATION="${AB_DURATION:-60}"
CSV="$RUN_DIR/metrics.csv"
MD="$RUN_DIR/comparison.md"

cleanup() {
  logcat_stop 2>/dev/null || true
  stop_sampler "$OUT" 2>/dev/null || true
}
trap cleanup EXIT

log "=== item100 follow-up -> $RUN_DIR (DURATION=${DURATION}s) ==="

# --- 0. preflight -----------------------------------------------------------------
require_device
phase=$(dd_phase)
log "preflight: session phase=$phase"
cur=$(dd_lndrv)
if [ "$cur" != "$A_LNDRV_ID" ]; then
  warn "preflight: linuxDriver=$cur != stock $A_LNDRV_ID — restoring"
  dd_arm_a || fail "preflight: could not restore stock driver"
fi
if ! dd_idle; then
  warn "preflight: session running — stopping"
  ddctl stop --timeout 180 >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do dd_idle && break; sleep 3; done
fi
dd_idle || fail "preflight: device not IDLE"
echo "preflight: linuxDriver=$A_LNDRV_ID, phase=IDLE" > "$RUN_DIR/preflight.txt"

# --- measurement window (shared by a clean arm-A run and a lucky arm-B run) ------
measure_window() { # <tdir>  — timed capture + pacing + bundle, session must be READY
  local tdir="$1"
  context_snapshot "$tdir" "$DD_PKG"
  start_sampler "$tdir"
  gfxinfo_reset "$DD_PKG"
  sleep "$DURATION"
  stop_sampler "$tdir"
  sf_collect "$tdir"
  gfxinfo_collect "$tdir" "$DD_PKG"
  wl_collect "$tdir"
  ddctl screenshot -o "$tdir/screenshot.png" --display main >/dev/null 2>&1 || true
}

bundle_pull() { # <tdir> — full log bundle of the LATEST session (post-stop)
  local tdir="$1"
  ddctl logs latest "$tdir/session-bundle" \
    && log "bundle -> $tdir/session-bundle ($(find "$tdir/session-bundle" -type f | wc -l) files)" \
    || warn "bundle pull failed"
  if [ -f "$tdir/session-bundle/session.log" ]; then
    grep -am3 "vulkan driver\|draws with imported driver\|GUEST_EXIT\|SIGSEGV\|status 139" \
      "$tdir/session-bundle/session.log" > "$tdir/icd-evidence.txt" 2>/dev/null || true
  fi
}

# --- 1. arm A: one clean run -------------------------------------------------------
log "=== ARM A (stock $A_LNDRV_ID) ==="
T_A0=$(date +%s)
dd_arm_a || fail "arm A: pref set failed"
AB_VERIFY_DRIVER "$A_DRIVER_ID" || fail "arm A: verify failed"
logcat_start "$A_DIR"
A_GATE=ok
wl_reset "$A_DIR" || A_GATE=reset-fail
if [ "$A_GATE" = ok ]; then
  wl_gate "$A_DIR" || A_GATE=scene-fail
fi
if [ "$A_GATE" = ok ]; then
  measure_window "$A_DIR"
else
  warn "arm A gate=$A_GATE — capturing state only (no timed window)"
  ddctl state > "$A_DIR/state.json" 2>/dev/null || true
  ddctl screenshot -o "$A_DIR/screenshot.png" --display main >/dev/null 2>&1 || true
fi
AB_STOP_APP
bundle_pull "$A_DIR"
logcat_stop
T_A1=$(date +%s)
echo "arm=a t0=$T_A0 t1=$T_A1 gate=$A_GATE" >> "$RUN_DIR/times.jsonl"

# --- 2. arm B: one run, capture the crashed session --------------------------------
log "=== ARM B ($B_DRIVER_ID) ==="
T_B0=$(date +%s)
dd_arm_b || fail "arm B: pref set failed"
AB_VERIFY_DRIVER "$B_DRIVER_ID" || fail "arm B: verify failed"
logcat_start "$B_DIR"
B_GATE=ok
B_OUTCOME=""
if ! ddctl start steam --wait --timeout 420 >/dev/null 2>&1; then
  B_OUTCOME="start-failed"
fi
case "$(dd_phase)" in
  READY)
    log "arm B: guest reached READY (driver no longer crashes?) — measuring"
    b_app=""
    for app_id in "$PRIMARY_ID" "$FALLBACK_ID"; do
      if ddctl launch "$app_id" --wait --timeout "${GAME_START_TIMEOUT:-600}" >/dev/null 2>&1; then
        b_app="$app_id"; echo "$app_id" > "$B_DIR/launched-app.txt"; break
      fi
    done
    [ -n "$b_app" ] || B_GATE=launch-fail
    if [ "$B_GATE" = ok ]; then
      wl_gate "$B_DIR" || B_GATE=scene-fail
      [ "$B_GATE" = ok ] && measure_window "$B_DIR"
    fi
    AB_STOP_APP
    [ -n "$B_OUTCOME" ] || B_OUTCOME="ready"
    ;;
  IDLE|NONE) B_OUTCOME="${B_OUTCOME:-guest-died}" ;;
  *)         B_OUTCOME="${B_OUTCOME:-phase-$(dd_phase)}" ;;
esac
ddctl state > "$B_DIR/state.json" 2>/dev/null || true
ddctl screenshot -o "$B_DIR/screenshot.png" --display main >/dev/null 2>&1 || true
AB_STOP_APP
bundle_pull "$B_DIR"
logcat_stop
T_B1=$(date +%s)
echo "arm=b t0=$T_B0 t1=$T_B1 outcome=$B_OUTCOME" >> "$RUN_DIR/times.jsonl"

# --- 3. restore stock ----------------------------------------------------------------
log "=== restore ==="
if dd_arm_a; then
  log "restored: linuxDriver=$A_LNDRV_ID (phase=$(dd_phase))"
else
  warn "RESTORE FAILED — device may be left on $B_DRIVER_ID"
fi

# --- 4. normalized CSV + comparison table --------------------------------------------
python3 - "$A_DIR" "$B_DIR" "$CSV" "$MD" "$RUN_DIR/times.jsonl" <<'PY'
import csv, glob, json, os, re, sys

a_dir, b_dir, csv_p, md_p, times_p = sys.argv[1:6]

def jrows(p):
    if not os.path.isfile(p): return
    for line in open(p):
        line = line.strip()
        if line:
            try: yield json.loads(line)
            except Exception: pass

def f(v):
    try: return float(v)
    except Exception: return None

def stats(vals):
    vals = [v for v in (f(x) for x in vals) if v is not None]
    if not vals: return ("", "")
    return (round(sum(vals) / len(vals), 1), max(vals))

def arm_row(side, d, tline):
    r = dict(arm=side, gate="", session_outcome="", game_app_id="",
             scene_fps="", scene_frames="", scene_cadence_ms="", scene_off_cadence_pct="",
             gpu_busy_avg_pct="", gpu_busy_max_pct="", gpu_clk_avg_khz="", gpu_temp_avg_c="",
             samples_n="", sf_frames="", window_s="",
             switch_start_epoch="", switch_end_epoch="", duration_s="", icd_evidence="")
    for line in open(tline):
        kv = dict(p.split("=", 1) for p in line.split() if "=" in p)
        if kv.get("arm") != side: continue
        r["switch_start_epoch"] = kv.get("t0", "")
        r["switch_end_epoch"] = kv.get("t1", "")
        r["duration_s"] = int(kv["t1"]) - int(kv["t0"]) if kv.get("t0") and kv.get("t1") else ""
        r["gate"] = kv.get("gate", kv.get("outcome", ""))
    for row in jrows(d + "/extra.jsonl"):
        if row.get("game_app_id"): r["game_app_id"] = row["game_app_id"]
        for k, src in (("scene_fps", "scene_fps"), ("scene_frames", "scene_frames"),
                       ("scene_cadence_ms", "scene_cadence_ms"),
                       ("scene_off_cadence_pct", "scene_off_cadence_pct")):
            if src in row: r[k] = row[src]
    busy, clk, temp = [], [], []
    for row in jrows(d + "/sample.jsonl"):
        busy.append(row.get("gpu_busy_pct", ""))
        clk.append(row.get("gpu_clk_khz", ""))
        temp.append(row.get("gpu_temp_c", ""))
    r["samples_n"] = len(busy)
    b_avg, b_max = stats(busy); r["gpu_busy_avg_pct"], r["gpu_busy_max_pct"] = b_avg, b_max
    c_avg, _ = stats(clk);  r["gpu_clk_avg_khz"] = c_avg
    t_avg, _ = stats(temp); r["gpu_temp_avg_c"] = t_avg
    sf = d + "/sf-frame-times-ms.txt"
    r["sf_frames"] = sum(1 for _ in open(sf)) if os.path.isfile(sf) else ""
    # ICD proof + guest crash evidence from the full bundle
    slog = d + "/session-bundle/session.log"
    if os.path.isfile(slog):
        txt = open(slog, errors="replace").read()
        m = re.search(r"(vulkan driver: imported \S+.*?|Linux session draws with imported driver \S+)", txt)
        if m: r["icd_evidence"] = m.group(1).strip()[:160]
        m2 = re.search(r"GUEST_EXIT[^\n]*", txt)
        if m2 and not r["session_outcome"]:
            r["session_outcome"] = m2.group(0).strip()[:160]
        if not r["gate"]:
            r["gate"] = r["session_outcome"] or "bundle-only"
    return r

rows = [arm_row("a", a_dir, times_p), arm_row("b", b_dir, times_p)]
cols = list(rows[0].keys())
with open(csv_p, "w", newline="") as fh:
    w = csv.DictWriter(fh, fieldnames=cols)
    w.writeheader(); w.writerows(rows)
print(f"csv -> {csv_p}")

md = ["| metric | arm A (stock DD-Turnip v1.9.0) | arm B (freedreno-guest / Turnip-Duo v9.9) |",
      "|---|---|---|"]
for c in cols[1:]:
    md.append(f"| {c} | {rows[0][c]} | {rows[1][c]} |")
open(md_p, "w").write("\n".join(md) + "\n")
print(f"table -> {md_p}")
PY

log "=== done: $RUN_DIR ($CSV, $MD) ==="
log "device left: linuxDriver=$A_LNDRV_ID, phase=$(dd_phase)"
