#!/usr/bin/env bash
# bench/droiddeck/run-sifu-ab.sh — DroidDeck (duo) A/B benchmark launcher.
#
# Sources the platform layer (driver.sh) + defaults, exports the AB_* hooks
# (and their helpers) so they survive into core/run.sh's child shell, and
# runs the Sifu scene A/B:
#   arm A = stock DD-Turnip v1.9.0  (linuxDriver=DD-Turnip_v1.9.0)
#   arm B = Turnip-Duo v9.9 glibc guest ICD (linuxDriver=freedreno-guest)
# The switch is one prefs write per arm (driver.sh); each run still gets a
# fresh steam session, because the guest ICD is baked in at session start.
#
# Usage:
#   run-sifu-ab.sh                # 5 runs per arm, ~2-4 h on the Duo
#   RUNS=2 RUN_DIR=... run-sifu-ab.sh
#   WORKLOAD=workloads/sifu-scene.sh run-sifu-ab.sh   # heavy-title pass
#
# Default workload is light-scene.sh (Art of Rally 550320, BALL X PIT 2062430
# fallback) — the owner installed those two light titles on the re-provisioned
# Duo and Sifu (2138710) is not installed; sifu-scene.sh stays for the later
# heavy-title pass once Sifu is re-downloaded.
#
# Requires the Duo reachable via the managed tunnel: ADB_SERIAL=127.0.0.1:15557
# (gleen's duo-adb.service; do NOT spawn your own ssh tunnels).

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE="$(cd "$HERE/../core" && pwd)"

. "$HERE/driver.sh"   # AB_* hooks + dd_* helpers (sources release-defaults.env)

export DRIVER_A_ZIP="$HERE/drvs/stock-ddturnip-1.9.0.zip"
export DRIVER_B_ZIP="$HERE/drvs/Turnip-Duo-v9.9-glibc-guest.zip"
[ -f "$DRIVER_A_ZIP" ] || { echo "missing $DRIVER_A_ZIP" >&2; exit 1; }
[ -f "$DRIVER_B_ZIP" ] || { echo "missing $DRIVER_B_ZIP" >&2; exit 1; }

# run.sh runs in a child bash: the AB_* hooks and every function they call
# must be exported. (Everything driver.sh defines, except its CLI dispatcher.)
for f in AB_IMPORT_DRIVER AB_SELECT_DRIVER AB_VERIFY_DRIVER AB_REVERT_DRIVERS AB_STOP_APP \
         ddctl dd_lndrv dd_prefs_set dd_arm_a dd_arm_b dd_arm_log_check \
         dd_phase dd_idle dd_zip_meta dd_installed_has dd_import; do
  export -f "$f"
done

RUNS="${RUNS:-5}"
WORKLOAD="${WORKLOAD:-light-scene.sh}"
RUN_DIR="${RUN_DIR:-$HERE/results/${WORKLOAD%.sh}-$(date +%Y%m%d-%H%M%S)}"
exec bash "$CORE/run.sh" \
  --workload "$HERE/workloads/$WORKLOAD" \
  --run-dir "$RUN_DIR" \
  --driver-a "$DRIVER_A_ZIP" \
  --driver-b "$DRIVER_B_ZIP" \
  --runs "$RUNS" \
  --revert-after
