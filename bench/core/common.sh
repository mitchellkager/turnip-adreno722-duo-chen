#!/usr/bin/env bash
# bench/core/common.sh — shared environment for the generic A/B benchmark core.
# Platform layer (e.g. bench/droiddeck/) sources this and sets ADB_SERIAL.
set -uo pipefail

# --- logging ------------------------------------------------------------------
log()  { printf '[\033[32mab\033[0m] %s\n' "$*"; }
warn() { printf '[\033[33mab\033[0m] %s\n' "$*" >&2; }
fail() { printf '[\033[31mab\033[0m] %s\n' "$*" >&2; exit 1; }

# --- ADB -----------------------------------------------------------------------
ADB_SERIAL="${ADB_SERIAL:-}"
ADB=(adb -s "$ADB_SERIAL")
# dsh <shell snippet...> — one command on the device
dsh() { "${ADB[@]}" shell "$@"; }

require_device() {
  [ -n "$ADB_SERIAL" ] || fail "ADB_SERIAL not set (e.g. ADB_SERIAL=127.0.0.1:15557)"
  "${ADB[@]}" get-state >/dev/null 2>&1 \
    || fail "device $ADB_SERIAL offline (is ~/bin/duo-adb daemon running? try: ~/bin/duo-adb connect)"
}

# --- misc -----------------------------------------------------------------------
host_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
host_epoch() { date +%s; }

# emit_jsonl <file> key=value... — append one JSON object (values must be
# simple tokens: no quotes or backslashes).
emit_jsonl() {
  local f="$1"; shift
  local json="" first=1 kv k v
  for kv in "$@"; do
    k="${kv%%=*}"; v="${kv#*=}"
    if [ "$first" = 1 ]; then first=0; else json+=","; fi
    json+="\"$k\":\"$v\""
  done
  printf '{%s}\n' "$json" >> "$f"
}

# mkdir -p for a run dir
run_dir_mkdir() { mkdir -p "$1"; }
