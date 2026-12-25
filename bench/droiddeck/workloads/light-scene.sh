#!/usr/bin/env bash
# bench/droiddeck/workloads/light-scene.sh — fast-iteration game scene render.
#
# Replacement for sifu-scene.sh on the re-provisioned device (2026-12-24):
# Sifu (2138710) left the critical path; the owner installed two lighter
# titles and the A/B runs those. Primary: Art of Rally (550320); fallback:
# BALL X PIT (2062430) if the primary fails to launch. Results from this
# workload are fast-iteration numbers — NOT the definitive Sifu comparison
# (sifu-scene.sh is kept for a later heavy-title pass).
#
# Contract (bench/core/run.sh):
#   wl_reset <tdir>   fresh steam session + the game launched into its scene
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

# NB: dedicated DD_LIGHT_* vars — release-defaults.env pins DD_APP_ID to Sifu
# (2138710) for the sifu-scene.sh workload, and that must not leak in here.
PRIMARY_ID="${DD_LIGHT_APP_ID:-550320}"          # Art of Rally (primary)
FALLBACK_ID="${DD_LIGHT_FALLBACK_APP_ID:-2062430}"  # BALL X PIT (fallback)
DURATION="${AB_DURATION:-60}"

dd_phase() {
  ddctl state | python3 -c 'import json,sys; print(json.load(sys.stdin)["session"]["phase"])' 2>/dev/null || echo NONE
}

wl_reset() {
  local tdir="$1" phase app_id=""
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
  for app_id in "$PRIMARY_ID" "$FALLBACK_ID"; do
    echo "wl_reset: launching game ($app_id)"
    if ddctl launch "$app_id" --wait --timeout "${GAME_START_TIMEOUT:-600}"; then
      echo "$app_id" > "$tdir/launched-app.txt"
      break
    fi
    echo "wl_reset: launch $app_id failed — trying next candidate"
    app_id=""
  done
  [ -n "$app_id" ] || { echo "wl_reset: no candidate game launched (tried $PRIMARY_ID, $FALLBACK_ID)" >&2; return 1; }
  # let the scene actually draw before the gate
  ddctl wait frames --count "${GAME_FRAMES:-300}" --timeout 300 >/dev/null \
    || echo "wl_reset: frame wait timed out (continuing; the gate decides)"
  sleep 3
}

wl_start() {
  # intentionally minimal: the scene is already running and the core owns the
  # timing. (The core backgrounds this and kills it after the window.)
  echo "wl_start: game scene live, window begins"
  sleep 1000
}

wl_gate() {
  local tdir="$1" shot cols i=0 tries="${SCENE_TRIES:-60}"
  # 0) driver proof BEFORE any timed data: this session must have loaded the
  # selected guest ICD (session log line at session start). Hard fail here,
  # not at the end — a wrong-ICD run would poison the arm's numbers.
  local logf="$tdir/session-icd.log" want
  want=$(dd_lndrv)
  ddctl logs latest "$logf" >/dev/null 2>&1 || true
  dd_arm_log_check "$logf" "$want" || return 1
  shot="$tdir/screenshot.png"
  # Game-agnostic non-static-scene gate (item 100, 2026-12-24): the running
  # game's scene must be on screen, i.e. not the black guest boot or a static
  # loading plate. Criterion: >= 200 distinct colours in the centre box —
  # any animated scene/menu passes, a static plate does not. run.sh starts
  # the timed window only after the gate returns, so blocking here is the
  # wait point. (The "game process running" half is implied: frames only
  # flow and the guest only draws while the launched game is alive.)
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
    echo "wl_gate: attempt $((i + 1)): ${cols:-?} colours — still booting/static, retrying in 10s"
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
  # record which title this run actually used (primary Art of Rally, or the
  # BALL X PIT fallback if the primary failed to launch) — JSON so the
  # jsonl consumers (report.py / the follow-up CSV) pick it up
  local app_id
  app_id=$(cat "$tdir/launched-app.txt" 2>/dev/null || echo unknown)
  echo "{\"game_app_id\": \"$app_id\"}" >>"$extra_jsonl"
  # a short pacing sample of frames reaching the screen, taken while the
  # (continuously animated) scene is still live
  pacing=$(ddctl pacing --seconds 5 2>/dev/null | grep -v Resolved || true)
  echo "pacing: $pacing"
  # droiddeckctl pacing JSON keys: ok, seconds, frames, cadenceMs,
  # offCadencePercent, presentToPresentMs{...}, layers[...] — emit the
  # simple-number ones only (emit_jsonl does not escape quotes).
  python3 - "$pacing" >>"$extra.jsonl" 2>/dev/null <<'PY'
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
  *) echo "usage: light-scene.sh {reset|start|gate|collect} <tdir>" >&2; exit 2 ;;
esac
fi
