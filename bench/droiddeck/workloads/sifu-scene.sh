#!/usr/bin/env bash
# bench/droiddeck/workloads/sifu-scene.sh — Sifu scene render, fully automated.
#
# Contract (bench/core/run.sh):
#   wl_reset <tdir>   fresh steam session + Sifu launched into its scene
#   wl_start <tdir>   (backgrounded by the core; must stay cheap/safe)
#   wl_gate  <tdir>   the scene must actually be on screen (screenshot gate)
#   wl_env            export AB_* measurement hints
#   wl_collect <tdir> pacing sample + state/thermal -> <tdir>/extra.jsonl
#
# The steam session is started FRESH here, never resumed: the runtime ICD is
# baked into the guest environment at session start (SessionService sets
# VK_ICD_FILENAMES + the runtime ICD from SessionPrefs), so a new session is
# the only reliable arm switch. run.sh calls AB_STOP_APP after every run,
# leaving the phase IDLE.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../driver.sh
. "$SCRIPT_DIR/../driver.sh"   # defines ddctl + driver state helpers

APP_ID="${DD_APP_ID:-2138710}"
DURATION="${AB_DURATION:-60}"

dd_phase() {
  ddctl state | python3 -c 'import json,sys; print(json.load(sys.stdin)["session"]["phase"])' 2>/dev/null || echo NONE
}

wl_reset() {
  local tdir="$1" phase
  phase=$(dd_phase)
  echo "wl_reset: session phase=$phase"
  if [ "$phase" != IDLE ]; then
    ddctl stop --timeout 180 >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6; do
      [ "$(dd_phase)" = IDLE ] && break
      sleep 3
    done
  fi
  ddctl start steam --wait --timeout 600 >/dev/null \
    || { echo "wl_reset: steam start failed" >&2; return 1; }
  # SessionPhase: IDLE PREPARING INSTALLING_RUNTIME STARTING_COMPOSITOR
  # STARTING_GUEST STARTING_STEAM READY (active) SUSPENDED STOPPING FAILED
  [ "$(dd_phase)" = READY ] || { echo "wl_reset: not READY after start (phase=$(dd_phase))" >&2; return 1; }
  echo "wl_reset: launching Sifu ($APP_ID)"
  ddctl launch "$APP_ID" --wait --timeout "${SIFU_START_TIMEOUT:-900}" \
    || { echo "wl_reset: Sifu launch failed" >&2; return 1; }
  # let the scene actually draw before the gate
  ddctl wait frames --count "${SIFU_FRAMES:-300}" --timeout 300 >/dev/null \
    || echo "wl_reset: frame wait timed out (continuing; the gate decides)"
  sleep 3
}

wl_start() {
  # intentionally minimal: the scene is already running and the core owns the
  # timing. (The core backgrounds this and kills it after the window.)
  echo "wl_start: Sifu scene live, window begins"
  sleep 1000
}

wl_gate() {
  local tdir="$1" shot cols i=0 tries="${SIFU_SCENE_TRIES:-60}"
  # 0) driver proof BEFORE any timed data: this session must have loaded the
  # selected guest ICD (session log line at session start). Hard fail here,
  # not at the end — a wrong-ICD run would poison the arm's numbers.
  local logf="$tdir/session-icd.log" want
  want=$(dd_lndrv)
  ddctl logs latest "$logf" >/dev/null 2>&1 || true
  dd_arm_log_check "$logf" "$want" || return 1
  shot="$tdir/screenshot.png"
  # Sifu's first launch after a fresh install plays a dark loading screen
  # (≤ ~250 distinct colours in the whole frame) for minutes before the
  # colourful title menu (~7800 colours) draws. Boot map 2026-12-24 (item100):
  # load 13:38:02→13:39:11, title from 13:39:34. The gate below REJECTS the
  # load screen, so poll until the real scene appears. run.sh starts the timed
  # window only after the gate returns, so blocking here is the wait point.
  while [ $i -lt $tries ]; do
    ddctl screenshot -o "$shot" --display main >/dev/null 2>&1
    if [ -s "$shot" ]; then
      cols=$(python3 - "$shot" 2>/dev/null <<'PY'
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("RGB")
w, h = im.size
box = im.crop((w//4, h//4, 3*w//4, 3*h//4))
print(len(box.getcolors(100000)))
PY
)
      if [ -z "$cols" ]; then
        # PIL unavailable — original file-size-only behaviour
        echo "wl_gate: PIL unavailable — file-size gate only"
        return 0
      fi
      if [ "$cols" -ge 200 ]; then
        echo "wl_gate: scene OK ($cols distinct colours in centre box) after $((i * 10))s"
        return 0
      fi
    fi
    echo "wl_gate: attempt $((i + 1)): ${cols:-?} colours — still on the load screen, retrying in 10s"
    sleep 10
    i=$((i + 1))
  done
  echo "wl_gate: timed out waiting for the scene (${cols:-?} colours on the last shot)" >&2
  return 1
}

wl_env() {
  export AB_GFX_PKG="${AB_GFX_PKG:-$DD_PKG}"
  # NB: do NOT set AB_SF_LAYER — sf_collect passes it straight to
  # `dumpsys SurfaceFlinger --latency`, which wants a display id; the empty
  # default auto-picks the main display.
  export AB_LOG_GREP="${AB_LOG_GREP:-droiddeck|gamescope|vulkan|adreno|turnip}"
}

wl_collect() {
  local tdir="$1" pacing
  extra_jsonl="$tdir/extra.jsonl"
  # a short pacing sample of frames reaching the screen, taken while the
  # (continuously animated) Sifu scene is still live
  pacing=$(ddctl pacing --seconds 5 2>/dev/null | grep -v Resolved || true)
  echo "pacing: $pacing"
  # droiddeckctl pacing JSON keys: ok, seconds, frames, cadenceMs,
  # offCadencePercent, presentToPresentMs{...}, layers[...] — emit the
  # simple-number ones only (emit_jsonl does not escape quotes).
  python3 - "$pacing" >>"$extra_jsonl" 2>/dev/null <<'PY'
import json, sys
txt = sys.argv[1] if len(sys.argv) > 1 else ""
i = txt.find("{")
try:
    d = json.loads(txt[i:])
    row = {"scene_frames": d.get("frames"),
           "scene_cadence_ms": d.get("cadenceMs"),
           "scene_off_cadence_pct": d.get("offCadencePercent")}
    if d.get("seconds") and d.get("frames") is not None:
        row["scene_fps"] = round(d["frames"] / d["seconds"], 1)
    print(json.dumps({k: v for k, v in row.items() if v is not None}))
except Exception as e:
    print(f"wl_collect: pacing parse failed: {e}", file=sys.stderr)
PY
  ddctl state > "$tdir/state.json" 2>/dev/null || true
  ddctl thermal > "$tdir/thermal.txt" 2>/dev/null || true
  echo "wl_collect: done"
}

# --- CLI (standalone debugging) --------------------------------------------------
# Only when executed directly; run.sh SOURCES this file, and an empty $1
# would fall into the * branch and kill the benchmark (exit 2).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
case "${1:-}" in
  reset)   wl_reset "${2:?tdir}" ;;
  start)   wl_start "${2:-/tmp/dd-wl}" ;;
  gate)    wl_gate "${2:?tdir}" ;;
  collect) . "$SCRIPT_DIR/../../core/common.sh" 2>/dev/null; wl_collect "${2:?tdir}" ;;
  *) echo "usage: sifu-scene.sh {reset|start|gate|collect} <tdir>" >&2; exit 2 ;;
esac
fi
