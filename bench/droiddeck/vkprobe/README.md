# vkprobe — minimal Vulkan init probe for the DroidDeck guest

Bisects where a Turnip guest ICD fails at session start. The probe walks the
same Vulkan init path gamescope takes, printing a step marker (S0…S14) before
each call, so the last printed step == the failing call. A SIGSEGV/SIGBUS/
SIGABRT handler prints a native backtrace before dying — one run gives the
crash location without gdb.

- Exit 0 = full pass; 139 = SIGSEGV (backtrace printed first).
- Optional arg `argv[1]`: `minimal` (default) or `xlib` (walks to
  vkCreateXlibSurfaceKHR against the session's X server).

## Build (cross aarch64, same toolchain/sysroot as the driver)

    W=turnip_workdir                       # glibc toolchain + sysroot
    TC=$W/toolchain-glibc
    export LD_LIBRARY_PATH=$TC/usr/lib/x86_64-linux-gnu:$TC/lib
    $TC/usr/bin/aarch64-linux-gnu-gcc --sysroot=$W/sysroot-glibc \
      -O0 -g -o vkprobe vkprobe.c -ldl

No mesa headers needed — the probe defines the guest ABI structs itself.

The build must match the *guest* Vulkan ABI, not stock 1.4 headers (below).

## Run (inside a DroidDeck session)

    adb push vkprobe /data/local/tmp/
    droiddeckctl guest -- sh -c 'cp /data/local/tmp/vkprobe /tmp/vkprobe \
      && chmod +x /tmp/vkprobe && /tmp/vkprobe'

## Guest ABI gotchas (why this probe defines its own structs)

The guest's Vulkan loader is a **custom runtime** (built in-tree with the
driver, `vk_physical_device_properties.c`-style field copies over a
pre-1.1 header). Its `VkPhysicalDeviceProperties` is 1.0-style — **no
sType/pNext**, `deviceName` at offset **0x14** (stock 1.1+ layout is 0x38).
Using stock headers shifts every read onto the name string. This probe
defines the guest layout and pins it with `_Static_assert`:

    VkPhysicalDeviceProperties: apiVersion 0x00, vendorID 0x08, deviceName 0x14
    VkDeviceCreateInfo:          pQueueCreateInfos 0x18   (no phantom padding)
    VkDeviceQueueCreateInfo:     queuePriorityCount 0x18

Earlier probe crashes (A5–A8 runs) were all this probe's own ABI bugs
(misaligned properties struct; phantom padding in VkDeviceCreateInfo pushing
pQueueCreateInfos past where the ICD reads it) — not driver faults.

## Findings (2026-12-24, item 100 follow-up)

- **Stock DD-Turnip_v1.9.0 passes the full init path to device creation (S9)**:
  instance, extension enumerate, physical-device, properties
  (`Turnip Adreno (TM) 722`, vendor 0x5143, device 0x43020100, driver
  0x6863063), queue families, device create. Device + stock driver healthy.
- **S12 (xlib surface) segfaults in the WSI layer, not the ICD**:
  `libVkLayer_FROG_gamescope_wsi` → `XGetXCBConnection` (+0xc) → NULL deref.
  The guest rootfs `libX11.so.6` (6.4.0) is **not XCB-backed** (no
  `XGetXCBConnection` symbol; `libX11-xcb.so.1` is a separate lib), so a
  probe display from plain `XOpenDisplay` has no XCB private data. This is a
  probe-side artifact: real games run under **DroidDeck-Proton 11-19.1 x86_64
  on FEX** (session log: "adopted DroidDeck-Proton … x86-64", "FEX preset
  PERFORMANCE_TSO"), whose XCB-capable X11 stack lives in the Proton distro —
  Sifu creates its X surface through that path and works (Arm A: scene live,
  400 frames in ≤60 s on stock).
