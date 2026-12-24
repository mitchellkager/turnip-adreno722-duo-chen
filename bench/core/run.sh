#!/usr/bin/env bash
# bench/core/run.sh — one A/B benchmark: interleaved runs of two drivers in the
# same workload slot.
#
# Usage:
#   run.sh --workload <file.sh> --run-dir <dir> \
#          --driver-a <driver.aot.zip> --driver-b <driver.aot.zip> [--runs N]
#
# Environment (platform layer, e.g. bench/droiddeck):
#   ADB_SERIAL          device serial (required)
#   AB_IMPORT_DRIVER    fn <zip>         (optional) import the driver archive
#   AB_SELECT_DRIVER    fn <driver-id>   select driver into the workload slot
#   AB_VERIFY_DRIVER    fn <driver-id>   verify the slot serves that driver
#   AB_REVERT_DRIVERS   fn (optional)    restore pre-A/B selection
#   AB_DURATION / AB_RUNS / AB_COOLDOWN / AB_LOGCAT / AB_SF_LAYER / AB_GFX_PKG
#
# The workload file (sourced) defines:
#   wl_reset()          bring the workload to a fixed starting state. MAY be
#                       interactive (read from the operator) — the in-app
#                       launch of a containerized guest has no intent entry
#                       point, and this is where the operator drives it.
#   wl_env()            export env for the timed window (optional)
#   wl_start()          start the timed activity (optional; for scene workloads
#                       the scene is already running and this is a no-op)
#   wl_collect <dir>    append workload metrics to <dir>/extra.jsonl via
#                       emit_jsonl (optional)
#   wl_gate <dir>       correctness gate (pixel check etc.); non-zero exit
#                       marks the run gate=fail in runs.jsonl (optional)
#
# Artifacts: <run-dir>/out/r<N>_<side>/ (sample.jsonl, sf-latency.txt,
# gfxinfo.txt, context.jsonl, extra.jsonl), plus <run-dir>/manifest.jsonl,
# <run-dir>/out/runs.jsonl, <run-dir>/out/logcat.log

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bench/core/common.sh
source "$SCRIPT_DIR/common.sh"
# shellcheck source=bench/core/capture.sh
source "$SCRIPT_DIR/capture.sh"

WORKLOAD="" RUN_DIR="" DRIVER_A="" DRIVER_B="" RUNS="${AB_RUNS:-5}"
REVERT_AFTER=0
while [ $# -gt 0 ]; do
  case "$1" in
    --workload)     WORKLOAD="$2"; shift 2 ;;
    --run-dir)      RUN_DIR="$2"; shift 2 ;;
    --driver-a)     DRIVER_A="$2"; shift 2 ;;
    --driver-b)     DRIVER_B="$2"; shift 2 ;;
    --runs)         RUNS="$2"; shift 2 ;;
    --revert-after) REVERT_AFTER=1; shift ;;
    -h|--help)      sed -n '2,25p' "$0"; exit 0 ;;
    *) fail "unknown arg: $1" ;;
  esac
done
[ -n "$WORKLOAD" ] && [ -f "$WORKLOAD" ] || fail "--workload <file> required"
[ -n "$RUN_DIR" ]  || fail "--run-dir required"
DRIVER_A="${DRIVER_A:-${DRIVER_A_ZIP:-}}"
DRIVER_B="${DRIVER_B:-${DRIVER_B_ZIP:-}}"
[ -f "${DRIVER_A:-}" ] || fail "--driver-a <zip> required (or DRIVER_A_ZIP)"
[ -f "${DRIVER_B:-}" ] || fail "--driver-b <zip> required (or DRIVER_B_ZIP)"
command -v AB_SELECT_DRIVER >/dev/null || fail "AB_SELECT_DRIVER not defined (source the platform layer)"
command -v AB_VERIFY_DRIVER >/dev/null || fail "AB_VERIFY_DRIVER not defined"

driver_meta() { # <zip> -> line1: driver id (meta name = the container version= value)
                #             line2: version
  unzip -p "$1" meta.json | python3 -c 'import json,sys; m=json.load(sys.stdin); print(m.get("name","")); print(m.get("version",""))'
}

META_A=$(driver_meta "$DRIVER_A")
META_B=$(driver_meta "$DRIVER_B")
ID_A=$(sed -n 1p <<<"$META_A"); VER_A=$(sed -n 2p <<<"$META_A")
ID_B=$(sed -n 1p <<<"$META_B"); VER_B=$(sed -n 2p <<<"$META_B")
[ -n "$ID_A" ] && [ -n "$ID_B" ] || fail "cannot read meta.json name from driver zips"
[ "$ID_A" != "$ID_B" ] || fail "driver A and B are the same id ($ID_A) — nothing to A/B"

mkdir -p "$(dirname "$RUN_DIR")"
RUN_DIR="$(cd "$(dirname "$RUN_DIR")" && pwd)/$(basename "$RUN_DIR")"
OUT="$RUN_DIR/out"; mkdir -p "$OUT"
WORKLOAD_NAME="${AB_WORKLOAD_NAME:-$(basename "$WORKLOAD" .sh)}"
DURATION="${AB_DURATION:-60}"
COOLDOWN="${AB_COOLDOWN:-30}"

# shellcheck source=/dev/null
source "$WORKLOAD"
command -v wl_reset   >/dev/null || fail "workload missing wl_reset()"
command -v wl_start   >/dev/null || wl_start() { :; }
command -v wl_env     >/dev/null || wl_env()   { :; }
command -v wl_collect >/dev/null || wl_collect() { :; }
HAVE_GATE=0; command -v wl_gate >/dev/null && HAVE_GATE=1

{
  echo "ts=$(host_ts)"
  echo "workload=$WORKLOAD_NAME"
  echo "driver_a_id=$ID_A"
  echo "driver_a_ver=${VER_A:-}"
  echo "driver_a_sha=$(sha256sum "$DRIVER_A" | cut -d' ' -f1)"
  echo "driver_b_id=$ID_B"
  echo "driver_b_ver=${VER_B:-}"
  echo "driver_b_sha=$(sha256sum "$DRIVER_B" | cut -d' ' -f1)"
  echo "runs_per_driver=$RUNS"
  echo "duration_s=$DURATION"
} | while IFS= read -r line; do emit_jsonl "$RUN_DIR/manifest.jsonl" "$line"; done

W_PID=""
cleanup() {
  [ -n "$W_PID" ] && kill "$W_PID" 2>/dev/null || true
  logcat_stop
  stop_sampler "$OUT" 2>/dev/null || true
}
trap cleanup EXIT

require_device
logcat_start "$OUT"

do_run() { # <side> <id> <zip> <n>
  local side="$1" id="$2" zip="$3" n="$4"
  local tdir="$OUT/r${n}_${side}"
  mkdir -p "$tdir"

  log "=== run $n/$RUNS side=$side driver='$id' ==="
  if command -v AB_IMPORT_DRIVER >/dev/null; then
    AB_IMPORT_DRIVER "$zip" || fail "import failed ($id)"
  fi
  AB_SELECT_DRIVER "$id" || fail "select failed ($id)"
  AB_VERIFY_DRIVER "$id" \
    || fail "slot not serving '$id' after select — aborting before a bogus measurement"

  log "reset (interactive: operator brings the workload to its fixed start state)"
  wl_reset "$tdir" || fail "wl_reset failed ($id) — aborting before a bogus measurement"

  wl_env
  wl_start "$tdir" > "$tdir/workload-stdout.log" 2>&1 &
  W_PID=$!
  sleep 2   # settle

  local gate=ok
  if [ "$HAVE_GATE" = 1 ]; then
    wl_gate "$tdir" || { gate=fail; warn "run $n/$RUNS side=$side GATE FAILED"; }
  fi

  context_snapshot "$tdir" "${AB_GFX_PKG:-${DD_PKG:-}}"
  start_sampler "$tdir"
  gfxinfo_reset "${AB_GFX_PKG:-}"
  sleep "$DURATION"
  stop_sampler "$tdir"
  sf_collect "$tdir" "${AB_SF_LAYER:-}"
  gfxinfo_collect "$tdir" "${AB_GFX_PKG:-}"

  kill "$W_PID" 2>/dev/null || true
  wait "$W_PID" 2>/dev/null || true
  W_PID=""

  wl_collect "$tdir" || warn "wl_collect failed for run $n/$RUNS side=$side"
  emit_jsonl "$OUT/runs.jsonl" "run_index=$n" "driver_side=$side" "driver_id=$id" "gate=$gate"
  AB_STOP_APP 2>/dev/null || true
  log "run $n/$RUNS side=$side done (gate=$gate); cooldown ${COOLDOWN}s"
  sleep "$COOLDOWN"
}

n=0
while [ "$n" -lt "$RUNS" ]; do
  n=$((n + 1))
  do_run "a" "$ID_A" "$DRIVER_A" "$n"
  do_run "b" "$ID_B" "$DRIVER_B" "$n"
done

logcat_stop
if [ "$REVERT_AFTER" = 1 ] && command -v AB_REVERT_DRIVERS >/dev/null; then
  AB_REVERT_DRIVERS || warn "revert failed"
fi
log "A/B complete: $((2 * RUNS)) runs -> $OUT"
log "analyse: python3 $SCRIPT_DIR/report.py $RUN_DIR"
if [ "$REVERT_AFTER" != 1 ]; then
  log "NOTE: slot still selects the last driver ('$ID_B'); use the platform revert command to restore"
fi
