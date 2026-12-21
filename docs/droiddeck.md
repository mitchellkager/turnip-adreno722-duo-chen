# DroidDeck (Retroid Pocket Duo)

Build, install and verify this driver as the **DroidDeck** display/compositor driver on the Retroid
Pocket Duo (Droid-Deck guest environment, Android 16).

## Why DroidDeck only needs the Android (bionic) build

DroidDeck's display compositor runs in the host Android (bionic) process and loads the imported
package's `libvulkan_freedreno.so` as its Vulkan ICD. The `BUILD_TARGET=android` build is exactly the
package DroidDeck consumes — no glibc/Linux build is needed. The package is the standard Adrenotools
format: `meta.json` + `libvulkan_freedreno.so` at the zip root (the same layout the in-app "Import an
AdrenoTools zip" picker expects).

## Build

```sh
BUILD_VERSION=15.2.1 BUILD_TARGET=android bash turnip_builder.sh
```

Every release input is pinned in `release-defaults.env` (single source of truth): Mesa
`dbfb907dbf0dcc32f49434c7d4d1ba81876ad280`, Android NDK r29 (`29.0.14206865`, pinned SHA-1), full LTO,
zstd, and the PGO profile `profiles/pgo_v1521.profdata` (52 Duo captures). `turnip_builder.sh` clones
Mesa, applies the active `patches/` set, and writes `out/Turnip-Duo-v15.2.1.zip` plus provenance files
(`out/build-info.env` with the Mesa commit and NDK, `out/patches-base.txt` with every applied patch).

Requirements: `git`, `python3`, `patch`, `meson` (1.12.1), `ninja`, `flex`, `bison`,
`glslangValidator`, `unzip`, `curl`, `zip`; Android NDK r29 — either point `ANDROID_NDK_HOME` at an
existing checkout or let the builder download it (pinned SHA-1 checked). The Python `mako` build
dependency is installed automatically if missing.

Reproducibility: the release-gated `.so` hash is pinned in `release-defaults.env`
(`ANDROID_GATED_SO_SHA256`), and the published v15.2.1 zip SHA-256 is in the README table. Our
local rebuild is deterministic (two runs, identical bytes) but its `.so` does **not** match the
gated pin — upstream CI runs on a pinned ubuntu-24.04 toolchain that we have not fully reproduced.
See [Provenance of our build](#provenance-of-our-build). Verify any built `.so` and zip with
`sha256sum` against those pins before trusting them.

## Install on the Duo

1. Copy the zip to the device, e.g. `adb push Turnip-Duo-v15.2.1.zip /sdcard/Download/`.
   Recommended source: the official release zip — download it and check SHA-256 against the README
table (`11932bc7a0d8010ca620574c8a32595145d9d5c65f72e8d0147a2e0dcf554ebc`, verified 2026-12-21).
   Use a locally built zip only after it matches the gated `.so` pin.
2. In DroidDeck open the driver settings and use **"Import an AdrenoTools zip"** to pick the zip.
3. Check the install log at
   `/sdcard/Android/data/com.droiddeck.launcher/files/driver-setup.txt`; a successful import records
   `install.begin`, then `install.ready driver=<package name> library=libvulkan_freedreno.so`, then
   `compositor.start`.

Switching drivers — including reverting to the stock DroidDeck turnip — is the same picker: import the
other package.

## Runtime environment

DroidDeck injects `TU_DEBUG`, `VK_DRIVER_FILES`, `VK_ICD_FILENAMES` and a shader-cache path into the
session, so turnip logging (`TU_DEBUG=...`) and driver selection are reachable from the session without
any extra setup on the device.

## Provenance of our build

- Base: `chendo24/turnip-adreno722-duo`, `main` @ `10a32f3a` ("Turnip Duo v15.2.1 for Adreno 722"),
  released 2026-12-20. This fork adds the doc in this file and the README pointer only; no build-input
  changes.
- Mesa: 27.0.0-devel @ `dbfb907dbf0dcc32f49434c7d4d1ba81876ad280`; Android NDK r29
  (`29.0.14206865`).
- Official release (used for the Duo install): zip SHA-256 `11932bc7a0d8010ca620574c8a32595145d9d5c65f72e8d0147a2e0dcf554ebc`
  — download from the 15.2.1 release verified byte-identical to the published value on 2026-12-21; its
  `.so` is `09b2795c…` = `ANDROID_GATED_SO_SHA256`.
- Local rebuild (2026-12-21, t470, NDK r29 `29.0.14206865` + pinned patch set `25e9860e…`,
  meson 1.12.1): deterministic — two full rebuilds produced identical bytes — zip `69fbfc9b120685f2d7be92df24ca5c995bb59b233e7c75b2f0a4a1865d7f1657`,
  `.so` `613116269d51eaf7df4e1da8caf82ada9fe22febf283299fc0cb03d625025e53` (same size as the
  official `.so`, `meta.json` identical). The `.so` does **not** match the gated pin; suspected
  host-toolchain drift vs the pinned ubuntu-24.04 CI (Python 3.13 vs 3.12, ninja/flex/bison/glslang
  versions). Not used for the Duo install; kept as the from-source fallback.
  Build logs + both zips preserved at `/home/mkager/turnip-build-chen/` on t470.

## Hardware verification (RP Duo, DroidDeck)

Status: **in progress** (2026-12-21, first Duo test of the 15.2.1 line). Planned checks:

1. DroidDeck boots with the imported driver (`compositor.start` in `driver-setup.txt`).
2. Sifu (Steam/Proton) main menu, pixel probe at the menu art that renders RGB(96,25,20) on native
   Android.
3. F4 (Steam/Proton) — the benchmark workload from the previous A/B.

Historical A/B on the **previous** fork (sherft2607 line, our v7.1, 2026-12-18), for reference:

| Display driver | Result |
|---|---|
| Stock DroidDeck turnip 25.1.0 | Sifu does not boot at all |
| Turnip-Duo v5.1 | Boots to the menu, but blueshifted: the pixel rendered RGB(10,14,92) |
| **710 720 & 722 v7.1** | **Menu renders with correct colors (pixel = RGB(96,25,20))** |

Note on the v5.1 blueshift: Mesa `74920caaa0be`'s SUBPASS_FENCE series gated the subpass-barrier
`FD_CACHE_INVALIDATE + WFI` inside `CP_COND_REG_EXEC(RENDER_MODE == SYSMEM)`, but
`tu_subpass_barrier(..., true)` is emitted *before* `tu6_sysmem_render_begin` sets `RM6_DIRECT_RENDER` —
the conditional skipped the invalidate, so offscreen sysmem RTT textures kept stale UCHE lines (the blue
cast, plus a hang on the present path). Our v7.1 patch `25-tu-fix-subpass-fence-sysmem.py` restored the
unconditional invalidate. The 15.2.1 line configures `has_subpass_fence = false` for a722, which avoids
that path; hardware confirmation pending.

## Lineage

Base driver by vauzi (turnip-adreno722); Duo tuning by sherft2607 (v1→v7.1) and chendo24
(v8→v15.2.1). The earlier fork `mitchellkager/turnip-adreno722-duo` (sherft line, v7.1) is deprecated —
see its README.
