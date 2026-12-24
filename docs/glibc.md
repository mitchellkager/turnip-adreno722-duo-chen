# Linux/glibc build (Winlator and similar Linux containers)

Build and verify this driver as a **glibc** Vulkan ICD for Linux-on-ARM containers (Winlator,
Mobox, …) on arm64 Linux hosts — including **cross-building from an x86_64 build machine** with no
root.

## Why there are two ways to build glibc

The glibc build is the standard Adrenotools driver (`.so` + Vulkan ICD json + runtime `.so` files),
produced by `BUILD_TARGET=glibc`. It needs an arm64 glibc sysroot. Two paths:

- **On an arm64 Linux host** — the host *is* the build machine. The sysroot is the host's own
  `/` (`GLIBC_SYSROOT=/` or `GLIBC_SYSROOT=`), and the driver is built with the system
  `aarch64` `gcc`/`cc` (a normal native build).
- **Cross from x86_64** — `turnip_builder.sh` sets everything up automatically: it downloads
  Ubuntu's `gcc-aarch64-linux-gnu`/`g++-aarch64-linux-gnu` (Debian cross packages) for the
  compiler and assembles a minimal arm64 sysroot from `ports.ubuntu.com` `.deb` packages
  (`libc6`, `libdrm`, `libx11`, the `libxcb-*` set, `libxrandr`, `libxshmfence`,
  `libxkbcommon`), unpacked into `turnip_workdir/`. No root, no sudo — everything lands in the
  workdir. A meson cross-file (`turnip_workdir/glibc-aarch64.txt`) wires it together.

Both paths produce the same package: `out/710 720 & 722 v<version>-linux-glibc.tzst` (plus a
`GLIBC_TARGET_ZIP=1` zip for Adrenotools import when set).

## Build

The host needs no root and no Mesa build dependencies: the script fetches `bison`/`flex`
rootlessly (host-arch debs unpacked into `turnip_workdir/host-tools`, falling back to a
source build of bison when the packaged one cannot run off its prefix) and puts them on
`PATH` before Mesa's configure.

```sh
# cross build from an x86_64 machine (or an arm64 machine — auto-detected)
BUILD_VERSION=9.9 BUILD_TARGET=glibc bash turnip_builder.sh

# arm64 Linux host, host sysroot, host compiler
GLIBC_SYSROOT=/ BUILD_VERSION=9.9 BUILD_TARGET=glibc bash turnip_builder.sh
```

Every release input is pinned in `release-defaults.env`. `turnip_builder.sh` clones Mesa, applies
the active `patches/` set plus `patches/glibc/`, and writes provenance files
(`out/build-info.env`, `out/patches-base.txt`, `out/patches-glibc-base.txt`).

Base requirements: `git`, `python3`, `patch`, `meson`, `ninja`, `unzip`, `curl`, `zip`, a C/C++
compiler. Extra for the glibc target:

- `glslangValidator` — mesa requires this *build-machine* program to compile the shader preamble of
  any freedreno-vulkan build (Ubuntu: `apt install glslang-tools`). If it is missing and there is
  no root for apt, the builder clones `KhronosGroup/glslang` and compiles it into
  `turnip_workdir/glslang-host/` (needs `cmake`); upstream renamed the binary to `glslang`, so the
  builder aliases it back to `glslangValidator`.
- cross path only: an arm64 toolchain — automatic unless `GLIBC_TC_HOME` points at an existing
  unpacked `gcc-aarch64-linux-gnu` (e.g. a `cross-toolchain` package layout), and an arm64 sysroot —
  automatic unless `GLIBC_SYSROOT` points at a ready one (must contain
  `usr/lib/aarch64-linux-gnu/libc.so.6`).

The build is fully cached in `turnip_workdir/`: toolchain, sysroot, glslang and the Mesa clone
survive re-runs; only the compile happens again.

## Runtime

The `.tzst`/zip contains `libvulkan_freedreno.so`, a Vulkan ICD json and the shared libraries the
driver links against (`libdrm`, `libx11`, `libxcb-*`, …). On the target device the container's own
glibc provides `libc.so.6`; the packaged runtime libs are for the X11/drm stack. Drop the contents
into the container's ICD directory (Winlator: the Adrenotools import path) and set
`VK_ICD_FILENAMES` to the json.

## Lineage

The glibc packaging (`.tzst`, ICD json, `TU_DEBUG`/KGSL glibc shims in `patches/glibc/`) is
inherited from the sherft2607 fork line. This doc describes the current cross-capable builder.
