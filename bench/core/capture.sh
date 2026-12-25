#!/usr/bin/env bash
# bench/core/capture.sh — per-run capture sources (host-side loops, per-sample
# adb round-trip; ~1 round-trip/s is negligible).
# Requires common.sh. Per-run artifacts land in <rundir>.

GPU_SAMPLE_INTERVAL="${AB_GPU_SAMPLE_INTERVAL:-1}"

# --- GPU sampling ---------------------------------------------------------------
# Adreno/Qualcomm paths are *probed* on the device, not assumed; what is not
# readable comes back as NA and stats.py ignores NA.
_gpu_probe() { # sets SAM_BUSY / SAM_CLK / SAM_TEMP (device-readable file paths)
  SAM_BUSY=""; SAM_CLK=""; SAM_TEMP=""
  local p
  for p in /sys/class/kgsl/kgsl-3d0/gpu_busy_percentage \
           /sys/class/kgsl/kgsl-3d0/gpu_busy_percent; do
    if dsh "test -r $p" 2>/dev/null; then SAM_BUSY="$p"; break; fi
  done
  p=/sys/class/kgsl/kgsl-3d0/gpuclk
  if dsh "test -r $p" 2>/dev/null; then SAM_CLK="$p"; fi
  # NB: head/grep early-exit + pipefail + set -e kills the script (SIGPIPE)
  # unless the assignment is masked by `local` on one line.
  local z
  local z_=$(dsh 'for t in /sys/class/thermal/thermal_zone*/type; do [ "$(cat $t 2>/dev/null)" = gpu ] && echo ${t%/type}/temp; done' 2>/dev/null | tr -d '\r' | head -1)
  z=$z_
  [ -n "$z" ] && SAM_TEMP="$z"
  return 0
}

start_sampler() { # <rundir>
  local dir="$1"
  _gpu_probe
  # One round-trip per sample; the device-side one-liner TAGS each value
  # (B/C/T) so host parsing never depends on column order — the busy file
  # reads "NN %" here, which broke the old positional split (gpu_clk_khz="%").
  local devcmd='r(){ local v; v=$(cat "$1" 2>/dev/null | head -1); [ -n "$v" ] || v=NA; printf "%s|%s\n" "$2" "$v"; }'
  [ -n "${SAM_BUSY:-}" ] && devcmd+="; r ${SAM_BUSY} B"
  [ -n "${SAM_CLK:-}" ]  && devcmd+="; r ${SAM_CLK} C"
  [ -n "${SAM_TEMP:-}" ] && devcmd+="; r ${SAM_TEMP} T"
  # NOTE: the loop must run inside a function — `local` at subshell top level
  # is a bash error and kills the sampler instantly (no sample.jsonl at all).
  _sampler_loop() {
    local out tag v busy clk temp
    while :; do
      busy=NA clk=NA temp=NA
      # set -e + pipefail are inherited from run.sh: one transient adb blip
      # would otherwise kill the whole sampler (no sample.jsonl at all).
      out=$(dsh "$devcmd" 2>/dev/null | tr -d '\r') || out=""
      while IFS='|' read -r tag v; do
        case $tag in B) busy=$v ;; C) clk=$v ;; T) temp=$v ;; esac
      done <<<"$out"
      busy=${busy%%[!0-9]*}; [ -n "$busy" ] || busy=NA
      clk=${clk%%[!0-9]*};  [ -n "$clk" ]  || clk=NA
      temp=${temp%%[!0-9]*}; [ -n "$temp" ] || temp=NA
      printf '{"t":%s,"gpu_busy_pct":"%s","gpu_clk_khz":"%s","gpu_temp_c":"%s"}\n' \
        "$(date +%s)" "$busy" "$clk" "$temp" >> "$dir/sample.jsonl"
      sleep "$GPU_SAMPLE_INTERVAL"
    done
  }
  (
    _sampler_loop
  ) &
  SAMPLE_PID=$!
  log "GPU sampler started (interval ${GPU_SAMPLE_INTERVAL}s, busy=${SAM_BUSY:-none} clk=${SAM_CLK:-none} temp=${SAM_TEMP:-none})"
}

stop_sampler() { # <rundir>
  [ -n "${SAMPLE_PID:-}" ] || return 0
  kill "$SAMPLE_PID" 2>/dev/null || true
  wait "$SAMPLE_PID" 2>/dev/null || true
  SAMPLE_PID=""
  local out="$1/sample.jsonl"
  if [ -f "$out" ]; then
    log "GPU sampler stopped: $(wc -l < "$out") samples in $out"
  else
    warn "no samples captured"
  fi
}

# --- SurfaceFlinger frame times --------------------------------------------------
# Header lines in --latency output look like:
#   Display 4630947039571902866 (frame timeline):
# The display id is what --latency takes. Duo lists the main display first;
# override the exact layer/display with AB_SF_LAYER.
sf_collect() { # <rundir> [layer-or-display-id]
  local dir="$1" layer="${2:-${AB_SF_LAYER:-}}"
  if [ -z "$layer" ]; then
    local hdr
    local hdr_=$(dsh "dumpsys SurfaceFlinger --latency 2>/dev/null" 2>/dev/null)
    hdr=$hdr_
    layer=$(awk '/frame timeline/{print $2; exit}' <<<"$hdr")
  fi
  [ -n "$layer" ] || { warn "SF: no display found in --latency output"; return 0; }
  log "SF layer: $layer"
  dsh "dumpsys SurfaceFlinger --latency '$layer'" > "$dir/sf-latency.txt" 2>&1
  # per-frame interval (ms) between consecutive frame timestamps
  awk 'NF>=2 && $1 ~ /^[0-9]+$/ {if (p!="") print ($1-p)/1000000; p=$1}' "$dir/sf-latency.txt" > "$dir/sf-frame-times-ms.txt"
}

# --- app frame stats -------------------------------------------------------------
gfxinfo_reset() { # <pkg>
  [ -n "${1:-}" ] || return 0
  dsh "dumpsys gfxinfo $1 reset" >/dev/null 2>&1 || true
}
gfxinfo_collect() { # <rundir> <pkg>
  local dir="$1" pkg="${2:-}"
  [ -n "$pkg" ] || { warn "gfxinfo: no package (set AB_GFX_PKG); skipping"; return 0; }
  dsh "dumpsys gfxinfo $pkg" > "$dir/gfxinfo.txt" 2>/dev/null
}

# --- logcat (whole A/B; report.py slices per run) ---------------------------------
logcat_start() { # <rundir>
  [ "${AB_LOGCAT:-1}" = "1" ] || return 0
  [ -z "${LOGCAT_PID:-}" ] || return 0
  dsh "logcat -c" 2>/dev/null || true
  dsh "logcat -v time -b main -b system -b crash" > "$1/logcat.log" 2>&1 &
  LOGCAT_PID=$!
  log "logcat capture -> $1/logcat.log"
}
logcat_stop() {
  [ -n "${LOGCAT_PID:-}" ] || return 0
  kill "$LOGCAT_PID" 2>/dev/null || true
  wait "$LOGCAT_PID" 2>/dev/null || true
  LOGCAT_PID=""
}

# --- context snapshot (environment of the run) -------------------------------------
context_snapshot() { # <rundir> [pkg]
  local dir="$1" pkg="${2:-}"
  {
    echo "ts=$(host_ts)"
    echo "epoch=$(host_epoch)"
    echo "model=$(dsh 'getprop ro.product.model' 2>/dev/null | tr -d '\r')"
    echo "cpu_abi=$(dsh 'getprop ro.product.cpu.abi' 2>/dev/null | tr -d '\r')"
    if [ -n "$pkg" ]; then
      echo "pkg_version=$(dsh "dumpsys package $pkg" 2>/dev/null | grep -m1 versionName | tr -d '\r')"
    fi
    echo "battery=$(dsh 'dumpsys battery' 2>/dev/null | grep -E 'level|temperature' | tr -d '\r' | tr '\n' ' ')"
    echo "adb_serial=$ADB_SERIAL"
  } | while IFS= read -r line; do emit_jsonl "$dir/context.jsonl" "$line"; done
}
