# Item-100 live A/B pass — Arm B crash analysis (r1_b, 2026-12-24 21:53–21:54)

Pass: `run-item100-followup.sh` (galeocerdo), run dir `gurnard/bench/droiddeck/results/item100-live-ab`, finished 21:54:24, exit 0 (harness OK; one arm failed).

## Verdict

- **Arm A — DD-Turnip_v1.9.0 (stock DroidDeck ICD): PASS.** Session 21:38:21 → 21:53:56 (15m35s), live frames the whole time (1194 commit fences/10s at 21:53:48), clean exit rc=0, host crash buffer empty.
- **Arm B — freedreno-guest (9.9-glibc ICD): FAIL.** Guest exited **status 139** at 21:54:13, **firstFrame=false** (no frame ever presented). Cause: the Steam client's CEF UI process **SIGSEGV'd inside the guest** during Vulkan swapchain creation — ~13 s after gamescope start, before the first frame.

## Crash chain (all on-disk, `out/r1_b/session-bundle/`)

1. `session.log:52` — gamescope (running with the freedreno-guest ICD) warns:
   `[Warn] vulkan: physical device doesn't support VK_EXT_physical_device_drm`
   (Arm A instead logs `physical device supports DRM format modifiers`, `session.log:65`.)
2. `session.log:185-186` — 21:54:13, CEF UI process creates its Gamescope surface
   (`Made gamescope surface for xid: 0xa00002`, surface 0x80000000005, FROG_gamescope_wsi layer).
   **The `Creating swapchain` line that follows this in Arm A (A `session.log:201-204`) never appears in Arm B.**
3. `session.log:187` + `:324` — `12/24 21:54:13 Failed writing minidump, nothing to upload.` (twice; handler installed at :149/:154, dump dir `/tmp/dumps`).
4. `session.log:188-323` — ~136× `ProcessMessagesFromChild: failed to read header data from socket - exiting` (Steam client parent reaping the dead child).
5. `session.log:325-326` — `.../droiddeck-session: line 1051: 10970 Segmentation fault  /usr/bin/steam_client -no-cef-sandbox -cef-ozone-platform=x11` → `== steam exited rc=139`.
6. `entry-349f2d4ed34a4acb.complete:1` — `collected: session stopped at 2026-12-24 21:54:15`.
7. No `gpu_topology` GpuQuery response anywhere in Arm B (Arm A: `session.log:236-259`, `Turnip Adreno (TM) 722`, `k_EGpuDriverId_MesaTurnip` 26.99.99, VRAM 5.4 GB) — steamsysinfo never got to run.
8. Host-side: `crash.log` in BOTH bundles is the empty-crash-buffer file (identical, 294 B) — the SIGSEGV is inside the guest, so there is no Android tombstone.

## Interpretation

The freedreno-guest 9.9-glibc ICD boots the guest fine (gamescope + zink enumerate the device,
`pEngineName: mesa zink`, device name reported as `Turnip Adreno (TM) 722` in both arms), and even
vkprobe (with the guest-ABI fix) now passes device creation (S9) on it. The failure is one step
deeper: when the Steam UI's GL-on-Vulkan client moves from `vkCreateXlibSurface` to
swapchain/extension setup, the process segfaults. The only logged ICD capability delta is the
missing `VK_EXT_physical_device_drm` (warning #1 above). **Exact fault site not yet confirmable
from these logs** — the minidump write failed and there is no guest backtrace in the bundle.

## What the next live window needs (to pin the fault site)

1. Re-run Arm B with guest kernel `dmesg` captured (the guest kernel logs the segfaulting pid +
   faulting PC, e.g. `cefclient[...]: unhandled signal 11`), plus `ls /tmp/dumps` after the crash.
2. Under the same ICD, dump the full extension list the ICD exposes (guest-side `vulkaninfo` or
   vkprobe extension query) and diff against DD-Turnip v1.9.0 — in particular
   `VK_EXT_physical_device_drm`, `VK_EXT_swapchain_maintenance1`, and the WSI surface extensions.

## Harness note (flagged, fix pending)

The scene-gate `SCENE LIVE` check passed on the **Steam client UI**, not Sifu — Sifu was not
installed at pass time (item-102 worker is re-downloading it, was at 3%). The 21:22 "Arm A lite"
control run that reported `SCENE LIVE poll 8 / 400 frames / shot.png 1.8MB` is therefore a
false positive. Gate needs to verify the *target app* has focus/foreground (app-window check), not
just "frames + color variance". Fix is queued on the harness; the Sifu re-run must not reuse the
old gate without it.
