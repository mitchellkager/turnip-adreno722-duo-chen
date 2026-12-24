#!/usr/bin/env bash
# bench/droiddeck/driver.sh — DroidDeck Adrenotools driver import/select/verify.
#
# Implements the AB_* hooks the core requires, plus standalone commands:
#   driver.sh status                     # all containers + their selected driver
#   driver.sh import <zip>               # import a driver into the app (idempotent)
#   driver.sh set <container> <driver-id>  # select for one container (backup+verify)
#   driver.sh verify <container> <driver-id>
#   driver.sh revert <container>
#
# Mechanism (item 96, verified live on the Duo 2026-12-23 — do not guess, follow
# this): each Winlator-style "container" is
#   /data/data/<pkg>/files/imagefs/home/xuser-<id>/
# and its config is a comma-separated key=value string in  .container.
# The graphics driver is the `version=` field INSIDE the graphicsDriverConfig
# comma-group (XServerScreen.kt: adrenoToolsDriverId = "System" if version
# contains "System" else version; AdrenotoolsManager.setDriverById then exports
# ADRENOTOOLS_DRIVER_PATH/NAME into the guest env, resolved against
# files/contents/adrenotools/<driverId>/). Driver ids MAY CONTAIN SPACES
# ("Turnip Duo v15.2.1") — always match/replace the whole comma-field.
#
# Imports land in  files/contents/adrenotools/<driverId>/  (meta.json +
# libvulkan_freedreno.so); AdrenotoolsManager enumerates that dir at runtime, so
# a file-placed import shows up in the in-app Driver Manager as if imported.
#
# Access: run-as only (debug builds). The in-app Driver Manager uses a SAF
# file picker (not scriptable) — this script replicates its end state. On a
# production build: do import+select in-app, then `driver.sh verify` from here.
# The app must be force-stopped after a config edit, before the next session
# start (AB_STOP_APP hook does this; the workload's wl_reset then has the
# operator relaunch through the UI — the in-app launch has no intent entry
# point).

# --- access layer (base64 transport: adb shell + run-as + sh -c quote layers
# mangle driver ids that contain spaces; base64 removes every special char) ----
as_app() {
  local b64
  b64=$(printf '%s' "$1" | base64 -w0)
  "${ADB[@]}" shell "run-as $DD_PKG sh -c 'echo $b64 | base64 -d | sh'" 2>&1
}
has_runas() { as_app "id" >/dev/null 2>&1; }

# --- containers -----------------------------------------------------------------
list_containers() {
  as_app "ls files/imagefs/home 2>/dev/null" | tr -d '\r' | grep '^xuser-' | sed 's/^xuser-//'
}
container_path() { echo "files/imagefs/home/xuser-$1/.container"; }

# --- import -------------------------------------------------------------------------
import_driver() { # <zip>
  local zip="$1"
  [ -f "$zip" ] || fail "driver zip not found: $zip"
  local work meta id
  work=$(mktemp -d); trap 'rm -rf "$work"' RETURN
  unzip -q "$zip" -d "$work" || fail "unzip failed"
  meta="$work/meta.json"
  [ -f "$meta" ] || { ls "$work"; fail "zip has no top-level meta.json"; }
  id=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$meta" | head -1)
  [ -n "$id" ] || fail "could not read name from meta.json"
  log "importing driver: $id"

  local dest="files/contents/adrenotools/$id"
  if as_app "test -f '$dest/libvulkan_freedreno.so'" >/dev/null 2>&1; then
    local ex
    ex=$(as_app "sha256sum '$dest/libvulkan_freedreno.so'" | awk '{print $1}' | tr -d '\r')
    local zs
    zs=$(sha256sum "$work/libvulkan_freedreno.so" | awk '{print $1}')
    if [ "$ex" = "$zs" ]; then
      log "  already imported (sha256 matches) — skipping"
      return 0
    fi
    log "  existing import differs; overwriting"
  fi
  as_app "mkdir -p '$dest'" >/dev/null
  for f in meta.json libvulkan_freedreno.so; do
    [ -f "$work/$f" ] || fail "$f missing from unzipped driver"
    cat "$work/$f" | as_app "cat > '$dest/$f'" || fail "write $f into app dir failed"
  done
  log "imported: $id"
  as_app "ls -la '$dest'" | tr -d '\r' | sed 's/^/    /'
}

# --- select / verify / revert ---------------------------------------------------------
current_id() { # <container>
  as_app "grep -o 'version=[^,]*' '$(container_path "$1")'" | tr -d '\r' | head -1 | cut -d= -f2-
}
set_driver() { # <container> <driver-id>
  local c="$1" id="$2" cf bak
  cf=$(container_path "$c"); bak="$cf.ab-bak"
  as_app "test -f '$cf'" >/dev/null || fail "container config not found: $cf"
  as_app "test -f 'files/contents/adrenotools/$id/libvulkan_freedreno.so'" >/dev/null \
    || fail "driver '$id' not imported (driver.sh import <zip> first)"
  as_app "cp '$cf' '$bak'" || fail "backup failed"
  # Replace ONLY the version= comma-field (whole-field match; value may contain spaces).
  as_app "awk -v id=\"$id\" 'BEGIN{FS=\",\";OFS=\",\"} { for(i=1;i<=NF;i++) if(\$i ~ /^version=/) \$i=\"version=\" id; print }' '$bak' > '$cf'" \
    || fail "rewrite failed"
  if as_app "grep -q 'version=$id' '$cf'" >/dev/null; then
    log "  selected: $id (backup: $bak)"
  else
    as_app "mv '$bak' '$cf'"
    fail "verify-after-write failed; restored backup"
  fi
}
verify_driver() { # <container> <driver-id>
  local cur; cur=$(current_id "$1")
  if [ "$cur" = "$2" ]; then
    log "  container $1: verified $2"
  else
    warn "  container $1: selects '$cur' (wanted $2)"
    return 1
  fi
}
revert_container() { # <container>
  local cf; cf=$(container_path "$1")
  if as_app "test -f '$cf.ab-bak'" >/dev/null; then
    as_app "mv '$cf.ab-bak' '$cf'" && log "  reverted $1"
  else
    warn "  no backup for $1 (nothing to revert)"
  fi
}

# --- AB_* hooks (the workload container is DD_CONTAINER) --------------------------------
# AB side 'a' and side 'b' both select into the SAME slot (the workload
# container) — A/B means the same slot with two different drivers, not two
# slots. If you also want to pin the DroidDeck *display* container, run
# `driver.sh set <display-container> <id>` manually before the A/B.
detect_workload_container() { # newest .container wins (the active game container)
  as_app "ls -t files/imagefs/home/xuser-*/.container 2>/dev/null" \
    | tr -d '\r' | head -1 | sed -E 's|.*home/xuser-([^/]+)/.*|\1|'
}
AB_IMPORT_DRIVER() { # <zip> (run.sh calls this before select, when defined)
  import_driver "$1"
}

AB_SELECT_DRIVER() { # <driver-id>
  local c="${DD_CONTAINER:-}"
  if [ -z "$c" ]; then
    c=$(detect_workload_container)
    [ -n "$c" ] || fail "no container detected — set DD_CONTAINER (see: driver.sh status)"
    log "  DD_CONTAINER auto-detected: $c"
  fi
  has_runas || fail "run-as unavailable (production build?) — select '$1' for container $c in-app, then re-run with AB_SKIP_SELECT=1"
  set_driver "$c" "$1"
  AB_STOP_APP
}
AB_VERIFY_DRIVER() { # <driver-id>
  local c="${DD_CONTAINER:-$(detect_workload_container)}"
  [ -n "$c" ] || fail "no container detected — set DD_CONTAINER"
  # The container config is the source of truth; the guest env only reflects
  # it after the app (re)starts, which the workload's wl_reset drives.
  verify_driver "$c" "$1"
}
AB_REVERT_DRIVERS() {
  local c="${DD_CONTAINER:-$(detect_workload_container)}"
  [ -n "$c" ] && revert_container "$c" || true
}
AB_STOP_APP() {
  dsh "am force-stop $DD_PKG" >/dev/null 2>&1 || true
}

# --- standalone status --------------------------------------------------------------------
dd_status() {
  log "DroidDeck driver slots ($DD_PKG)"
  local ids id cur
  ids=$(list_containers)
  [ -n "$ids" ] || { warn "  no containers found"; return 0; }
  for id in $ids; do
    cur=$(current_id "$id" 2>/dev/null || echo "<unreadable>")
    log "  xuser-$id -> $cur"
  done
  log "installed drivers:"
  as_app "ls files/contents/adrenotools 2>/dev/null" | tr -d '\r' | sed 's/^/    /' | grep -v '^    $' || echo "    (none)"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../core/common.sh"
  case "${1:-status}" in
    status) dd_status ;;
    import) import_driver "${2:?usage: driver.sh import <zip>}" ;;
    set)    AB_STOP_APP; set_driver "${2:?container}" "${3:?driver-id}" ;;
    verify) verify_driver "${2:?container}" "${3:?driver-id}" ;;
    revert) revert_container "${2:?container}" ;;
    *)      fail "usage: driver.sh {status|import <zip>|set <container> <id>|verify <container> <id>|revert <container>}" ;;
  esac
fi
