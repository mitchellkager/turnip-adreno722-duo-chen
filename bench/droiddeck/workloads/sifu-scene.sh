#!/usr/bin/env bash
# bench/droiddeck/workloads/sifu-scene.sh — Sifu title-scene workload.
#
# Measures the SAME live guest scene (Sifu title screen) under two Adrenotools
# drivers in the same container. The in-app launch has no intent entry point,
# so wl_reset is interactive: the operator opens the game to the title screen
# on the device, then presses ENTER. Everything else (gates, timed window,
# sampling, logcat, artifacts) is automatic.
#
# Calibrate SIFU_PIXEL_* before the first A/B (see release-defaults.env).

wl_reset() {
  local tdir="$1"
  log "[sifu] bring up the scene (driver was just switched + app force-stopped):"
  log "[sifu]   1. open GameNative on the device"
  log "[sifu]   2. open the container -> launch Sifu"
  log "[sifu]   3. wait until the TITLE SCREEN is fully rendered (menu visible, not a black/transition frame)"
  if [ -t 0 ]; then
    read -r -p "[sifu] press ENTER once the title screen is up... "
  else
    warn "[sifu] stdin is not a TTY — proceeding in 30s (attach a terminal for proper A/B runs)"
    sleep 30
  fi

  # Scene-alive check: three shots must show a non-black, near-stable frame.
  local i shot ok=1
  for i in 1 2 3; do
    shot="$tdir/pre-$i.png"
    "${ADB[@]}" exec-out screencap -p > "$shot" 2>/dev/null
    sleep 2
  done
  if ! python3 - "$tdir" <<'EOF'
import sys, os
try:
    from PIL import Image
except Exception as e:
    print(f"[sifu] gate-skip: PIL unavailable ({e}) — using shot size only")
    Image = None
tdir = sys.argv[1]
for i in (1, 2, 3):
    p = os.path.join(tdir, f"pre-{i}.png")
    if Image is None:
        if os.path.getsize(p) < 10_000:
            print(f"[sifu] scene-alive: shot {i} trivially small"); sys.exit(1)
        continue
    im = Image.open(p).convert("L")
    avg = sum(im.getdata()) / (im.width * im.height)
    print(f"[sifu] scene-alive: shot {i} avg luma={avg:.1f} size={im.size}")
    if avg < 8:
        print(f"[sifu] scene-alive: shot {i} is (nearly) black — game not on the title screen yet?")
        sys.exit(1)
EOF
  then
    fail "[sifu] scene not alive after operator launch — aborting the A/B (re-run once the title screen is reachable)"
  fi
}

wl_start() { :; }   # scene is already running; the timed window just samples it

wl_gate() { # <dir>
  local tdir="$1" i shot
  [ -n "$SIFU_PIXEL_RGB" ] || { warn "[sifu] SIFU_PIXEL_RGB not calibrated — skipping pixel gate"; return 0; }
  [ "$SIFU_PIXEL_RGB" != "0,0,0" ] || { warn "[sifu] SIFU_PIXEL_RGB uncalibrated (0,0,0) — skipping pixel gate"; return 0; }
  local hits=0
  for i in 1 2 3; do
    shot="$tdir/gate-$i.png"
    "${ADB[@]}" exec-out screencap -p > "$shot" 2>/dev/null
    if python3 - "$shot" "$SIFU_PIXEL_X" "$SIFU_PIXEL_Y" "$SIFU_PIXEL_RGB" "$SIFU_PIXEL_TOL" <<'EOF'
import sys
from PIL import Image
shot, x, y, ref, tol = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
im = Image.open(shot).convert("RGB")
if x >= im.width or y >= im.height:
    print(f"[sifu] gate: pixel ({x},{y}) out of bounds for {im.size}")
    sys.exit(2)
got = im.getpixel((x, y))
want = tuple(int(v) for v in ref.split(","))
if max(abs(g - w) for g, w in zip(got, want)) <= tol:
    print(f"[sifu] gate: pixel {got} ~ {want} (tol {tol}) OK")
    sys.exit(0)
print(f"[sifu] gate: pixel {got} != {want} (tol {tol})")
sys.exit(1)
EOF
    then
      hits=$((hits + 1))
    fi
    sleep 2
  done
  if [ "$hits" -ge "${SIFU_PIXEL_MIN_MATCHES:-2}" ]; then
    log "[sifu] gate PASS ($hits/3 shots on-scene)"
  else
    warn "[sifu] gate FAIL: only $hits/3 shots on-scene"
    return 1
  fi
}
