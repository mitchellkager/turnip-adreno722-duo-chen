#!/usr/bin/env bash
# bench/droiddeck/driver.sh — driver install/select helpers for the A/B harness.
#
# The guest Vulkan ICD is resolved at SESSION START from SessionPrefs.linuxDriver
# (SessionService.kt -> LinuxVulkanDriver.resolveIcdPath ->
#  files/linux_vulkan_drivers/<id>/icd.json; empty id = the guest's own Mesa
#  via VK_ICD_FILENAMES). gpuDriverMode and the display driver (androidDriver)
# do NOT touch the guest ICD, so an arm switch is exactly one prefs write plus
# one fresh session. No UI taps, no app-side side effects to reason about
# (auto-driver install is PowerVR-only; AutoDriverTrial is inactive).
#
#   arm A: linuxDriver=$A_LNDRV_ID   (stock DD-Turnip, preinstalled on device)
#   arm B: linuxDriver=$B_DRIVER_ID  (imported zip, id = its meta name)

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/../core/common.sh"
# Defaults (ADB_SERIAL, DROIDDECKCTL, DD_APP_ID, SIFU_* ...). `set -a` so the
# values reach run.sh's child shell even when sourced from a parent script.
set -a
# shellcheck source=release-defaults.env
. "$SCRIPT_DIR/release-defaults.env" 2>/dev/null || true
set +a

A_LNDRV_ID="${DD_A_LNDRV_ID:-DD-Turnip_v1.9.0}"
# B_DRIVER_ID is set by run.sh from the B zip meta (e.g. freedreno-guest).
B_DRIVER_ID="${B_DRIVER_ID:-freedreno-guest}"

ddctl() {
  if [ -n "${DROIDDECKCTL:-}" ]; then
    python3 "$DROIDDECKCTL" "$@"
  else
    python3 "$SCRIPT_DIR/droiddeckctl" "$@"
  fi
}

# --- prefs access (the switch itself) -------------------------------------------

dd_lndrv() { # print current session.linuxDriver pref
  ddctl prefs get session 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(d["values"].get("linuxDriver", ""))
except Exception as e:
    print(f"dd_lndrv: parse failed: {e}", file=sys.stderr)
'
}

dd_prefs_set() { # <key> <value>
  ddctl prefs set session "$1" "$2" 2>/dev/null | python3 -c '
import json, sys
try:
    sys.exit(0 if json.load(sys.stdin).get("ok") else 1)
except Exception:
    sys.exit(1)'
}

dd_arm_a() {
  dd_prefs_set linuxDriver "$A_LNDRV_ID" || return 1
  [ "$(dd_lndrv)" = "$A_LNDRV_ID" ]
}

dd_arm_b() {
  dd_prefs_set linuxDriver "$B_DRIVER_ID" || return 1
  [ "$(dd_lndrv)" = "$B_DRIVER_ID" ]
}

# --- AB_* contract (bench/core/run.sh) ------------------------------------------

# Stock zips (kind=stock) are no-ops: the stock driver ships preinstalled.
AB_IMPORT_DRIVER() { # <driver-zip>
  local zip="$1" kind name
  kind=$(dd_zip_meta "$zip" kind)
  name=$(dd_zip_meta "$zip" name)
  if [ "$kind" = stock ]; then
    echo "AB_IMPORT_DRIVER: stock zip — no-op (driver preinstalled)"
    return 0
  fi
  if ! dd_idle; then
    warn "AB_IMPORT_DRIVER: session running — UI import impossible; relying on prior install"
    return 0
  fi
  if dd_installed_has "$name" >/dev/null 2>&1; then
    echo "AB_IMPORT_DRIVER: $name already installed"
    return 0
  fi
  dd_import "$zip" "$name"
}

# <driver-id> is the zip meta name from run.sh (ID_A/ID_B).
AB_SELECT_DRIVER() { # <driver-id>
  if [ "$1" = "${A_DRIVER_ID:-}" ]; then
    dd_arm_a
  else
    dd_arm_b
  fi
}

AB_VERIFY_DRIVER() { # <driver-id>
  local actual expected
  actual=$(dd_lndrv)
  if [ "$1" = "${A_DRIVER_ID:-}" ]; then expected="$A_LNDRV_ID"; else expected="$B_DRIVER_ID"; fi
  echo "AB_VERIFY_DRIVER: linuxDriver=$actual (want $expected)"
  [ "$actual" = "$expected" ]
}

AB_REVERT_DRIVERS() {
  dd_arm_a
}

AB_STOP_APP() {
  ddctl state >/dev/null || true
  ddctl quit 2>/dev/null || true
  ddctl stop --timeout 180 2>/dev/null || true
  for _ in 1 2 3 4 5 6; do
    dd_idle && return 0
    sleep 3
  done
  return 0
}

# --- post-session ICD proof (authoritative: what the guest actually loaded) -----
# The session log records the ICD at session start:
#   A: "vulkan driver: imported .../DD-Turnip_v1.9.0/libvulkan_freedreno.so (via .../icd.json)"
#   B: "Linux session draws with imported driver freedreno-guest (...)"
dd_arm_log_check() { # <session-log-file-or-bundle-dir> <expected-lndrv-id>
  # Authoritative per-run proof: the session log records the ICD at session
  # start. A arm: "vulkan driver: imported .../DD-Turnip_v1.9.0/... (via .../icd.json)"
  # B arm:  "Linux session draws with imported driver freedreno-guest (...)"
  # `ddctl logs latest <path>` writes a BUNDLE DIRECTORY (session.log + events.jsonl),
  # so accept either a file or a directory.
  local logf="$1" want="$2" file
  if [ -d "$logf" ]; then
    file="${logf%/}/session.log"
  else
    file="$logf"
  fi
  [ -f "$file" ] || { echo "dd_arm_log_check: no session log at $file" >&2; return 1; }
  if grep -aq "draws with imported driver $want\b\|imported .*$want/" "$file"; then
    echo "dd_arm_log_check: guest ICD confirmed ($want)"
    grep -am1 "draws with imported driver $want\b\|imported .*$want/" "$file" | sed 's/^/  /' | head -1
    return 0
  fi
  echo "dd_arm_log_check: guest did NOT load $want. ICD lines in log:" >&2
  grep -aE "vulkan driver|VK_ICD|imported driver|freedreno" "$file" 2>/dev/null | head -5 | sed 's/^/  /' >&2
  return 1
}

# --- UI fallbacks (only used when the imported B driver is missing) --------------

dd_phase() {
  ddctl state | python3 -c 'import json,sys; print(json.load(sys.stdin)["session"]["phase"])' 2>/dev/null || echo NONE
}

dd_idle() {
  [ "$(dd_phase)" = IDLE ]
}

dd_zip_meta() { # <zip> <key>
  python3 - "$1" "$2" <<'PY'
import zipfile, json, sys
with zipfile.ZipFile(sys.argv[1]) as z:
    m = json.loads(z.read("meta.json"))
print(m.get(sys.argv[2], m.get("id", "")))
PY
}

dd_installed_has() { # <name-substring>  (IDLE first; session fallback is last resort)
  local dump rc
  dump=$(ddctl ui dump 2>/dev/null | tail -n +2 || true)
  if grep -q "$1" <<<"$dump"; then
    return 0
  fi
  # Fallback: full installed list on the Components page inside a session.
  # NOTE: ddctl ui wait takes a tag or --match (no "text" subcommand).
  ddctl start steam --restore >/dev/null 2>&1 || return 1
  ddctl ui wait --match "Components" --timeout 60 >/dev/null 2>&1 || ddctl ui dump >/dev/null 2>&1
  dump=$(ddctl ui dump 2>/dev/null | tail -n +2 || true)
  grep -q "$1" <<<"$dump"
  rc=$?
  # Always leave the device IDLE (owner rule): the fallback started a session.
  ddctl stop --force >/dev/null 2>&1 || true
  ddctl wait frames >/dev/null 2>&1 || true
  return $rc
}

dd_import() { # <zip> <name>  (IDLE only)
  # The launcher imports driver zips from /sdcard/Download via its Components
  # file picker (LinuxVulkanDriverManager.installDriver(Uri)) — a manual UI
  # step. ddctl has no push/scan verbs, so push with adb and say so honestly.
  local zip="$1" name="$2"
  ddctl idle >/dev/null 2>&1 || true
  dsh "mkdir -p /sdcard/Download" 2>/dev/null || true
  adb -s "$ADB_SERIAL" push "$zip" "/sdcard/Download/$(basename "$zip")" >/dev/null 2>&1
  if dd_installed_has "$name"; then
    echo "dd_import: $name already installed"
    return 0
  fi
  echo "dd_import: $name pushed to /sdcard/Download; import it from the launcher Components UI (manual)" >&2
  return 1
}

# --- CLI (standalone) -------------------------------------------------------------
# Only when executed directly; run.sh SOURCES this file, and an empty $1
# would fall into the * branch and kill the benchmark (exit 2).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
case "${1:-}" in
  state)   ddctl state ;;
  import)  dd_import "${2:?zip}" "${3:?name}" ;;
  has)     dd_installed_has "${2:?name}" ;;
  lndrv)   dd_lndrv ;;
  arm-a)   dd_arm_a ;;
  arm-b)   dd_arm_b ;;
  check)   dd_arm_log_check "${2:?log}" "${3:?expected-lndrv-id}" ;;
  *) echo "usage: driver.sh {state|import <zip> <name>|has <name>|lndrv|arm-a|arm-b|check <log> <driver-id>}" >&2; exit 2 ;;
esac
fi
