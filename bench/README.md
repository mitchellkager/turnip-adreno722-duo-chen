# bench/ — driver A/B benchmark harness

One-shot A/B measurement of two Adrenotools (Turnip) drivers in the *same*
workload slot on the DroidDeck container stack, with automatic context
recording, per-interval GPU sampling, scene gates, and a markdown/csv report.

## Layout

```
bench/
  core/
    common.sh        shared helpers (adb wrapper, jsonl emission, fail/warn/log)
    capture.sh       context snapshot, GPU sampler, sf-latency, gfxinfo, logcat
    run.sh           the A/B loop (interleaved a/b runs, gates, manifest)
    report.py        report generator -> out/{workload.csv,comparison.md,sampling.md}
    stats.py         standalone stat helpers (jsonl-stats, frame-rate)
  droiddeck/
    driver.sh        platform layer: driver import/select/verify/revert via
                     run-as + ddt (mechanisms live-verified on the Duo)
    release-defaults.env  Duo defaults (adb serial, pkg, container, A/B shape)
    workloads/
      sifu-scene.sh  Sifu title-scene workload (interactive reset, pixel gate)
```

## Usage

From a terminal (stdin must be a TTY — the workload reset is interactive):

```bash
cd galeocerdo   # this repo
set -a; source bench/droiddeck/release-defaults.env
set +a
source bench/core/common.sh
source bench/droiddeck/driver.sh

bench/core/run.sh \
  --workload bench/droiddeck/workloads/sifu-scene.sh \
  --run-dir /tmp/abtest/sifu-a-b \
  --driver-a "$DRIVER_A_ZIP" \
  --driver-b "$DRIVER_B_ZIP" \
  --runs 5 --revert-after
```

`run.sh` reads `meta.json` (name/version) from each driver zip to identify the
sides; it refuses to run when both zips carry the same driver id. The optional
`AB_IMPORT_DRIVER <zip>` platform hook is called before each select when
defined (droiddeck's imports via `run-as .../import_driver`).

For each of `--runs N`, interleaved a/b runs:

1. import (if hook defined) + select + **verify** the driver actually serves
   the slot (a failed verify aborts — no bogus measurements);
2. `wl_reset` — interactive: you bring the workload to its fixed start state
   (game on the title screen) and press ENTER; a scene-alive check (3 shots,
   non-black) guards it;
3. `wl_start` (no-op for scene workloads), optional `wl_gate` (Sifu pixel
   reference — see calibration below), then the timed window:
   context snapshot (thermal state, clock, power cap, battery, cpu freq),
   GPU sampler (busy %/clock/temperature every `AB_GPU_SAMPLE_INTERVAL` s),
   SurfaceFlinger latency, gfxinfo reset → sleep `AB_DURATION` s → gfxinfo;
4. artifacts land in `run/out/r<N>_<a|b>/` (screencaps, sample.jsonl,
   sf-latency.txt, gfxinfo.txt, context.txt) plus `run/out/runs.jsonl` and
   `run/manifest.jsonl`;
5. force-stop the app (guest freezes on resume), `AB_COOLDOWN` s between runs.

`--revert-after` restores the pre-A/B driver selection (droiddeck: the
stock `dd` symlink). Without it the slot keeps the last driver — the final
log line says which.

### Analyse

```bash
python3 bench/core/report.py <run-dir>     # writes <run-dir>/out/*.md + csv
python3 bench/core/stats.py jsonl-stats <run-dir>/out/r1_a/sample.jsonl --field gpu_busy_pct --units pct
python3 bench/core/stats.py frame-rate <run-dir>/out/r1_a/sf-frame-times-ms.txt
```

`comparison.md` shows per-side medians (with min/max) for frame stats, GPU
busy/clock/temperature and power, with `gate=fail` runs excluded from the
aggregates. Sample values are raw kernel units (clock kHz, temperature °C
after mK normalization, power µA/µV); the report normalizes display.

### Calibrating the Sifu pixel gate

Once, with the game on its title screen:

```bash
adb -s 127.0.0.1:15557 exec-out screencap -p > /tmp/sifu.png
python3 -c "from PIL import Image; im=Image.open('/tmp/sifu.png'); print(im.size, im.getpixel((X,Y)))"
```

Pick a stable, non-black UI pixel (menu text/icon), then set
`SIFU_PIXEL_X/_Y/_RGB` (and optionally `SIFU_PIXEL_TOL`, default 6) in the
environment or `release-defaults.env`. Until calibrated, the gate skips itself
(runs are still recorded, gate=ok). The pixel gate samples 3 shots during the
timed window and requires ≥ `SIFU_PIXEL_MIN_MATCHES` (default 2) to pass.

## Environment knobs

| var | default | meaning |
|---|---|---|
| `ADB_SERIAL` | `127.0.0.1:15557` | device (gleen `~/bin/duo-adb` tunnel) |
| `DD_PKG` | `app.gamenative.beaker` | host app (run-as needs a debug build) |
| `DD_CONTAINER` | newest `.container` | workload container, e.g. `STEAM_3503440` |
| `AB_RUNS` | 5 | interleaved a/b run pairs |
| `AB_DURATION` | 60 | timed window per run (s) |
| `AB_COOLDOWN` | 30 | sleep between runs (s) |
| `AB_LOGCAT` | 1 | capture main/system/crash logcat |
| `AB_SF_LAYER` | auto (top layer) | SurfaceFlinger layer for latency |
| `AB_GFX_PKG` | `$DD_PKG` | gfxinfo target |
| `AB_GPU_SAMPLE_INTERVAL` | 2 | sampler period (s) |
| `DRIVER_A_ZIP` / `DRIVER_B_ZIP` | — | zip fallbacks when `--driver-*` absent |

## Known limitations

- Driver switching restarts the app; the guest must be re-launched by the
  operator (in-app launch has no intent entry point) — that is what the
  interactive `wl_reset` is for. Expect ~1 min of manual setup per run.
- Scene workloads measure a *static* scene (title screen): good for driver
  overhead/thermal/stability A/B, not for gameplay frame pacing. Gameplay
  workloads need a non-interactive reset or a recorded input replay.
- GPU power is read from kgsl io counters when present; the Adreno driver on
  this ROM may not expose per-interval energy, so power deltas can be
  unavailable — the report then omits the power columns.
- Sampling is polled (not interrupt-driven); `AB_GPU_SAMPLE_INTERVAL=1` is
  the practical floor over adb shell.
- `run-as` is unavailable on release builds of the host app; the Duo runs the
  beaker debug build (see `release-defaults.env`).
