# Static ICD diff — stock DD-Turnip v1.9.0 vs Turnip-Duo v9.9-glibc (item-100 / item-99)

Date: 2026-12-24 · Author: item-100 worker · Companion to `crash-analysis-r1b.md`

## TL;DR

The WSI-relevant extension diff between the two guest ICDs is exactly **one
extension: `VK_EXT_physical_device_drm`** — advertised by stock v1.9.0 (Arm A),
hidden by our v9.9-glibc build (Arm B). It is **not compiled out** of our
binary (string present, all 10 WSI/DRM extension strings present). It is
**runtime-gated out by an upstream turnip source check**: on the Android
KGSL node the driver deliberately does not advertise it. The guest in both
arms runs on the host KGSL kernel driver, so the gate always fires in the
guest. Stock v1.9.0 evidently predates (or is patched against) that gate.

This is a **one-line source patch**, not a meson/make flag: no build option
controls the extension, so the "flip a flag" option does not exist.

## Head-to-head

| | Arm A (working) | Arm B (crashes) |
|---|---|---|
| Driver (Linux/guest) | DD-Turnip v1.9.0 (stock, DroidDeck-built) | freedreno-guest 9.9-glibc (our `Turnip-Duo-v9.9-glibc-guest.zip`) |
| Mesa build string | not captured in bundle (stock .so on device; no root, not pulled) | `Mesa 27.0.0-devel (git-dbfb907dbf)` (from our .so) |
| Vulkan | 1.4 | 1.4 (ICD api_version from meta: 1.4.370 class) |
| GpuQuery driver version (Steam) | 26.99.99 (`k_EGpuDriverId_MesaTurnip`) | never reached (CEF crashed pre-first-frame) |
| Device name / ID | Turnip Adreno (TM) 722, 0x5143, 0x43020100 | same (probe S9 passed on our ICD) |
| Guest runtime | ubuntu-r1-rc7, proot, same launcher 0.9.0 (23) @ 020e35f | same |
| ICD manifest | stock ships `icd.json` with its driver dir | our zip ships `meta.json` + `.so` only; launcher generates `freedreno_icd.json` at import (path: `/data/user/0/com.droiddeck.launcher/files/linuxfs/usr/share/vulkan/icd.d/freedreno_icd.json`) |
| Environment at capture | thermal NONE | thermal SEVERE (caveat: SIGSEGV is not thermal-induced, but perf numbers across arms are not comparable) |

## Live extension delta (session.log, both arms, same Steam/gamescope boot)

| Extension | Arm A (stock) | Arm B (ours) |
|---|---|---|
| `VK_EXT_physical_device_drm` | **advertised** — `[Info] vulkan: physical device supports DRM format modifiers` | **hidden** — `[Warn] vulkan: physical device doesn't support VK_EXT_physical_device_drm` (gamescope logs the warn in B only) |

Note: Arm B logs **both** lines — `supports DRM format modifiers` (Info) and the
`doesn't support VK_EXT_physical_device_drm` (Warn) — so format-modifier
support is present; only the extension itself is absent from the device
extension list. The warn is logged by the guest **gamescope** (DroidDeck
prebuilt; source not in our trees), and is a warn, not a fatal — but it is the
only ICD-side delta observed live, and Arm B's CEF/zink SIGSEGV happens
seconds later in the same boot path (surface create OK → crash before
`Creating swapchain`).

Full live list of each arm's device extensions: not yet captured — the
`vkprobe exts` pass in the shared item-102 Arm B window will dump ours; stock
needs the same probe in an Arm A session (cheap, same binary).

## Static string grep (our .so, `strings | grep -x`)

| Extension | in our .so |
|---|---|
| `VK_EXT_physical_device_drm` | yes (×1) |
| `VK_EXT_swapchain_maintenance1` | yes |
| `VK_KHR_surface` | yes |
| `VK_KHR_xlib_surface` | yes |
| `VK_KHR_xcb_surface` | yes |
| `VK_KHR_wayland_surface` | yes |
| `VK_EXT_headless_surface` | yes |
| `VK_EXT_display_surface_counter` | yes |
| `VK_KHR_get_surface_capabilities2` | yes |
| `VK_EXT_image_drm_format_modifier` | yes |

Stock .so: not grepped (file lives in the device driver dir, unreachable
without root; `adb shell su 0` is not available on this build). If the
item-102 worker's harness can read the launcher's files dir (CDP/launcher
API), the path is
`/data/user/0/com.droiddeck.launcher/files/linux_vulkan_drivers/DD-Turnip_v1.9.0/libvulkan_freedreno.so`
— optional, the live session.log lines already settle the delta.

## Source-level mechanism (our tree, mesa @ dbfb907)

`src/freedreno/vulkan/tu_device.cc`:

```c
static bool
is_kgsl(struct tu_instance *instance)
{
   return strcmp(instance->knl->name, "kgsl") == 0;
}
...  /* in get_device_extensions() */
      .EXT_physical_device_drm = !is_kgsl(device->instance),   /* line 398 */
```

- The guest rootfs has no DRM kernel nodes; the only usable node is the host
  **KGSL** (name "kgsl"), so `is_kgsl()` is true in the guest and
  `VK_EXT_physical_device_drm` is removed from the advertised list.
- Related kgsl gate, line 3103: `if (!is_kgsl(...) && (device->fd >= 0))
  vk_device_set_drm_fd(...)` — for kgsl the DRM fd is never installed, so
  even with a forced advertisement the `vkGetPhysicalDeviceProperties2` DRM
  fields (`drmHasPrimary`/`drmHasRender` + major/minor, line ~1470) would
  report false/0. Stock v1.9.0 runs on the same kgsl node and works, so
  whatever stock reports in this state, the gamescope/zink/CEF path tolerates
  it (they feature-probe the extension, not the node).
- `VK_KHR_xlib_surface` / `VK_KHR_xcb_surface` are **not** kgsl-gated in this
  tree (unconditional `= true` in the extension table, lines 182/185) —
  consistent with our live Arm B session creating the gamescope Xlib surface
  successfully (`Made gamescope surface for xid`). No action needed.

## Build options (glibc guest variant, `turnip_builder.sh` `compile_glibc base`)

```
-Dplatforms=x11 -Dvulkan-drivers=freedreno -Dfreedreno-kmds=kgsl,msm
-Dvulkan-beta=true -Dshader-cache=enabled -Dxmlconfig=disabled
-Dopengl=false -Degl=disabled -Dgbm=disabled -Dglx=disabled
-Dllvm=disabled -Dzstd=disabled -Dvideo-codecs= -Dstrip=true
-Dbuildtype=release -Db_lto=false
```

- No meson option exists for `VK_EXT_physical_device_drm` or the other
  WSI/DRM extensions — they compile in unconditionally; advertisement is
  decided at runtime by the `is_kgsl()` gates above.
- `platforms=x11` gives xlib/xcb WSI; `freedreno-kmds=kgsl,msm` (msm pulls
  libdrm so `wsi_common_drm.c` compiles) matches the WSI DRM-image path.
  Nothing WSI-relevant is off.

## Verdict and item-99 fix candidate

- The item-99 hypothesis "extension compiled out → flip the build option" is
  **wrong in mechanism, right in target**: nothing to flip; the fix is a
  one-line patch in `tu_device.cc` (force `.EXT_physical_device_drm = true`,
  at minimum when the kgsl node is open), rebuild via
  `turnip_builder.sh` (glibc `base` variant), re-zip, re-import, and re-run
  one Arm B Steam session to check whether the gamescope warn disappears and
  the CEF zink SIGSEGV clears.
- Confidence: **medium**. This is the only ICD-side delta found so far and it
  sits exactly on the crashing path, but the crash is in the CEF process and
  the gamescope log line is a warn. The shared Arm B window's
  `vkprobe exts` live dump (+ optional stock .so grep) will harden or refute
  the extension list before the patch is worth building.
- Per coordinator instruction the rebuild is **noted, not started** (it is a
  patch + full mesa rebuild, outside the 30-minute one-flag budget).

## Still open (for the shared item-102 Arm B window)

1. `vkprobe exts` in our ICD: full live device extension list (binary:
   `gurnard/bench/droiddeck/vkprobe/vkprobe`, run via
   `droiddeckctl guest --stdin bash -c "cat > /tmp/vkprobe && chmod +x /tmp/vkprobe" < <binary>`,
   then `droiddeckctl guest --timeout 30 /tmp/vkprobe exts`).
2. Same probe in an Arm A (stock) session for the matching stock list —
   cheap and makes the table live-verified on both arms.
3. Optional: stock .so string grep via launcher/CDP file read (path above).
4. `guest ls -la /dev/dri /dev/kgsl*` + `guest ls /tmp/dumps` in the Arm B
   window (node visibility + any coredumps).
