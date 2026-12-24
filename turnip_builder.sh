#!/bin/bash
#
# Turnip builder for Adreno 710 / 720 / 722.
#
# Builds the Freedreno Vulkan driver (Turnip) from upstream Mesa and applies
# the optional patches in patches/. Two targets:
#   android  Android/Bionic build, packed as an AdrenoTools zip (default)
#   glibc    Linux glibc build with X11 WSI, packed as a .tzst for Winlator.
#            Must run on an aarch64 Linux host; it compiles natively.
#   zink     Android build of Zink (OpenGL on Vulkan) as libEGL_mesa.so +
#            libgallium_dri.so, for launchers that load Mesa EGL (MojoLauncher).
#            Zink dlopen()s libvulkan.so, so the launcher picks the Turnip.
#
# Usage:
#   BUILD_VERSION=14.6 bash turnip_builder.sh
#   BUILD_VERSION=14.6 BUILD_TARGET=glibc bash turnip_builder.sh
#   BUILD_VERSION=14.6 BUILD_TARGET=zink bash turnip_builder.sh
#
# Settings (environment variables, all optional except BUILD_VERSION):
#   BUILD_VERSION     Release version, e.g. 14.6 (used in zip name and meta.json)
#   BUILD_TARGET      android (default), glibc or zink
#   MESA_REPO         Mesa git repository   (default: upstream GitLab)
#   MESA_REF          Branch, tag or commit (default: main)
#   BUILD_VARIANTS    Which builds to make: "all" (default), or a space
#                     separated list such as "base" or "base lf"
#   PATCH_DIR         Patch folder          (default: ./patches)
#   OUT_DIR           Output folder         (default: ./out)
#   ANDROID_NDK_HOME  Use an existing NDK instead of downloading NDK_VERSION
#   NDK_VERSION       NDK to download       (default: android-ndk-r29)
#   ANDROID_CPU_FLAGS Target ARM64 flags    (default: armv8.6-a+dotprod+fp16, Cortex-A720)
#   ANDROID_LINK_FLAGS LLD link flags       (default: -Wl,-O3,--lto-O3,--icf=safe,--gc-sections)
#   ANDROID_LTO       full (default), thin, or false
#   ANDROID_ZSTD      1 (default, static hidden libzstd 1.5.7) or 0
#   ANDROID_PGO       off (default), gen, or path to merged .profdata
#   ANDROID_PGO_DIR   On-device profraw output dir when ANDROID_PGO=gen
#   PATCH_ONLY=1      Clone and apply patches, then stop (no NDK, no compile).
#                     Handy for checking whether patches still apply to main.
#   GLIBC_ICD_LIBRARY_PATH  library_path written to the glibc ICD json
#                     (default: /data/data/com.winlator/files/rootfs/lib/libvulkan_freedreno.so)
#   GLIBC_EXTRA_LIBS  Host libraries copied into the .tzst next to the driver
#                     when the driver links them (default: libxcb-xfixes.so.0,
#                     which the upstream X11 WSI needs and Winlator lacks)
#   GLIBC_ROOTFS_LIBS Libraries the target rootfs provides; the build fails if
#                     the driver needs one that is in neither list
#   GLIBC_CROSS       auto (default: cross-compile when the host is not aarch64,
#                     native when it is), 1 to force cross, 0 to force native.
#                     Cross mode needs Ubuntu's aarch64-linux-gnu toolchain:
#                     use the system install (apt-get install gcc-aarch64-linux-gnu
#                     g++-aarch64-linux-gnu) or let the builder unpack its own
#                     copy into turnip_workdir (no root needed).
#   GLIBC_SYSROOT_SUITE Ubuntu arm64 release providing the cross-compile sysroot
#                     (default: noble = glibc 2.39, the floor DroidDeck's own
#                     guest-runtime drivers are built against; jammy=2.35,
#                     focal=2.31). Built with apt --download-only into a scratch
#                     root, same approach as DroidDeck's scripts/linux_sysroot.sh.
#   GLIBC_SYSROOT     Reuse an existing sysroot dir instead of downloading one
#   GLIBC_CPU_FLAGS   -march/-mtune for the glibc build
#                     (default: -march=armv8.2-a+dotprod -mtune=generic, safe on
#                     any Q7790 guest; the Android target's armv8.6 flags also
#                     work, it is the same silicon)
#   GLIBC_TARGET_ZIP  1 (default): also emit a guest-runtime .zip (meta.json +
#                     libvulkan_freedreno.so) for the DroidDeck/Adrenotools
#                     "Add driver" slot, 0 for the .tzst only
#   GLIBC_ZIP_NAME    Driver name in the guest-runtime zip's meta.json
#                     (default: freedreno-guest; do not reuse "freedreno",
#                     the preinstalled driver's name)
#
# Patch folder layout (see patches/README.md):
#   patches/*.patch|*.diff|*.py|*.sh   applied to every build, in name order
#   patches/variants/<name>/...        extra patches for the <name> variant,
#                                      which is built as a separate zip
#                                      (.py/.sh patches get BUILD_VARIANT=<name>)
#   patches/glibc/...                  extra patches for the glibc target only
#   patches/zink/...                   extra patches for the zink target only
#                                      (zink builds ignore patches/variants/)
#   anything else (README, sub folders, *.off) is ignored

set -euo pipefail

green='\033[0;32m'
yellow='\033[0;33m'
red='\033[0;31m'
nocolor='\033[0m'

rootdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workdir="$rootdir/turnip_workdir"
srcdir="$workdir/mesa"

if [ -f "$rootdir/release-defaults.env" ]; then
	# shellcheck source=release-defaults.env
	source "$rootdir/release-defaults.env"
fi

BUILD_VERSION="${BUILD_VERSION:-}"
MESA_REPO="${MESA_REPO:-https://gitlab.freedesktop.org/mesa/mesa}"
MESA_REF="${MESA_REF:-dbfb907dbf0dcc32f49434c7d4d1ba81876ad280}"
BUILD_VARIANTS="${BUILD_VARIANTS:-all}"
PATCH_DIR="${PATCH_DIR:-$rootdir/patches}"
OUT_DIR="${OUT_DIR:-$rootdir/out}"
NDK_VERSION="${NDK_VERSION:-android-ndk-r29}"
NDK_LINUX_SHA1="${NDK_LINUX_SHA1:-87e2bb7e9be5d6a1c6cdf5ec40dd4e0c6d07c30b}"
PATCH_ONLY="${PATCH_ONLY:-0}"
ALLOW_FUZZ="${ALLOW_FUZZ:-0}"
BUILD_TARGET="${BUILD_TARGET:-android}"
GLIBC_ICD_LIBRARY_PATH="${GLIBC_ICD_LIBRARY_PATH:-/data/data/com.winlator/files/rootfs/lib/libvulkan_freedreno.so}"
GLIBC_EXTRA_LIBS="${GLIBC_EXTRA_LIBS-libxcb-xfixes.so.0 libxcb-sync.so.1 libxshmfence.so.1}"
# Libraries the Winlator rootfs is known to provide: the NEEDED list of the
# official Winlator Turnip packages (24.1.0, 25.0.0, 26.0.3). The glibc build
# fails if the driver needs anything outside this list and GLIBC_EXTRA_LIBS,
# because such a driver does not load (VK_ERROR_INCOMPATIBLE_DRIVER).
GLIBC_ROOTFS_LIBS="${GLIBC_ROOTFS_LIBS-libz.so.1 libdrm.so.2 libxcb.so.1 libX11-xcb.so.1 libxcb-dri3.so.0 libxcb-present.so.0 libxcb-randr.so.0 libxcb-shm.so.0 libstdc++.so.6 libm.so.6 libgcc_s.so.1 libc.so.6 ld-linux-aarch64.so.1}"
GLIBC_CROSS="${GLIBC_CROSS:-auto}"
GLIBC_SYSROOT_SUITE="${GLIBC_SYSROOT_SUITE:-noble}"
GLIBC_SYSROOT="${GLIBC_SYSROOT:-}"
GLIBC_CPU_FLAGS="${GLIBC_CPU_FLAGS:--march=armv8.2-a+dotprod -mtune=generic}"
GLIBC_TARGET_ZIP="${GLIBC_TARGET_ZIP:-1}"
GLIBC_ZIP_NAME="${GLIBC_ZIP_NAME:-freedreno-guest}"

# CPU-side tuning for the Android builds (idea from turnip-sd865-z, change 4).
# Only the code that runs on the CPU (command recording, shader compiler) is
# affected. armv8.6-a+dotprod+fp16 matches every ISA extension exposed in
# /proc/cpuinfo across all 8 cores of the Retroid Pocket Duo's Dragonwing
# Q7790 (3x Cortex-A520 0xd80 + 5x Cortex-A720 0xd81): hardware LSE atomics,
# RCPC + RCPC2 (ilrcpc/ldapurb), FP16/FHM, dotprod, flagm/flagm2, frintts,
# jscvt, fcma, i8mm, bf16 — with zero SVE instructions (not exposed on Q7790).
# Full LTO (--lto-O3) + optional Clang 21 PGO + -fno-semantic-interposition +
# -fno-plt + -fomit-frame-pointer + -fno-unwind-tables + LLD ICF/GC maximize
# cross-TU inlining, eliminate PLT stub hops and dead unwind tables, and shrink
# .text for Cortex-A720 L1I cache locality.
# Set ANDROID_CPU_FLAGS= or ANDROID_LTO=false for a plain build.
ANDROID_CPU_FLAGS="${ANDROID_CPU_FLAGS--march=armv8.6-a+dotprod+fp16 -mtune=cortex-a720 -fno-semantic-interposition -fno-plt -fomit-frame-pointer -fno-unwind-tables -fno-asynchronous-unwind-tables -ffunction-sections -fdata-sections}"
ANDROID_LINK_FLAGS="${ANDROID_LINK_FLAGS--Wl,-O3,--lto-O3,--icf=safe,--gc-sections}"
ANDROID_LTO="${ANDROID_LTO:-full}"
ANDROID_ZSTD="${ANDROID_ZSTD:-1}"
ANDROID_PGO="${ANDROID_PGO:-off}"
ANDROID_PGO_DIR="${ANDROID_PGO_DIR:-/data/local/tmp/turnip_test/pgo}"
ZSTD_VERSION="${ZSTD_VERSION:-1.5.7}"
ZSTD_SHA256="eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3"

# The API level the NDK compiler targets, and the one Mesa is configured for.
# NDK r29 ships compilers up to android35; minApi reflects the actual runtime
# symbol version floor (LIBC_R = API 30).
ANDROID_API_TARGET="${ANDROID_API_TARGET:-35}"
ANDROID_MIN_API="${ANDROID_MIN_API:-30}"
sdkver="$ANDROID_API_TARGET"
cver="$ANDROID_API_TARGET"
platform_sdkver="$ANDROID_API_TARGET"

# Libraries MojoLauncher's own Mesa build needs from the phone. The zink build
# warns when Zink needs anything else that is not packed into the zip.
ZINK_SYSTEM_LIBS="${ZINK_SYSTEM_LIBS-libc.so libm.so libdl.so liblog.so libz.so libsync.so libnativewindow.so libhardware.so}"

# meta.json fields (defaults come from release-defaults.env)
DRIVER_NAME="${DRIVER_NAME:-Turnip Duo}"
DRIVER_DESCRIPTION="${DRIVER_DESCRIPTION:-Turnip for the Retroid Pocket Duo (Adreno 722)}"
DRIVER_AUTHOR="${DRIVER_AUTHOR:-vauzi, Duo tuning by sherft2607 & chendo24}"
ZIP_PREFIX="${ZIP_PREFIX:-Turnip-Duo}"

info(){ echo -e "${green}$*${nocolor}"; }
warn(){
	echo -e "${yellow}WARNING: $*${nocolor}" >&2
	if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning::$*"; fi
}
die(){
	echo -e "${red}ERROR: $*${nocolor}" >&2
	if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::error::$*"; fi
	exit 1
}

compute_patches_sha256(){
	if [ ! -d "$PATCH_DIR" ]; then
		echo "none"
		return
	fi
	(
		cd "$PATCH_DIR"
		find . -type f ! -name 'README.md' ! -name '*.off' | LC_ALL=C sort | xargs -r sha256sum | sha256sum | awk '{print $1}'
	)
}

run_all(){
	[ -n "$BUILD_VERSION" ] || die "BUILD_VERSION is not set (example: BUILD_VERSION=3.9 bash turnip_builder.sh)"

	case "$BUILD_TARGET" in
	android|glibc|zink) ;;
	*) die "BUILD_TARGET must be android, glibc or zink, not '$BUILD_TARGET'" ;;
	esac

	info "====== Turnip 710/720/722 v$BUILD_VERSION ($BUILD_TARGET) ======"
	check_deps
	mkdir -p "$workdir"
	rm -rf "$OUT_DIR"
	mkdir -p "$OUT_DIR"

	if [ "$PATCH_ONLY" != "1" ]; then
		case "$BUILD_TARGET" in
		android) prepare_ndk ;;
		glibc)   prepare_glibc ;;
		esac
	fi
	clone_mesa
	write_build_info

	local variant
	for variant in $(resolve_variants); do
		build_variant "$variant"
	done

	info "====== Done ======"
	ls -lh "$OUT_DIR"
}

check_deps(){
	local deps="git python3 patch"
	if [ "$PATCH_ONLY" != "1" ]; then
		deps="$deps meson ninja"
		case "$BUILD_TARGET" in
		android|zink)
			deps="$deps flex bison glslangValidator"
			;;
		glibc)
			# glslangValidator is a build-machine program that mesa requires for
			# any freedreno-vulkan build (it compiles the shader preamble); on
			# Ubuntu it is in the glslang-tools package. When it is missing, the
			# builder builds glslang from source into the workdir instead (needs
			# cmake), so it is not a hard requirement here. flex/bison are only
			# needed by the GL frontends this target does not build.
			if command -v glslangValidator >/dev/null 2>&1; then
				deps="$deps glslangValidator"
			else
				deps="$deps cmake"
			fi
			;;
		android)
			deps="$deps unzip curl zip"
			;;
		zink)
			deps="$deps unzip curl zip readelf patchelf"
			;;
		glibc)
			if [ "$GLIBC_CROSS" = "auto" ]; then
				if [ "$(uname -m)" = "aarch64" ]; then GLIBC_CROSS=0; else GLIBC_CROSS=1; fi
			fi
			if [ "$GLIBC_CROSS" = "1" ]; then
				# cc/c++ are the aarch64-linux-gnu cross toolchain, resolved in
				# prepare_glibc (system install or self-unpacked copy); readelf and
				# objdump must read aarch64 (standard multi-target binutils do).
				deps="$deps pkg-config tar zstd readelf objdump"
			else
				deps="$deps cc c++ pkg-config tar zstd readelf objdump"
				[ "$(uname -m)" = "aarch64" ] || die "the glibc target builds natively and needs an aarch64 host (this is $(uname -m)); set GLIBC_CROSS=1 to cross-compile"
			fi
			[ "$GLIBC_TARGET_ZIP" = "1" ] && deps="$deps zip"
			;;
		esac
	fi

	echo "Checking dependencies ..."
	local missing=0 dep
	for dep in $deps; do
		if command -v "$dep" >/dev/null 2>&1; then
			echo -e "$green - $dep found $nocolor"
		else
			echo -e "$red - $dep not found $nocolor"
			missing=1
		fi
	done
	[ "$missing" = "0" ] || die "please install the missing dependencies"

	if [ "$PATCH_ONLY" != "1" ] && ! python3 -c "import mako" >/dev/null 2>&1; then
		echo "Installing pinned python Mako (${PYTHON_MAKO_VERSION:-1.3.2}) ..."
		pip install "mako==${PYTHON_MAKO_VERSION:-1.3.2}" >/dev/null || die "could not install python mako"
	fi
}

prepare_ndk(){
	if [ -n "${ANDROID_NDK_HOME:-}" ]; then
		ndkroot="$ANDROID_NDK_HOME"
	else
		ndkroot="$workdir/$NDK_VERSION"
		if [ ! -d "$ndkroot" ]; then
			echo "Downloading $NDK_VERSION ..."
			curl -fL --retry 3 -o "$workdir/$NDK_VERSION-linux.zip" \
				"https://dl.google.com/android/repository/$NDK_VERSION-linux.zip"
			if [ "$NDK_VERSION" = "android-ndk-r29" ] && [ -n "${NDK_LINUX_SHA1:-}" ]; then
				local got_sha1
				got_sha1="$(sha1sum "$workdir/$NDK_VERSION-linux.zip" | awk '{print $1}')"
				[ "$got_sha1" = "$NDK_LINUX_SHA1" ] || die "$NDK_VERSION-linux.zip SHA-1 mismatch: $got_sha1 != $NDK_LINUX_SHA1"
			fi
			echo "Extracting $NDK_VERSION ..."
			unzip -q "$workdir/$NDK_VERSION-linux.zip" -d "$workdir"
			rm -f "$workdir/$NDK_VERSION-linux.zip"
		fi
	fi
	ndk="$ndkroot/toolchains/llvm/prebuilt/linux-x86_64/bin"
	if [ "${ALLOW_UNVERIFIED_NDK:-0}" != "1" ]; then
		local ndk_rev="unknown" clang_sha="missing" lld_sha="missing"
		if [ -f "$ndkroot/source.properties" ]; then
			ndk_rev="$(awk -F= '/^Pkg\.Revision/{gsub(/[[:space:]]/,"",$2); print $2}' "$ndkroot/source.properties")"
		fi
		[ -x "$ndk/clang" ] || die "NDK clang binary missing in $ndk"
		[ -x "$ndk/ld.lld" ] || die "NDK ld.lld binary missing in $ndk"
		clang_sha="$(sha256sum "$ndk/clang" | awk '{print $1}')"
		lld_sha="$(sha256sum "$ndk/ld.lld" | awk '{print $1}')"
		if [ -n "${NDK_EXPECTED_REVISION:-}" ] && [ "$ndk_rev" != "$NDK_EXPECTED_REVISION" ]; then
			die "NDK revision mismatch in $ndkroot: got '$ndk_rev', expected '$NDK_EXPECTED_REVISION' (set ALLOW_UNVERIFIED_NDK=1 to override)"
		fi
		if [ -n "${NDK_CLANG_SHA256:-}" ] && [ "$clang_sha" != "$NDK_CLANG_SHA256" ]; then
			die "NDK clang SHA-256 mismatch in $ndk: got $clang_sha, expected $NDK_CLANG_SHA256 (set ALLOW_UNVERIFIED_NDK=1 to override)"
		fi
		if [ -n "${NDK_LLD_SHA256:-}" ] && [ "$lld_sha" != "$NDK_LLD_SHA256" ]; then
			die "NDK ld.lld SHA-256 mismatch in $ndk: got $lld_sha, expected $NDK_LLD_SHA256 (set ALLOW_UNVERIFIED_NDK=1 to override)"
		fi
		echo "[NDK-VERIFY] root=$ndkroot revision=$ndk_rev clang=${clang_sha:0:12}... lld=${lld_sha:0:12}..."
	fi
	cver="$ANDROID_API_TARGET"
	if [ ! -x "$ndk/aarch64-linux-android${cver}-clang" ]; then
		local orig_cver="$cver"
		if [ -x "$ndk/aarch64-linux-android35-clang" ]; then
			cver="35"
		elif [ -x "$ndk/aarch64-linux-android34-clang" ]; then
			cver="34"
		else
			die "NDK compiler aarch64-linux-android${orig_cver}-clang not found in $ndk"
		fi
		warn "NDK compiler android${orig_cver} not found in $ndk; falling back to android${cver}"
	fi
	sdkver="$cver"
	platform_sdkver="$cver"

	local patches_sha256
	patches_sha256="$(compute_patches_sha256)"
	local pgo_mode="${ANDROID_PGO:-off}" pgo_base="none" pgo_sha256="none"
	local pgo_profraw_cnt="${ANDROID_PGO_PROFRAW_COUNT:-unknown}"
	local pgo_mesa_ref="${ANDROID_PGO_MESA_REF:-none}"
	local pgo_patches_sha256="${ANDROID_PGO_PATCHES_SHA256:-none}"
	if [ "$BUILD_TARGET" = "android" ]; then
		if [ "$pgo_mode" = "off" ] || [ -z "$pgo_mode" ]; then
			if [ "${ALLOW_NO_PGO:-0}" != "1" ]; then
				die "Android release builds require ANDROID_PGO (set ALLOW_NO_PGO=1 to build without PGO)"
			fi
			pgo_mode="off"
			pgo_profraw_cnt="0"
			pgo_mesa_ref="none"
			pgo_patches_sha256="none"
		elif [ "$pgo_mode" = "gen" ]; then
			pgo_profraw_cnt="0"
			pgo_mesa_ref="$MESA_REF"
			pgo_patches_sha256="$patches_sha256"
		else
			if [[ "$pgo_mode" != /* ]] && [ -f "$rootdir/$pgo_mode" ]; then
				pgo_mode="$rootdir/$pgo_mode"
			fi
			[ -f "$pgo_mode" ] || die "ANDROID_PGO profile not found: $pgo_mode"
			pgo_mode="$(realpath "$pgo_mode")"
			ANDROID_PGO="$pgo_mode"
			pgo_base="$(basename "$pgo_mode")"
			pgo_sha256="$(sha256sum "$pgo_mode" | awk '{print $1}')"
			if [ -n "${ANDROID_PGO_SHA256:-}" ] && [ "$pgo_sha256" != "$ANDROID_PGO_SHA256" ]; then
				die "ANDROID_PGO profile SHA-256 mismatch: $pgo_sha256 != $ANDROID_PGO_SHA256 ($pgo_mode)"
			fi
			if [ "${ALLOW_UNPINNED_PGO:-0}" != "1" ]; then
				if [ "$pgo_mesa_ref" = "none" ] || [ -z "$pgo_mesa_ref" ]; then
					die "ANDROID_PGO_MESA_REF must be pinned for PGO builds (set ALLOW_UNPINNED_PGO=1 to override)"
				fi
				if [ "$pgo_mesa_ref" != "$MESA_REF" ]; then
					die "ANDROID_PGO_MESA_REF mismatch: profile=$pgo_mesa_ref build=$MESA_REF (re-collect PGO or set ALLOW_UNPINNED_PGO=1)"
				fi
				if [ "$pgo_patches_sha256" = "none" ] || [ -z "$pgo_patches_sha256" ]; then
					die "ANDROID_PGO_PATCHES_SHA256 must be pinned for PGO builds (set ALLOW_UNPINNED_PGO=1 to override)"
				fi
				if [ "$pgo_patches_sha256" != "$patches_sha256" ]; then
					die "ANDROID_PGO_PATCHES_SHA256 mismatch: profile=$pgo_patches_sha256 patches=$patches_sha256 (re-collect PGO or set ALLOW_UNPINNED_PGO=1)"
				fi
			fi
			cp -f "$pgo_mode" "$OUT_DIR/$pgo_base"
		fi
	else
		pgo_mode="off"
		pgo_profraw_cnt="0"
		pgo_mesa_ref="none"
		pgo_patches_sha256="none"
	fi

	cat <<EOF >"$OUT_DIR/android-info.env"
NDK_VERSION=$(basename "$ndkroot"), compiler=android${cver}
ANDROID_API_TARGET=${cver}
ANDROID_MIN_API=${ANDROID_MIN_API}
ANDROID_CPU_FLAGS=${ANDROID_CPU_FLAGS:-none}
ANDROID_LINK_FLAGS=${ANDROID_LINK_FLAGS:-none}
ANDROID_LTO=${ANDROID_LTO:-false}
ANDROID_ZSTD=${ANDROID_ZSTD:-1}
ANDROID_PATCHES_SHA256=${patches_sha256}
ANDROID_PGO=${pgo_mode}
ANDROID_PGO_BASENAME=${pgo_base}
ANDROID_PGO_SHA256=${pgo_sha256}
ANDROID_PGO_PROFRAW_COUNT=${pgo_profraw_cnt}
ANDROID_PGO_MESA_REF=${pgo_mesa_ref}
ANDROID_PGO_PATCHES_SHA256=${pgo_patches_sha256}
EOF
}

clone_mesa(){
	echo "Fetching Mesa $MESA_REF from $MESA_REPO ..."
	rm -rf "$srcdir"
	git init -q "$srcdir"
	git -C "$srcdir" remote add origin "$MESA_REPO"
	# Fetching by name works for branches, tags and full commit hashes alike.
	git -C "$srcdir" fetch -q --depth=1 origin "$MESA_REF"
	git -C "$srcdir" -c advice.detachedHead=false checkout -q FETCH_HEAD

	MESA_COMMIT="$(git -C "$srcdir" rev-parse HEAD)"
	MESA_COMMIT_DATE="$(git -C "$srcdir" log -1 --format=%cs HEAD)"
	MESA_VERSION="$(tr -d '[:space:]' < "$srcdir/VERSION")"

	local header="$srcdir/include/vulkan/vulkan_core.h" vk_patch vk_major_minor
	vk_patch="$(sed -n 's/^#define VK_HEADER_VERSION \([0-9]\+\).*/\1/p' "$header")"
	vk_major_minor="$(sed -n 's/^#define VK_HEADER_VERSION_COMPLETE VK_MAKE_API_VERSION(0, \([0-9]\+\), \([0-9]\+\),.*/\1.\2/p' "$header")"
	VULKAN_VERSION="$vk_major_minor.$vk_patch"

	info "Mesa $MESA_VERSION, commit $MESA_COMMIT ($MESA_COMMIT_DATE), Vulkan $VULKAN_VERSION"
}

write_build_info(){
	cat <<EOF >"$OUT_DIR/build-info.env"
BUILD_VERSION=$BUILD_VERSION
MESA_REPO=$MESA_REPO
MESA_REF=$MESA_REF
MESA_COMMIT=$MESA_COMMIT
MESA_COMMIT_DATE=$MESA_COMMIT_DATE
MESA_VERSION=$MESA_VERSION
VULKAN_VERSION=$VULKAN_VERSION
EOF
}

# "base" is the build with only the common patches. Every folder under
# patches/variants/ adds one more build on top of it.
resolve_variants(){
	# Variants carry Turnip changes; Zink is built once.
	if [ "$BUILD_TARGET" = "zink" ]; then
		echo "base"
		return
	fi
	if [ "$BUILD_VARIANTS" != "all" ]; then
		echo "$BUILD_VARIANTS"
		return
	fi
	echo "base"
	local d
	if [ -d "$PATCH_DIR/variants" ]; then
		for d in "$PATCH_DIR"/variants/*/; do
			[ -d "$d" ] && basename "$d"
		done
	fi
	return 0
}

# Changes to tracked files and the list of untracked files, as one hash.
# Used to notice a patch that ran fine but changed nothing, which usually
# means its anchor no longer matches upstream code.
tree_state(){
	{
		git -C "$srcdir" diff HEAD --binary
		git -C "$srcdir" ls-files --others --exclude-standard
	} | sha1sum
}

# Applies every patch file directly inside $1, sorted by name.
# Appends "<name>\t<applied|no-change>" lines to $2.
apply_patch_dir(){
	local dir="$1" log="$2" f name before
	[ -d "$dir" ] || return 0

	local files=()
	while IFS= read -r f; do
		files+=("$f")
	done < <(find "$dir" -maxdepth 1 -type f \( -name '*.patch' -o -name '*.diff' -o -name '*.py' -o -name '*.sh' \) | LC_ALL=C sort)

	if [ "${#files[@]}" -eq 0 ]; then
		echo "No patches in ${dir#"$rootdir"/}"
		return 0
	fi

	for f in "${files[@]}"; do
		name="${f#"$PATCH_DIR"/}"
		echo "---- Applying $name"
		before="$(tree_state)"
		local used_fuzz=0
		case "$f" in
		*.patch|*.diff)
			if git -C "$srcdir" apply --check "$f" 2>/dev/null; then
				git -C "$srcdir" apply "$f"
			elif [ "$ALLOW_FUZZ" = "1" ] && (cd "$srcdir" && patch -p1 -N --dry-run --silent < "$f" >/dev/null 2>&1); then
				warn "git apply refused $name; applying with patch (fuzz) because ALLOW_FUZZ=1"
				(cd "$srcdir" && patch -p1 -N < "$f")
				used_fuzz=1
			else
				(cd "$srcdir" && git apply --check -v "$f") || true
				die "$name does not apply cleanly to Mesa $MESA_COMMIT (set ALLOW_FUZZ=1 to permit fuzz)"
			fi
			;;
		*.py)
			(cd "$srcdir" && python3 "$f") || die "$name failed"
			;;
		*.sh)
			(cd "$srcdir" && bash "$f") || die "$name failed"
			;;
		esac

		if [ "$(tree_state)" = "$before" ]; then
			warn "$name made no changes (already upstream, or its anchor no longer matches)"
			printf '%s\tno-change\n' "$name" >> "$log"
		elif [ "$used_fuzz" = "1" ]; then
			printf '%s\tapplied-fuzz\n' "$name" >> "$log"
		else
			printf '%s\tapplied\n' "$name" >> "$log"
		fi
	done
}

apply_checked_sed(){
	local desc="$1" file="$2" pre_pat="$3" sed_expr="$4" post_pat="$5" mode="${6:-match}"
	local fixlog="$OUT_DIR/android-ndk-fixes.txt"
	[ -f "$file" ] || die "NDK fix '$desc': file missing: $file"
	grep -Fq -- "$pre_pat" "$file" || die "NDK fix '$desc': pre-anchor not found in $file"
	sed -i "$sed_expr" "$file"
	if [ "$mode" = "absent" ]; then
		! grep -Fq -- "$post_pat" "$file" || die "NDK fix '$desc': target line still present in $file"
	else
		grep -Fq -- "$post_pat" "$file" || die "NDK fix '$desc': post-anchor not found in $file"
	fi
	printf '  [NDK-FIX] %s (%s)\n' "$desc" "${file#"$srcdir"/}"
	printf '%s\t%s\tapplied\n' "$desc" "${file#"$srcdir"/}" >> "$fixlog"
}

apply_android_ndk_fixes(){
	info "Applying Android/NDK fixes..."
	: > "$OUT_DIR/android-ndk-fixes.txt"
	apply_checked_sed \
		"native_handle buffer_handle_t typedef" \
		"$srcdir/include/android_stub/cutils/native_handle.h" \
		"typedef const native_handle_t* buffer_handle_t;" \
		's|typedef const native_handle_t\* buffer_handle_t;|typedef void* buffer_handle_t;|g' \
		"typedef void* buffer_handle_t;"
	apply_checked_sed \
		"u_gralloc_fallback handle cast" \
		"$srcdir/src/util/u_gralloc/u_gralloc_fallback.c" \
		", hnd->handle" \
		's|, hnd->handle|, (void *)hnd->handle|g' \
		", (void *)hnd->handle"
	apply_checked_sed \
		"vk_android anb->handle cast" \
		"$srcdir/src/vulkan/runtime/vk_android.c" \
		"anb->handle->" \
		's|anb->handle->|((const native_handle_t *)anb->handle)->|g' \
		"((const native_handle_t *)anb->handle)->"
	apply_checked_sed \
		"meson drop -Werror=gnu-empty-initializer" \
		"$srcdir/meson.build" \
		"-Werror=gnu-empty-initializer" \
		'/-Werror=gnu-empty-initializer/d' \
		"-Werror=gnu-empty-initializer" \
		"absent"
}

build_variant(){
	local variant="$1"
	local suffix="" label=""
	if [ "$variant" != "base" ]; then
		[ -d "$PATCH_DIR/variants/$variant" ] || die "variant '$variant' has no folder patches/variants/$variant"
		suffix="-$variant"
		label=" ($variant)"
	fi

	info "==== Building v$BUILD_VERSION$suffix ===="

	# Every variant starts from the same clean Mesa tree.
	git -C "$srcdir" reset -q --hard HEAD
	git -C "$srcdir" clean -q -fdx

	local patchlog="$OUT_DIR/patches-$variant.txt"
	: > "$patchlog"

	# .py/.sh patches can read the variant name from BUILD_VARIANT.
	export BUILD_VARIANT="$variant"
	apply_patch_dir "$PATCH_DIR" "$patchlog"
	if [ "$variant" != "base" ]; then
		apply_patch_dir "$PATCH_DIR/variants/$variant" "$patchlog"
	fi
	if [ "$BUILD_TARGET" = "glibc" ]; then
		apply_patch_dir "$PATCH_DIR/glibc" "$OUT_DIR/patches-glibc-$variant.txt"
	fi
	if [ "$BUILD_TARGET" = "zink" ]; then
		apply_patch_dir "$PATCH_DIR/zink" "$OUT_DIR/patches-zink.txt"
	fi

	git -C "$srcdir" diff --stat HEAD | tail -n 1

	if [ "$PATCH_ONLY" = "1" ]; then
		info "PATCH_ONLY=1, skipping compile for $variant"
		return 0
	fi

	if [ "$BUILD_TARGET" = "glibc" ]; then
		compile_glibc "$variant"
		package_tzst "$variant" "$suffix"
	elif [ "$BUILD_TARGET" = "zink" ]; then
		apply_android_ndk_fixes
		compile_zink
		package_zink
	else
		apply_android_ndk_fixes
		compile_mesa "$variant"
		package_zip "$variant" "$suffix" "$label"
	fi
}

# Cross-compile static libzstd.a for Android ARM64 so Mesa's shader disk cache
# uses fast zstd (5-10x faster than Android NDK's zlib) with zero extra NEEDED
# shared libraries and zero leaked dynamic symbols.
build_android_zstd(){
	local zinst="$workdir/zstd-android"
	local zver="$ZSTD_VERSION"
	local ztar="$workdir/zstd-${zver}.tar.gz"
	local zsrc="$workdir/zstd-${zver}"
	local flags_hash
	flags_hash="$(printf '%s' "$ANDROID_CPU_FLAGS" | sha256sum | cut -c1-12)"
	local stamp="$zinst/.stamp-${zver}-${cver}-${flags_hash}"

	if [ -f "$zinst/lib/libzstd.a" ] && [ -f "$zinst/lib/pkgconfig/libzstd.pc" ] && [ -f "$stamp" ]; then
		echo "Using cached static libzstd $zver ($zinst/lib/libzstd.a)"
		return 0
	fi

	echo "Building static Android ARM64 libzstd $zver ..."
	if [ ! -f "$ztar" ]; then
		curl -fL --retry 3 -o "$ztar" \
			"https://github.com/facebook/zstd/releases/download/v${zver}/zstd-${zver}.tar.gz"
	fi
	if [ "$zver" = "1.5.7" ]; then
		local got
		got="$(sha256sum "$ztar" | awk '{print $1}')"
		[ "$got" = "$ZSTD_SHA256" ] || die "zstd-$zver SHA-256 mismatch: $got != $ZSTD_SHA256"
	fi
	rm -rf "$zsrc" "$zinst"
	tar -xzf "$ztar" -C "$workdir"
	mkdir -p "$zinst/obj" "$zinst/lib/pkgconfig" "$zinst/include"

	local zcc="$ndk/aarch64-linux-android${cver}-clang"
	local zflags="-O3 -fPIC -fvisibility=hidden -DZSTD_DISABLE_ASM=1 -DXXH_NAMESPACE=ZSTD_ -I$zsrc/lib -I$zsrc/lib/common -Wno-unused-function $ANDROID_CPU_FLAGS"
	local srcs=()
	local f
	for f in "$zsrc"/lib/common/*.c "$zsrc"/lib/compress/*.c "$zsrc"/lib/decompress/*.c; do
		case "$(basename "$f")" in
		zstdmt_compress.c) continue ;;
		esac
		srcs+=("$f")
	done

	printf '%s\n' "${srcs[@]}" | xargs -P"$(nproc)" -I{} bash -c \
		'set -euo pipefail; src="$1"; out="$2/$(basename "$src" .c).o"; shift 2; "$@" -c "$src" -o "$out"' \
		_ {} "$zinst/obj" "$zcc" $zflags

	"$ndk/llvm-ar" rcsD "$zinst/lib/libzstd.a" "$zinst"/obj/*.o
	cp "$zsrc/lib/zstd.h" "$zsrc/lib/zstd_errors.h" "$zinst/include/"
	cat <<EOF >"$zinst/lib/pkgconfig/libzstd.pc"
prefix=$zinst
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: zstd
Description: fast lossless compression algorithm library (static)
Version: $zver
Libs: -L\${libdir} -lzstd
Cflags: -I\${includedir}
EOF
	rm -rf "$zinst/obj"
	touch "$stamp"
	echo "Built static libzstd.a ($(stat -c%s "$zinst/lib/libzstd.a") bytes)"
}

# NDK clang, cross file for aarch64 Android and a native file for the host
# tools Mesa builds. Shared by the android and zink targets.
setup_android_toolchain(){
	# Clang from the NDK is also used for the host tools Mesa builds.
	mkdir -p "$workdir/bin"
	ln -sf "$ndk/clang" "$workdir/bin/cc"
	ln -sf "$ndk/clang++" "$workdir/bin/c++"
	export PATH="$workdir/bin:$ndk:$PATH"
	export CC=clang
	export CXX=clang++
	export AR=llvm-ar
	export RANLIB=llvm-ranlib
	export STRIP=llvm-strip
	export OBJDUMP=llvm-objdump
	export OBJCOPY=llvm-objcopy
	export LDFLAGS="-fuse-ld=lld"
	export CFLAGS="-D__ANDROID__ -Wno-error -Wno-error=gnu-empty-initializer -Wno-gnu-empty-initializer -Wno-deprecated-declarations -Wno-incompatible-pointer-types-discards-qualifiers -Wno-incompatible-pointer-types"
	export CXXFLAGS="-D__ANDROID__ -Wno-error -Wno-error=gnu-empty-initializer -Wno-gnu-empty-initializer -Wno-deprecated-declarations -Wno-incompatible-pointer-types-discards-qualifiers -Wno-incompatible-pointer-types"

	local pkg_libdir="$ndk/pkg-config"
	if [ "$ANDROID_ZSTD" = "1" ] && [ "$BUILD_TARGET" = "android" ]; then
		build_android_zstd
		pkg_libdir="$workdir/zstd-android/lib/pkgconfig:$pkg_libdir"
	fi

	local cc_prefix=""
	if command -v ccache >/dev/null 2>&1; then
		cc_prefix="'ccache', "
	fi

	cat <<EOF >"$workdir/android-aarch64.txt"
[binaries]
ar = '$ndk/llvm-ar'
c = [${cc_prefix}'$ndk/aarch64-linux-android${cver}-clang']
cpp = [${cc_prefix}'$ndk/aarch64-linux-android${cver}-clang++', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '$ndk/ld.lld'
cpp_ld = '$ndk/ld.lld'
strip = '$ndk/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$pkg_libdir', '/usr/bin/pkg-config']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

	local extra_cflags="" extra_lflags=""
	if [ "$BUILD_TARGET" = "android" ] && [ "$ANDROID_PGO" = "gen" ]; then
		extra_cflags="-fprofile-generate=$ANDROID_PGO_DIR/pgo_%p.profraw"
		extra_lflags="-fprofile-generate=$ANDROID_PGO_DIR/pgo_%p.profraw"
	elif [ "$BUILD_TARGET" = "android" ] && [ "$ANDROID_PGO" != "off" ] && [ -n "$ANDROID_PGO" ]; then
		[ -f "$ANDROID_PGO" ] || die "ANDROID_PGO profile not found: $ANDROID_PGO"
		extra_cflags="-fprofile-use=$ANDROID_PGO"
	fi

	if [ -n "$ANDROID_CPU_FLAGS" ] || [ -n "$ANDROID_LINK_FLAGS" ] || [ -n "$extra_cflags" ] || [ -n "$extra_lflags" ]; then
		local cflags="" lflags="" f
		for f in $ANDROID_CPU_FLAGS $extra_cflags; do cflags="$cflags'$f', "; done
		for f in $ANDROID_LINK_FLAGS $extra_lflags; do lflags="$lflags'$f', "; done
		cat <<EOF >>"$workdir/android-aarch64.txt"

[built-in options]
EOF
		if [ -n "$cflags" ]; then
			cat <<EOF >>"$workdir/android-aarch64.txt"
c_args = [${cflags%, }]
cpp_args = [${cflags%, }]
EOF
		fi
		if [ -n "$lflags" ]; then
			cat <<EOF >>"$workdir/android-aarch64.txt"
c_link_args = [${lflags%, }]
cpp_link_args = [${lflags%, }]
EOF
		fi
	fi

	lto_args=(-Db_lto=false)
	if [ "$ANDROID_LTO" = "thin" ] || [ "$ANDROID_LTO" = "full" ]; then
		lto_args=(-Db_lto=true -Db_lto_mode="$( [ "$ANDROID_LTO" = thin ] && echo thin || echo default )" -Dallow-broken-lto=true)
	fi
	echo "CPU flags: ${ANDROID_CPU_FLAGS:-none}, Link flags: ${ANDROID_LINK_FLAGS:-none}, LTO: $ANDROID_LTO, ZSTD: $ANDROID_ZSTD, PGO: $ANDROID_PGO"

	cat <<EOF >"$workdir/native.txt"
[build_machine]
c = [${cc_prefix}'clang']
cpp = [${cc_prefix}'clang++']
ar = 'llvm-ar'
strip = 'llvm-strip'
c_ld = 'ld.lld'
cpp_ld = 'ld.lld'
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF
}

compile_mesa(){
	local variant="$1"
	builddir="$workdir/build-$variant"
	installdir="$workdir/install-$variant"
	rm -rf "$builddir" "$installdir"

	setup_android_toolchain

	local zstd_arg="-Dzstd=auto"
	if [ "$ANDROID_ZSTD" = "1" ]; then
		zstd_arg="-Dzstd=enabled"
	fi

	echo "Configuring ..."
	(cd "$srcdir" && meson setup "$builddir" \
		--cross-file "$workdir/android-aarch64.txt" \
		--native-file "$workdir/native.txt" \
		--prefix "$installdir" \
		-Dbuildtype=release \
		"${lto_args[@]}" \
		-Dstrip=true \
		-Dplatforms=android \
		-Dvideo-codecs= \
		-Dplatform-sdk-version="$platform_sdkver" \
		-Dandroid-stub=true \
		-Dgallium-drivers= \
		-Dvulkan-drivers=freedreno \
		-Dvulkan-beta=true \
		-Dfreedreno-kmds=kgsl \
		-Degl=disabled \
		-Dshader-cache=enabled \
		-Dshader-cache-max-size=4G \
		"$zstd_arg" \
		-Dandroid-libbacktrace=disabled)

	echo "Compiling ..."
	ninja -C "$builddir" install

	[ -f "$installdir/lib/libvulkan_freedreno.so" ] || die "build failed, libvulkan_freedreno.so not found"
	local gen_hdr
	gen_hdr="$(find "$builddir" -name freedreno_devices.h 2>/dev/null | head -n 1 || true)"
	[ -n "$gen_hdr" ] && [ -f "$gen_hdr" ] || die "generated freedreno_devices.h not found in $builddir"
	cp -f "$gen_hdr" "$OUT_DIR/freedreno_devices.h"
}

compile_zink(){
	builddir="$workdir/build-zink"
	installdir="$workdir/install-zink"
	rm -rf "$builddir" "$installdir"

	setup_android_toolchain

	# Zink only: no Vulkan driver (the launcher supplies Turnip through
	# libvulkan.so) and no LLVM. libdrm comes from Mesa's wrap, because the
	# NDK has none and EGL needs it.
	echo "Configuring Zink ..."
	(cd "$srcdir" && meson setup "$builddir" \
		--cross-file "$workdir/android-aarch64.txt" \
		--native-file "$workdir/native.txt" \
		--prefix "$installdir" \
		-Dbuildtype=release \
		"${lto_args[@]}" \
		-Dstrip=true \
		-Dplatforms=android \
		-Dvideo-codecs= \
		-Dplatform-sdk-version="$platform_sdkver" \
		-Dandroid-stub=true \
		-Dandroid-libbacktrace=disabled \
		-Dgallium-drivers=zink \
		-Dvulkan-drivers= \
		-Dopengl=true \
		-Degl=enabled \
		-Degl-lib-suffix=_mesa \
		-Dgles-lib-suffix=_mesa \
		-Dgles1=disabled \
		-Dgles2=enabled \
		-Dglx=disabled \
		-Dgbm=disabled \
		-Dllvm=disabled \
		-Dxmlconfig=disabled \
		-Dzstd=disabled \
		-Dallow-fallback-for=libdrm)

	echo "Compiling Zink ..."
	ninja -C "$builddir" install
}

# Packs libEGL_mesa.so + libgallium_dri.so (+ libdrm.so) the way
# MojoLauncher loads them: unversioned file names that match their SONAMEs,
# and no dependency outside the zip except ZINK_SYSTEM_LIBS.
package_zink(){
	command -v patchelf >/dev/null 2>&1 || die "patchelf is required for the zink package"
	local pkg="$workdir/pkg-zink" zipname="Zink-$BUILD_VERSION.zip"
	rm -rf "$pkg"
	mkdir -p "$pkg"

	local f
	find_lib(){
		find "$installdir" -name "$1" \( -type f -o -type l \) | sort | head -n 1
	}

	# Which files go in, and the name each gets inside the zip.
	local -a libs=(libEGL_mesa.so libgallium_dri.so)
	local name src
	for name in "${libs[@]}"; do
		src="$(find_lib "$name*")"
		[ -n "$src" ] || die "$name not found in $installdir"
		cp -L "$src" "$pkg/$name"
	done

	# Pull in anything they need that we built ourselves (libdrm, libglapi, ...).
	local changed=1 dep base
	while [ "$changed" = 1 ]; do
		changed=0
		for f in "$pkg"/*.so; do
			for dep in $(readelf -d "$f" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
				base="${dep%%.so*}.so"
				[ -f "$pkg/$base" ] && continue
				case " $ZINK_SYSTEM_LIBS " in *" $base "*) continue ;; esac
				src="$(find_lib "$base*")"
				[ -n "$src" ] || continue
				cp -L "$src" "$pkg/$base"
				changed=1
			done
		done
	done

	# Unversion SONAMEs and NEEDED entries (libdrm.so.2 -> libdrm.so).
	for f in "$pkg"/*.so; do
		patchelf --set-soname "$(basename "$f")" "$f"
		for dep in $(readelf -d "$f" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
			base="${dep%%.so*}.so"
			if [ "$dep" != "$base" ] && [ -f "$pkg/$base" ]; then
				patchelf --replace-needed "$dep" "$base" "$f"
			fi
		done
	done

	# Every remaining dependency must be in the zip or on every phone.
	local bad=""
	for f in "$pkg"/*.so; do
		for dep in $(readelf -d "$f" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
			[ -f "$pkg/$dep" ] && continue
			case " $ZINK_SYSTEM_LIBS " in *" $dep "*) continue ;; esac
			bad="$bad $(basename "$f")->$dep"
		done
	done
	[ -z "$bad" ] || warn "Zink needs libraries outside ZINK_SYSTEM_LIBS (check they load on the phone):$bad"

	local mesa_short="${MESA_VERSION%%-*}"
	cat <<EOF >"$pkg/meta.json"
{
  "schemaVersion": 1,
  "name": "Zink $mesa_short ($BUILD_VERSION)",
  "description": "Mesa Zink (OpenGL on Vulkan), Mesa ${MESA_COMMIT:0:10}",
  "author": "$DRIVER_AUTHOR",
  "driverVersion": "Mesa $MESA_VERSION",
  "minApi": $sdkver,
  "libraryName": "libEGL_mesa.so"
}
EOF

	{
		echo "Files:"
		for f in "$pkg"/*.so; do
			echo "  $(basename "$f")  SONAME=$(readelf -d "$f" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')"
			echo "    NEEDED: $(readelf -d "$f" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | tr '\n' ' ')"
		done
	} | tee "$OUT_DIR/zink-libs.txt"

	(cd "$pkg" && zip -q -j "$OUT_DIR/$zipname" ./*.so meta.json)
	[ -f "$OUT_DIR/$zipname" ] || die "failed to pack $zipname"
	info "Created $OUT_DIR/$zipname"
}

package_zip(){
	local variant="$1" suffix="$2" label="$3"
	local libdir="$installdir/lib"
	local zipname="$ZIP_PREFIX-v$BUILD_VERSION$suffix.zip"

	# meta.json shows "Mesa 26.3.0", not "26.3.0-devel".
	local mesa_short="${MESA_VERSION%%-*}"

	# Verify required minimum API from actual libc symbol versions in the .so.
	local req_min_api="$ANDROID_MIN_API"
	if [ -x "$ndk/llvm-readelf" ]; then
		local sym_api
		sym_api="$("$ndk/llvm-readelf" --version-info "$libdir/libvulkan_freedreno.so" 2>/dev/null | awk '
			/Name: LIBC_V/ { if (35 > m) m = 35 }
			/Name: LIBC_U/ { if (34 > m) m = 34 }
			/Name: LIBC_T/ { if (33 > m) m = 33 }
			/Name: LIBC_S/ { if (31 > m) m = 31 }
			/Name: LIBC_R/ { if (30 > m) m = 30 }
			/Name: LIBC_Q/ { if (29 > m) m = 29 }
			/Name: LIBC_P/ { if (28 > m) m = 28 }
			/Name: LIBC_O/ { if (26 > m) m = 26 }
			/Name: LIBC_N/ { if (24 > m) m = 24 }
			END { print (m > 0 ? m : 21) }
		')"
		if [ "$sym_api" -gt "$req_min_api" ]; then
			warn "Binary requires API $sym_api from libc symbol versions (higher than ANDROID_MIN_API=$req_min_api); raising minApi to $sym_api"
			req_min_api="$sym_api"
		fi
	fi

	cat <<EOF >"$libdir/meta.json"
{
  "schemaVersion": 1,
  "name": "$DRIVER_NAME v$BUILD_VERSION$suffix",
  "description": "$DRIVER_DESCRIPTION$label",
  "author": "$DRIVER_AUTHOR",
  "packageVersion": "1",
  "vendor": "Mesa",
  "driverVersion": "Mesa $mesa_short Vulkan $VULKAN_VERSION",
  "minApi": $req_min_api,
  "libraryName": "libvulkan_freedreno.so"
}
EOF

	echo "Packing $zipname ..."
	rm -f "$OUT_DIR/$zipname"
	chmod 0755 "$libdir/libvulkan_freedreno.so"
	chmod 0644 "$libdir/meta.json"
	TZ=UTC touch -d "@${ZIP_MTIME:-1765670400}" "$libdir/libvulkan_freedreno.so" "$libdir/meta.json"
	(cd "$libdir" && TZ=UTC zip -q -j -X "$OUT_DIR/$zipname" libvulkan_freedreno.so meta.json)
	[ -f "$OUT_DIR/$zipname" ] || die "failed to pack $zipname"
	local so_sha256 zip_sha256
	so_sha256="$(sha256sum "$libdir/libvulkan_freedreno.so" | awk '{print $1}')"
	zip_sha256="$(sha256sum "$OUT_DIR/$zipname" | awk '{print $1}')"
	echo "SO_SHA256=$so_sha256  libvulkan_freedreno.so"
	echo "ZIP_SHA256=$zip_sha256  $zipname"
	if [ "$variant" = "base" ] && [ -f "$OUT_DIR/android-info.env" ]; then
		cat <<EOF >>"$OUT_DIR/android-info.env"
ANDROID_SO_SHA256=${so_sha256}
ANDROID_ZIP_SHA256=${zip_sha256}
EOF
	fi
	cat "$libdir/meta.json"
	info "Created $OUT_DIR/$zipname"
}

apt_download_debs(){
	# apt_download_debs <apt_root> <arch> <mirror_base> <suite> <packages...>
	# Download <packages> with their full dependency closure for <arch> as .debs
	# into <apt_root>/var/cache/apt/archives. Runs the host apt against a scratch
	# root (fake APT Dir + APT::Architecture), so it needs no root and changes no
	# installed dpkg architecture. Same approach as DroidDeck's scripts/linux_sysroot.sh.
	local aptroot="$1" arch="$2" base="$3" suite="$4"; shift 4
	local keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg
	[ -f "$keyring" ] || die "need $keyring (Ubuntu host) to download Ubuntu debs; on other distros, pre-build $suite/$arch packages and set GLIBC_SYSROOT"
	local dlist
	dlist="$(mktemp)"
	if ! apt-get -o "Dir=$aptroot" -o "APT::Architecture=$arch" -o "APT::Architectures=$arch" -o "Debug::NoLocking=1" -qq update >>"$dlist" 2>&1; then
		tail -n 5 "$dlist"; rm -f "$dlist"; die "apt update failed for $suite/$arch from $base"
	fi
	rm -f "$dlist"
	apt-get -o "Dir=$aptroot" -o "APT::Architecture=$arch" -o "APT::Architectures=$arch" -o "Debug::NoLocking=1" -qq --download-only -y --no-install-recommends install "$@" >/dev/null 2>&1 \
		|| die "apt-get download failed for: $*"
	local n
	n="$(ls "$aptroot"/var/cache/apt/archives/*.deb 2>/dev/null | wc -l)"
	[ "$n" -gt 0 ] || die "no debs downloaded for $suite/$arch"
	echo "  downloaded $n debs"
}

build_glibc_sysroot(){
	# build_glibc_sysroot <sysroot_dir>
	# Unpack an Ubuntu arm64 dev set (glibc + X11/xcb + drm, the closure the
	# X11 WSI needs) into <sysroot_dir> as a compiler sysroot, with usr-merge
	# symlinks and relative symlinks (absolute ones would dangle when the
	# sysroot moves or is passed via --sysroot).
	local sysroot="$1"
	local aptroot="${sysroot}.apt"
	local suite="$GLIBC_SYSROOT_SUITE"
	local mirror="http://ports.ubuntu.com/ubuntu-ports"
	echo "Building $suite/arm64 sysroot in $sysroot (apt download-only) ..."
	rm -rf "$sysroot" "$aptroot"
	mkdir -p "$aptroot"/etc/apt/{apt.conf.d,preferences.d,sources.list.d,trusted.gpg.d} \
		         "$aptroot"/var/lib/apt/lists/partial "$aptroot"/var/cache/apt/archives/partial "$aptroot"/var/lib/dpkg
	touch "$aptroot"/var/lib/dpkg/status
	for p in "$suite" "$suite-updates" "$suite-security"; do
		echo "deb [arch=arm64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] $mirror $p main universe" \
			>>"$aptroot"/etc/apt/sources.list
	done
	apt_download_debs "$aptroot" arm64 "$mirror" "$suite" \
		libc6-dev linux-libc-dev libdrm-dev \
		libx11-dev libx11-xcb-dev \
		libxcb-dri3-dev libxcb-present-dev libxcb-randr0-dev libxcb-sync-dev \
		libxcb-xfixes0-dev libxcb-shm0-dev libxshmfence-dev libxrandr-dev \
		libxkbcommon-dev zlib1g-dev libexpat1-dev libatomic1
	mkdir -p "$sysroot"
	local deb
	for deb in "$aptroot"/var/cache/apt/archives/*.deb; do
		dpkg-deb -x "$deb" "$sysroot"
	done
	# meson probes cc.has_library('atomic'): give the runtime lib a linkable .so
	ln -sf libatomic.so.1 "$sysroot/usr/lib/aarch64-linux-gnu/libatomic.so"
	# Record what went in (glibc version etc.) for the release notes.
	ls "$aptroot"/var/cache/apt/archives/*.deb | xargs -n1 basename >"$OUT_DIR/glibc-sysroot-debs.txt"
	rm -rf "$aptroot"
	# usr-merge: top-level dirs the toolchain may look in.
	local dir
	for dir in bin sbin lib; do
		[ -e "$sysroot/$dir" ] || ln -s "usr/$dir" "$sysroot/$dir"
	done
	# aarch64 binutils (and -maarch64linux in general) also search
	# usr/<triplet>/lib, which the usr-merge layout never creates on its own.
	mkdir -p "$sysroot/usr/aarch64-linux-gnu"
	[ -e "$sysroot/usr/aarch64-linux-gnu/lib" ] \
		|| ln -s "../lib/aarch64-linux-gnu" "$sysroot/usr/aarch64-linux-gnu/lib"
	# Make absolute symlinks relative so the sysroot stays self-contained.
	find "$sysroot" -type l -lname '/*' | while read -r link; do
		ln -sfn "$(realpath -m --relative-to="$(dirname "$link")" "$sysroot$(readlink "$link")")" "$link"
	done
	[ -f "$sysroot/usr/lib/aarch64-linux-gnu/libc.so.6" ] || die "sysroot is missing libc.so.6, got a broken $suite/arm64 download"
	echo "  sysroot glibc: $(objdump -f "$sysroot/usr/lib/aarch64-linux-gnu/libc.so.6" 2>/dev/null | head -n1 | grep -oE 'version [0-9.]+.*' || echo unknown)"
}

# Run a tiny grammar through a bison binary to prove it can actually run
# (the Debian package hard-codes /usr/bin/m4 and dies in a prefix).
bison_smoke() {
	local t g
	t="$(mktemp -d)" || return 1
	g="$t/g.y"
	{
		printf '%%start a\n'
		printf '%%%%\n'
		printf 'a : "x"\n'
		printf '%%%%\n'
		printf 'void yyerror(const char*m){}\n'
	} >"$g"
	"$1" "$g" -o "$t/g.c" >/dev/null 2>&1
	local rc=$?
	rm -rf "$t"
	return $rc
}

prepare_glibc(){
	# Resolve the glibc build mode (native vs cross) and, for cross builds,
	# provide the aarch64-linux-gnu toolchain and the target sysroot, then
	# write the meson cross file.
	if [ "$GLIBC_CROSS" = "auto" ]; then
		if [ "$(uname -m)" = "aarch64" ]; then GLIBC_CROSS=0; else GLIBC_CROSS=1; fi
	fi
	case "$GLIBC_CROSS" in
	0|1) ;; *) die "GLIBC_CROSS must be auto, 0 or 1, not '$GLIBC_CROSS'" ;;
	esac
	if [ "$GLIBC_CROSS" = "0" ]; then
		echo "glibc target: native build on aarch64 host"
		return 0
	fi

	# --- cross toolchain: system install first, else self-unpacked copy ---
	GLIBC_TC=""
	if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
		GLIBC_TC_BIN="$(dirname "$(command -v aarch64-linux-gnu-gcc)")"
		echo "glibc target: cross build with the system aarch64-linux-gnu toolchain"
	else
		GLIBC_TC="$workdir/toolchain-glibc"
		if [ ! -x "$GLIBC_TC/usr/bin/aarch64-linux-gnu-gcc" ]; then
			echo "No system aarch64-linux-gnu toolchain found; unpacking one into $GLIBC_TC (no root needed) ..."
			local aptroot="$workdir/toolchain-glibc.apt"
			rm -rf "$GLIBC_TC" "$aptroot"
			mkdir -p "$aptroot"/etc/apt/{apt.conf.d,preferences.d,sources.list.d,trusted.gpg.d} \
			         "$aptroot"/var/lib/apt/lists/partial "$aptroot"/var/cache/apt/archives/partial "$aptroot"/var/lib/dpkg
			touch "$aptroot"/var/lib/dpkg/status
			local suite
			suite="$(. /etc/os-release && echo "$VERSION_CODENAME")"
			[ -n "$suite" ] || die "cannot detect the host Ubuntu release from /etc/os-release"
			echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://us.archive.ubuntu.com/ubuntu $suite main universe" \
				>>"$aptroot"/etc/apt/sources.list
			apt_download_debs "$aptroot" "$(dpkg --print-architecture)" "http://us.archive.ubuntu.com/ubuntu" "$suite" \
				gcc-aarch64-linux-gnu g++-aarch64-linux-gnu
			mkdir -p "$GLIBC_TC"
			local deb
			for deb in "$aptroot"/var/cache/apt/archives/*.deb; do
				dpkg-deb -x "$deb" "$GLIBC_TC"
			done
			rm -rf "$aptroot"
			[ -x "$GLIBC_TC/usr/bin/aarch64-linux-gnu-gcc" ] || die "toolchain unpack failed: aarch64-linux-gnu-gcc not found in $GLIBC_TC"
		fi
		# The binutils/gcc-cross debs also carry a copy of the target glibc under
		# usr/aarch64-linux-gnu/lib (libc.so, ld-linux, ...). That libc.so linker
		# script hard-codes /usr/aarch64-linux-gnu/lib/... paths, and ld does NOT
		# apply --sysroot to members of a script it found via an absolute -L path
		# (gcc's LIBRARY_PATH), so the link picks the toolchain libc.so and fails
		# with "cannot find /usr/aarch64-linux-gnu/lib/libc.so.6". Glibc must come
		# from the target sysroot only. Delete exactly the glibc files; the compiler
		# runtimes (crt*.o, libgcc_s.so.1, libatomic.so.1, libstdc++.so.6, ...)
		# stay where the gcc-cross libdir symlinks expect them.
		if [ -d "$GLIBC_TC/usr/aarch64-linux-gnu/lib" ]; then
			( cd "$GLIBC_TC/usr/aarch64-linux-gnu/lib" && rm -rf \
				libc.so libc.so.6 libc.a libc_nonshared.a 'libc_malloc_debug.so'* \
				'libBrokenLocale.so'* libBrokenLocale.a 'libanl.so'* libanl.a \
				libdl.a libdl.so.2 libg.a 'libm.so'* libm.a libm-*.a \
				libmcheck.a libmemusage.so libmvec.a libnsl.so.1 \
				'libnss_compat.so'* 'libnss_dns.so'* 'libnss_files.so'* 'libnss_hesiod.so'* \
				libpcprofile.so 'libpthread.so'* libpthread.a libpthread_nonshared.a \
				libresolv.a libresolv.so libresolv.so.2 librt.a librt.so.1 \
				'libthread_db.so'* libutil.a libutil.so.1 ld-linux-aarch64.so.1 )
			fi
		# The unpacked compiler's sibling binutils (as/ld) load host .so's from the
		# unpacked multiarch lib dir, which is not on the default loader path.
		local tctripet
		case "$(dpkg --print-architecture)" in
		amd64) tctripet="x86_64-linux-gnu" ;;
		i386)  tctripet="i386-linux-gnu" ;;
		*)     tctripet="$(dpkg --print-architecture)-linux-gnu" ;;
		esac
		export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$GLIBC_TC/usr/lib/$tctripet"
		GLIBC_TC_BIN="$GLIBC_TC/usr/bin"
		echo "glibc target: cross build with unpacked toolchain in $GLIBC_TC"
	fi

	# --- target sysroot ---
	if [ -z "$GLIBC_SYSROOT" ]; then
		GLIBC_SYSROOT="$workdir/sysroot-glibc"
		[ -f "$GLIBC_SYSROOT/usr/lib/aarch64-linux-gnu/libc.so.6" ] || build_glibc_sysroot "$GLIBC_SYSROOT"
	else
		GLIBC_SYSROOT="$(cd "$GLIBC_SYSROOT" && pwd)"
		[ -f "$GLIBC_SYSROOT/usr/lib/aarch64-linux-gnu/libc.so.6" ] \
			|| die "GLIBC_SYSROOT=$GLIBC_SYSROOT is not a usable arm64 sysroot (no usr/lib/aarch64-linux-gnu/libc.so.6)"
	fi

	# meson runs glslangValidator on the build machine to compile the shader
	# preamble of any freedreno-vulkan build. If the host has no system copy
	# and there is no root for apt, build glslang from source into the
	# workdir; upstream renamed the binary to 'glslang', so alias it to the
	# name mesa looks for.
	if ! command -v glslangValidator >/dev/null 2>&1; then
		local gl="$workdir/glslang-host"
		if [ ! -x "$gl/bin/glslangValidator" ]; then
			echo "glslangValidator not found on the host; building glslang from source into $gl ..."
			rm -rf "$gl"
			git clone --quiet --depth 1 https://github.com/KhronosGroup/glslang.git "$gl/src"
			(cd "$gl/src" && cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
				-DBUILD_SHARED_LIBS=OFF -DENABLE_GLSLANG_TESTS=OFF -DGLSLANG_TESTS=OFF -DENABLE_OPT=0 >/dev/null \
				&& ninja -C build glslang-standalone) || die "host glslang build failed"
			mkdir -p "$gl/bin"
			cp "$gl/src/build/StandAlone/glslang" "$gl/bin/glslang"
			ln -s glslang "$gl/bin/glslangValidator"
		fi
		export PATH="$gl/bin:$PATH"
	fi

	# Mesa's freedreno parser needs bison and flex. The host has neither and no
	# root for apt, so unpack the host-arch debs the same rootless way as the
	# sysroot (download-only apt against a scratch root).
	local hosttools="$workdir/host-tools"
	# A usable bison: a system copy that passes the smoke test, or a prefix
	# copy (usr/bin from the deb, bin from a tarball build). flex is
	# self-contained, so an existing copy is enough.
	usable_bison() {
		local c
		if c="$(command -v bison 2>/dev/null)" && bison_smoke "$c"; then return 0; fi
		[ -x "$hosttools/bin/bison" ] && bison_smoke "$hosttools/bin/bison" && return 0
		[ -x "$hosttools/usr/bin/bison" ] && bison_smoke "$hosttools/usr/bin/bison" && return 0
		return 1
	}
	usable_flex() {
		command -v flex >/dev/null 2>&1 && return 0
		[ -x "$hosttools/usr/bin/flex" ] && return 0
		return 1
	}
	if ! usable_flex || ! usable_bison; then
		echo "bison/flex not usable; unpacking their debs into $hosttools (no root needed) ..."
		local hroot="$workdir/host-tools.apt"
		rm -rf "$hosttools" "$hroot"
		mkdir -p "$hroot"/etc/apt/{apt.conf.d,preferences.d,sources.list.d,trusted.gpg.d} \
			         "$hroot"/var/lib/apt/lists/partial "$hroot"/var/cache/apt/archives/partial "$hroot"/var/lib/dpkg
		touch "$hroot"/var/lib/dpkg/status
		local hsuite
		hsuite="$(. /etc/os-release && echo "$VERSION_CODENAME")"
		[ -n "$hsuite" ] || die "cannot detect the host Ubuntu release from /etc/os-release"
		echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://us.archive.ubuntu.com/ubuntu $hsuite main universe" \
			>>"$hroot"/etc/apt/sources.list
		apt_download_debs "$hroot" "$(dpkg --print-architecture)" "http://us.archive.ubuntu.com/ubuntu" "$hsuite" bison flex
		mkdir -p "$hosttools"
		local deb
		for deb in "$hroot"/var/cache/apt/archives/*.deb; do
			dpkg-deb -x "$deb" "$hosttools"
		done
		rm -rf "$hroot"
		usable_flex || die "bison/flex unpack failed in $hosttools"
		# The Debian bison package hard-codes /usr/bin/m4 (a Debian patch),
		# so a prefix-unpacked copy only works when the host has m4.
		usable_bison || echo "packaged bison cannot run here; will build bison from the GNU tarball"
	fi
	if ! usable_bison; then
			echo "building bison 3.8.2 from the GNU tarball into $hosttools ..."
			(
				cd "$workdir"
				curl -fsSL -o bison-3.8.2.tar.xz https://ftp.gnu.org/gnu/bison/bison-3.8.2.tar.xz
				rm -rf bison-src bison-3.8.2
				tar xf bison-3.8.2.tar.xz
				cd bison-3.8.2
				M4="$(command -v m4 || echo "$hosttools/usr/bin/m4")" \
					./configure --prefix="$hosttools" --quiet >/dev/null
				make -j"$(nproc)" >/dev/null
				make install >/dev/null
			) || die "host bison source build failed"
			bison_smoke "$hosttools/bin/bison" || die "built bison fails its smoke test"
	fi
	export PATH="$hosttools/bin:$hosttools/usr/bin:$PATH"

	# --- meson cross file ---
	local ccflags="" f
	for f in "--sysroot=$GLIBC_SYSROOT" "-L$GLIBC_SYSROOT/usr/lib/aarch64-linux-gnu"; do
		ccflags="${ccflags}'$f', "
	done
	for f in $GLIBC_CPU_FLAGS; do ccflags="${ccflags}'$f', "; done
	# Meson passes each link-args element as one argv item; a string with an
	# embedded space reaches the driver unsplit, so -L is silently lost.
	local linkargs="'--sysroot=$GLIBC_SYSROOT', '-L$GLIBC_SYSROOT/usr/lib/aarch64-linux-gnu'"
	cat <<EOF >"$workdir/glibc-aarch64.txt"
[binaries]
c = '$GLIBC_TC_BIN/aarch64-linux-gnu-gcc'
cpp = '$GLIBC_TC_BIN/aarch64-linux-gnu-g++'
ar = '$GLIBC_TC_BIN/aarch64-linux-gnu-ar'
strip = '$GLIBC_TC_BIN/aarch64-linux-gnu-strip'
objcopy = '$GLIBC_TC_BIN/aarch64-linux-gnu-objcopy'
pkg-config = 'pkg-config'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'

[properties]
sys_root = '$GLIBC_SYSROOT'
pkg_config_libdir = '$GLIBC_SYSROOT/usr/lib/aarch64-linux-gnu/pkgconfig:$GLIBC_SYSROOT/usr/share/pkgconfig'

[built-in options]
c_args = [${ccflags%, }]
cpp_args = [${ccflags%, }]
c_link_args = [$linkargs]
cpp_link_args = [$linkargs, '-static-libstdc++']
EOF
	echo "  cross file: $workdir/glibc-aarch64.txt (sysroot $GLIBC_SYSROOT, cpu: $GLIBC_CPU_FLAGS)"
}

compile_glibc(){
	local variant="$1"
	builddir="$workdir/build-glibc-$variant"
	installdir="$workdir/install-glibc-$variant"
	rm -rf "$builddir" "$installdir"

	# Keep runtime dependencies to what a Winlator rootfs is likely to have:
	# zstd off (the shader cache falls back to zlib), and no xcb-keysyms,
	# which the X11 WSI only uses for a trace hotkey (the workflow does not
	# install its headers). msm is built along with kgsl, as in BrunoSX's
	# Winlator builds: it pulls in libdrm, without which the WSI's DRM image
	# path (wsi_common_drm.c) is not compiled. libstdc++ is linked statically, so the driver
	# does not depend on the rootfs having a libstdc++ as new as the build
	# host's.
	local cross_arg=""
	if [ "$GLIBC_CROSS" = "1" ]; then
		# Cross file carries the compilers, sysroot, pkg-config search dirs and
		# -static-libstdc++ (cpp_link_args); do not pass those via -D as well.
		cross_arg="--cross-file $workdir/glibc-aarch64.txt"
	fi
	local static_libstdcxx=""
	if [ "$GLIBC_CROSS" != "1" ]; then
		static_libstdcxx="-Dcpp_link_args=-static-libstdc++"
	fi
	echo "Configuring (glibc, X11) ..."
	(cd "$srcdir" && meson setup "$builddir" \
		--prefix "$installdir" \
		--libdir lib \
		$cross_arg \
		-Dbuildtype=release \
		-Db_lto=false \
		-Dstrip=true \
		-Dplatforms=x11 \
		-Dgallium-drivers= \
		-Dvulkan-drivers=freedreno \
		-Dfreedreno-kmds=kgsl,msm \
		-Dvulkan-beta=true \
		-Dshader-cache=enabled \
		-Dxmlconfig=disabled \
		-Dopengl=false \
		-Degl=disabled \
		-Dgbm=disabled \
		-Dglx=disabled \
		-Dllvm=disabled \
		-Dzstd=disabled \
		$static_libstdcxx \
		-Dvideo-codecs=)

	echo "Compiling ..."
	ninja -C "$builddir" install

	[ -f "$installdir/lib/libvulkan_freedreno.so" ] || die "build failed, libvulkan_freedreno.so not found"
	local gen_hdr
	gen_hdr="$(find "$builddir" -name freedreno_devices.h 2>/dev/null | head -n 1 || true)"
	[ -n "$gen_hdr" ] && [ -f "$gen_hdr" ] || die "generated freedreno_devices.h not found in $builddir"
	cp -f "$gen_hdr" "$OUT_DIR/freedreno_devices.h"
}

package_tzst(){
	local variant="$1" suffix="$2"
	local lib="$installdir/lib/libvulkan_freedreno.so"
	local pkg="$workdir/pkg-glibc-$variant"
	local name="$ZIP_PREFIX-v$BUILD_VERSION$suffix-glibc.tzst"

	rm -rf "$pkg"
	mkdir -p "$pkg/usr/lib" "$pkg/usr/share/vulkan/icd.d"
	cp "$lib" "$pkg/usr/lib/"

	cat <<EOF >"$pkg/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"
{
    "ICD": {
        "api_version": "$VULKAN_VERSION",
        "library_arch": "64",
        "library_path": "$GLIBC_ICD_LIBRARY_PATH"
    },
    "file_format_version": "1.0.1"
}
EOF

	local needed
	needed="$(readelf -d "$lib" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | tr '\n' ' ')"

	# Bundle a GLIBC_EXTRA_LIBS entry only when the driver links it. Native
	# builds pull it from the (aarch64) host; cross builds from the sysroot.
	local extra path bundled=""
	for extra in $GLIBC_EXTRA_LIBS; do
		case " $needed " in
		*" $extra "*) ;;
		*) continue ;;
		esac
		if [ "$GLIBC_CROSS" = "1" ]; then
			path="$GLIBC_SYSROOT/usr/lib/aarch64-linux-gnu/$extra"
			[ -e "$path" ] || die "extra library $extra not found in the sysroot"
		else
			local ldcache
			ldcache="$(ldconfig -p)"
			path="$(awk -v n="$extra" '$1 == n && /AArch64|aarch64/ && !found {print $NF; found=1}' <<< "$ldcache")"
			[ -n "$path" ] || die "extra library $extra not found on the build host"
		fi
		cp -L "$path" "$pkg/usr/lib/$extra"
		bundled="$bundled $extra"
	done

	# What the rootfs has to provide, for the release notes.
	local glibc_req glibcxx_req
	glibc_req="$(objdump -T "$pkg"/usr/lib/*.so* | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/GLIBC_//' | sort -Vu | tail -n1)"
	glibcxx_req="$(objdump -T "$lib" | grep -oE 'GLIBCXX_[0-9]+(\.[0-9]+)+' | sed 's/GLIBCXX_//' | sort -Vu | tail -n1 || true)"
	local dep missing=""
	for dep in $needed; do
		case " $GLIBC_ROOTFS_LIBS $bundled " in
		*" $dep "*) ;;
		*) missing="$missing $dep" ;;
		esac
	done
	[ -z "$missing" ] || die "the glibc driver needs$missing, which the Winlator rootfs does not provide and the .tzst does not include. Remove the dependency or add it to GLIBC_EXTRA_LIBS."

	cat <<EOF >"$OUT_DIR/glibc-info.env"
GLIBC_REQUIRED=$glibc_req
GLIBCXX_REQUIRED=$glibcxx_req
GLIBC_NEEDED=${needed% }
GLIBC_EXTRA_LIBS=${bundled# }
GLIBC_BUILD_HOST=$(. /etc/os-release && echo "$PRETTY_NAME")
GLIBC_BUILD_MODE=$([ "$GLIBC_CROSS" = "1" ] && echo cross || echo native)
GLIBC_SYSROOT_SUITE=$GLIBC_SYSROOT_SUITE
GLIBC_ICD_LIBRARY_PATH=$GLIBC_ICD_LIBRARY_PATH
EOF

	echo "Packing $name ..."
	tar -C "$pkg" --zstd -cf "$OUT_DIR/$name" ./usr
	tar --zstd -tvf "$OUT_DIR/$name"
	cat "$pkg/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json"
	echo "Needs: $needed"
	echo "Needs glibc >= $glibc_req"
	echo "Needs libstdc++ GLIBCXX >= ${glibcxx_req:-none (not linked dynamically)}"
	info "Created $OUT_DIR/$name"

	if [ "$GLIBC_TARGET_ZIP" = "1" ]; then
		package_glibc_zip "$variant" "$suffix"
	fi
}

package_glibc_zip(){
	# Also emit the guest-runtime .zip format that DroidDeck/Adrenotools
	# "Add driver" accepts (their scripts/package_bundle.py): meta.json and the
	# ICD library at the archive root. GLIBC_ZIP_NAME must stay distinct from
	# "freedreno", the preinstalled driver's name.
	local variant="$1" suffix="$2"
	local lib="$installdir/lib/libvulkan_freedreno.so"
	local zipname="$ZIP_PREFIX-v$BUILD_VERSION$suffix-glibc-guest.zip"
	local pkg="$workdir/pkg-guestzip-$variant"
	rm -rf "$pkg"
	mkdir -p "$pkg"
	cat <<EOF >"$pkg/meta.json"
{
  "name": "$GLIBC_ZIP_NAME",
  "version": "$BUILD_VERSION$suffix-glibc",
  "arch": "arm64",
  "abi": "glibc",
  "libs": {
    "vulkan_icd": "libvulkan_freedreno.so"
  }
}
EOF
	cp -f "$lib" "$pkg/libvulkan_freedreno.so"
	(cd "$pkg" && zip -q -9 -X "$OUT_DIR/$zipname" meta.json libvulkan_freedreno.so)
	python3 -m zipfile -l "$OUT_DIR/$zipname"
	echo "guest-runtime driver name: $GLIBC_ZIP_NAME"
	info "Created $OUT_DIR/$zipname"
}

run_all
