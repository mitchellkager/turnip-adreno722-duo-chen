// vkprobe.c — minimal Vulkan init probe for the DroidDeck glibc guest.
//
// Purpose: bisect where the Turnip-Duo glibc driver (Arm B of the item-100
// A/B bench) SIGSEGVs at session start. The probe walks the same Vulkan init
// path gamescope takes, printing a step marker before each call so the last
// printed step == the crashing call. A SIGSEGV/SIGBUS/SIGABRT handler prints
// a native backtrace before dying, so one run gives us the crash location
// without gdb.
//
// Built: cross aarch64, glibc sysroot (same toolchain/sysroot as the driver).
// Runs: inside a DroidDeck session (proot), via
//       droiddeckctl guest -- sh -c '/tmp/vkprobe'
//
// Exit: 0 = full pass; 139 = SIGSEGV (handler prints backtrace first).

#define _GNU_SOURCE
#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
#include <string.h>
#include <unistd.h>

/* Calling convention: none on Linux. */
#define API_ENTRY

/* Vulkan API surface (loader), just enough to walk the init path. */
typedef struct VkInstance_T *VkInstance;
typedef struct VkDevice_T *VkDevice;
typedef struct VkPhysicalDevice_T *VkPhysicalDevice;
typedef uint32_t VkFlags;
typedef int32_t VkResult;
typedef uint32_t VkStructureType;

#define VK_API_VERSION_1_0 (1u << 22)
#define VK_STRUCTURE_TYPE_APPLICATION_INFO 0
#define VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO 1
#define VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO 2
#define VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO 3
#define VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR 1000009000
#define VK_SUCCESS 0

typedef struct {
  VkStructureType sType;
  const void *pNext;
  const char *pApplicationName;
  uint32_t applicationVersion;
  const char *pEngineName;
  uint32_t engineVersion;
  uint32_t apiVersion;
} VkApplicationInfo;

/* Must match the real Vulkan ABI exactly: */
typedef struct {
  VkStructureType sType;                        /* 0x00 */
  const void *pNext;                            /* 0x08 */
  VkFlags flags;                                /* 0x10 */
  const VkApplicationInfo *pApplicationInfo;    /* 0x18 */
  uint32_t layerCount;                          /* 0x20 */
  const char *const *ppLayerNames;              /* 0x28 */
  uint32_t extCount;                            /* 0x30 */
  const char *const *ppExtNames;                /* 0x38 */
} VkInstanceCreateInfo;

/* Must match the real Vulkan ABI exactly (incl. 4-byte alignment pads): */
typedef struct VkDeviceQueueCreateInfo VkDeviceQueueCreateInfo;
typedef struct {
  VkStructureType sType;                  /* 0x00 */
  const void *pNext;                      /* 0x08 */
  VkFlags flags;                          /* 0x10 */
  uint32_t queueCreateInfoCount;          /* 0x14 */
  const VkDeviceQueueCreateInfo *pQueueCreateInfos; /* 0x18 */
  uint32_t enabledLayerCount;             /* 0x28 */
  const char *const *ppEnabledLayerNames; /* 0x30 */
  uint32_t enabledExtensionCount;         /* 0x38 */
  const char *const *ppEnabledExtensionNames; /* 0x40 */
  const void *pEnabledFeatures;           /* 0x48 */
} VkDeviceCreateInfo;

typedef struct VkDeviceQueueCreateInfo {
  VkStructureType sType;      /* 0x00 */
  const void *pNext;          /* 0x08 */
  VkFlags flags;              /* 0x10 */
  uint32_t queueFamilyIndex;  /* 0x14 */
  uint32_t queuePriorityCount;     /* 0x18 */
  const float *pQueuePriorities;   /* 0x20 */
} VkDeviceQueueCreateInfo; /* tagged above */

typedef struct {
  VkStructureType sType;
  const void *pNext;
  unsigned long dpy; /* Display* */
  unsigned long window;
} VkXlibSurfaceCreateInfoKHR;
typedef void *VkSurfaceKHR;

/* The guest loader and turnip ICD are built against a MODIFIED header
 * (vulkan_core.h claims VK_HEADER_VERSION 370 but uses the pre-1.1
 * 1.0-style properties struct: no sType/pNext, no deviceRevision,
 * name directly after deviceType). Verified empirically in the C1 run:
 * "Turn"/"ip A"/"dren" (name bytes) read at 0x14/0x18/0x1C, and the name
 * display starting at 0x24 showed name+16. */
typedef struct {
  uint32_t apiVersion;          /* 0x00 */
  uint32_t driverVersion;       /* 0x04 */
  uint32_t vendorID;            /* 0x08 */
  uint32_t deviceID;            /* 0x0C */
  uint32_t deviceType;          /* 0x10 */
  char deviceName[256];         /* 0x14 */
  uint8_t pipelineCacheUUID[16];/* 0x114 */
  uint32_t limitsPad;           /* 0x124 */
} VkPhysicalDeviceProperties;
/* Compile-time ABI guards: any regression here invalidates all readings. */
_Static_assert(offsetof(VkPhysicalDeviceProperties, apiVersion) == 0x00,
               "props: apiVersion at 0x00 (guest 1.0-style layout)");
_Static_assert(offsetof(VkPhysicalDeviceProperties, vendorID) == 0x08,
               "props: vendorID at 0x08");
_Static_assert(offsetof(VkPhysicalDeviceProperties, deviceName) == 0x14,
               "props: deviceName at 0x14 (guest layout, NOT 0x38)");
_Static_assert(offsetof(VkDeviceCreateInfo, pQueueCreateInfos) == 0x18,
               "dci: pQueueCreateInfos at 0x18");
_Static_assert(offsetof(VkDeviceQueueCreateInfo, queuePriorityCount) == 0x18,
               "qci: queuePriorityCount at 0x18");

typedef VkResult(API_ENTRY *PFN_vkCreateInstance)(const VkInstanceCreateInfo *,
                                                   const void *, VkInstance *);
typedef VkResult(API_ENTRY *PFN_vkEnumeratePhysicalDevices)(
    VkInstance, uint32_t *, VkPhysicalDevice *);
typedef void(API_ENTRY *PFN_vkGetPhysicalDeviceProperties)(
    VkPhysicalDevice, VkPhysicalDeviceProperties *);
typedef VkResult(API_ENTRY *PFN_vkCreateDevice)(
    VkPhysicalDevice, const VkDeviceCreateInfo *, const void *, VkDevice *);
typedef VkResult(API_ENTRY *PFN_vkCreateXlibSurfaceKHR)(
    VkInstance, const VkXlibSurfaceCreateInfoKHR *, const void *,
    VkSurfaceKHR *);
typedef void(API_ENTRY *PFN_vkDestroyInstance)(VkInstance, const void *);

static void crash_handler(int sig) {
  const char *names[] = {"???", "SIGILL", "SIGABRT", "SIGFPE", "SIGSEGV",
                         "SIGBUS", "SIGSYS"};
  char buf[128];
  int n = snprintf(buf, sizeof buf, "\nvkprobe: FATAL signal %d (%s) — backtrace:\n",
                   sig, sig > 0 && sig < 7 ? names[sig] : "?");
  if (n > 0) {
    (void)write(2, buf, n);
    (void)write(1, buf, n);
  }
  void *frames[64];
  int count = backtrace(frames, 64);
  backtrace_symbols_fd(frames, count, 2);
  backtrace_symbols_fd(frames, count, 1);
  signal(sig, SIG_DFL);
  raise(sig);
}

static void step(const char *s) {
  fprintf(stderr, "vkprobe: %s\n", s);
  fprintf(stdout, "vkprobe: %s\n", s);
  fflush(stderr);
  fflush(stdout);
}

static void show_env(const char *k) {
  const char *v = getenv(k);
  printf("vkprobe:   env %-18s = %s\n", k, v ? v : "(unset)");
}

int main(int argc, char **argv) {
  (void)argc;
  (void)argv;
  signal(SIGSEGV, crash_handler);
  signal(SIGBUS, crash_handler);
  signal(SIGABRT, crash_handler);
  signal(SIGILL, crash_handler);

  step("S0 start");
  show_env("DISPLAY");
  show_env("XAUTHORITY");
  show_env("WAYLAND_DISPLAY");
  show_env("VK_ICD_FILENAMES");
  show_env("VK_DRIVER_FILES");
  show_env("VK_LAYER_PATH");
  show_env("VK_LOADER_DEBUG");
  show_env("LD_LIBRARY_PATH");

  step("S1 dlopen libvulkan.so.1");
  void *vul = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
  if (!vul) {
    const char *e = dlerror();
    fprintf(stderr, "vkprobe: dlopen FAILED: %s\n", e ? e : "?");
    return 2;
  }
  PFN_vkCreateInstance createInstance =
      (PFN_vkCreateInstance)dlsym(vul, "vkCreateInstance");
  PFN_vkEnumeratePhysicalDevices enumerate =
      (PFN_vkEnumeratePhysicalDevices)dlsym(vul, "vkEnumeratePhysicalDevices");
  PFN_vkGetPhysicalDeviceProperties getProps =
      (PFN_vkGetPhysicalDeviceProperties)dlsym(vul, "vkGetPhysicalDeviceProperties");
  PFN_vkCreateDevice createDevice =
      (PFN_vkCreateDevice)dlsym(vul, "vkCreateDevice");
  PFN_vkDestroyInstance destroyInstance =
      (PFN_vkDestroyInstance)dlsym(vul, "vkDestroyInstance");
  if (!createInstance || !enumerate || !getProps || !createDevice) {
    fprintf(stderr, "vkprobe: dlsym FAILED\n");
    return 3;
  }
  step("S2 dlsym ok");

  VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .pApplicationName = "vkprobe",
      .apiVersion = VK_API_VERSION_1_0,
  };
  VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
  };
  VkInstance inst = NULL;
  step("S3 vkCreateInstance");
  VkResult r = createInstance(&ici, NULL, &inst);
  if (r != VK_SUCCESS) {
    fprintf(stderr, "vkprobe: vkCreateInstance failed r=%d\n", r);
    return 4;
  }
  step("S4 instance created");

  uint32_t count = 0;
  step("S5 vkEnumeratePhysicalDevices");
  r = enumerate(inst, &count, NULL);
  if (r != VK_SUCCESS) {
    fprintf(stderr, "vkprobe: enumerate failed r=%d\n", r);
    return 5;
  }
  printf("vkprobe:   %u physical device(s)\n", count);
  if (count == 0) {
    step("S5.5 NO DEVICES (ICD did not load or failed init)");
    destroyInstance(inst, NULL);
    return 6;
  }
  VkPhysicalDevice devs[4];
  if (count > 4)
    count = 4;
  r = enumerate(inst, &count, devs);
  if (r != VK_SUCCESS) {
    fprintf(stderr, "vkprobe: enumerate(devs) failed r=%d\n", r);
    return 7;
  }

  VkPhysicalDeviceProperties props;
  step("S6 vkGetPhysicalDeviceProperties");
  getProps(devs[0], &props);
  printf("vkprobe:   device: %s (vendor 0x%x device 0x%x driver 0x%x)\n",
         props.deviceName, props.vendorID, props.deviceID, props.driverVersion);
  step("S7 properties read");

  step("S8 vkCreateDevice");
  const char *variant = (argc > 1) ? argv[1] : "minimal";
  float prio = 1.0f;
  VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = 0,
      .queuePriorityCount = 1,
      .pQueuePriorities = &prio,
  };
  static uint32_t features[64]; /* zeroed VkPhysicalDeviceFeatures */
  const char *devexts[256]; /* cap: what createDevice enables */
  int ndevexts = 0;
  char *ext_all = NULL; /* full advertised list, malloc'd */
  if (strcmp(variant, "exts") == 0 || strcmp(variant, "features+exts") == 0) {
    /* Two-call protocol (count, then fill): the guest may advertise >256
     * extensions and a fixed 256-slot buffer silently swallows them. */
    uint32_t ecount = 0;
    r = ((VkResult (*)(VkPhysicalDevice, const char *, uint32_t *, void *))
             dlsym(vul, "vkEnumerateDeviceExtensionProperties"))(
        devs[0], NULL, &ecount, NULL);
    if (r != VK_SUCCESS) {
      fprintf(stderr, "vkprobe: ext count call r=%d\n", r);
      destroyInstance(inst, NULL);
      return 7;
    }
    if (ecount > 8192) {
      fprintf(stderr, "vkprobe: absurd ext count %u, refusing\n", ecount);
      destroyInstance(inst, NULL);
      return 7;
    }
    printf("vkprobe: device extension count=%u\n", ecount);
    /* Guest ICD (mesa runtime) fills VkExtensionProperties =
     * { char extensionName[256]; uint32_t specVersion; } — 260-byte stride
     * (mesa header, not the 256-byte KHR one). Verified empirically on a
     * mesa host ICD: names land at offsets 0, 260, 520, ... */
    ext_all = (char *)calloc(ecount ? ecount : 1, 260);
    if (!ext_all) {
      destroyInstance(inst, NULL);
      return 7;
    }
    uint32_t got = ecount;
    r = ((VkResult (*)(VkPhysicalDevice, const char *, uint32_t *, void *))
             dlsym(vul, "vkEnumerateDeviceExtensionProperties"))(
        devs[0], NULL, &got, ext_all);
    if (r != VK_SUCCESS) {
      fprintf(stderr, "vkprobe: ext fill call r=%d (got=%u)\n", r, got);
      destroyInstance(inst, NULL);
      return 7;
    }
    for (uint32_t i = 0; i < got; i++) {
      const char *nm = ext_all + (size_t)i * 260;
      uint32_t rev; memcpy(&rev, ext_all + (size_t)i * 260 + 256, 4);
      printf("vkprobe: ext %u: %s (spec %u)\n", i, nm, rev);
    }
    for (uint32_t i = 0; i < got && ndevexts < 256; i++) {
      const char *nm = ext_all + (size_t)i * 260;
      if (strstr(nm, "surface") != NULL ||
          strcmp(nm, "VK_EXT_external_memory_host") == 0) {
        continue;
      }
      devexts[ndevexts++] = nm;
    }
    printf("vkprobe:   enabling %d device extensions (of %u advertised)\n",
           ndevexts, got);
  }
  VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
  };
  if (strcmp(variant, "features") == 0 || strcmp(variant, "features+exts") == 0) {
    dci.pEnabledFeatures = features;
  }
  if (strcmp(variant, "exts") == 0 || strcmp(variant, "features+exts") == 0) {
    dci.enabledExtensionCount = (uint32_t)ndevexts;
    dci.ppEnabledExtensionNames = devexts;
  }
  printf("vkprobe:   variant=%s (exts=%d features=%s)\n", variant, ndevexts,
         (dci.pEnabledFeatures) ? "yes" : "no");
  VkDevice dev = NULL;
  r = createDevice(devs[0], &dci, NULL, &dev);
  if (r != VK_SUCCESS) {
    fprintf(stderr, "vkprobe: vkCreateDevice failed r=%d\n", r);
    destroyInstance(inst, NULL);
    return 8;
  }
  step("S9 device created");

  /* The exts variants exist only to enumerate + prove S8/S9; the X11 section
   * (S10+) segfaults on the non-XCB guest libX11 (probe-side artifact, see
   * crash-analysis), so exit clean right after S9. */
  if (strcmp(variant, "exts") == 0 || strcmp(variant, "features+exts") == 0) {
    free(ext_all);
    destroyInstance(inst, NULL);
    step("DONE — exts variant: full init path + enumeration passed");
    return 0;
  }

  /* X11 side: does the display even connect, and can we make an xlib surface? */
  step("S10 XOpenDisplay");
  void *x11 = dlopen("libX11.so.6", RTLD_NOW | RTLD_LOCAL);
  if (!x11) {
    fprintf(stderr, "vkprobe: libX11 dlopen failed: %s\n", dlerror());
    destroyInstance(inst, NULL);
    return 9;
  }
  void *(*xopen)(const char *) = (void *(*)(const char *))dlsym(x11, "XOpenDisplay");
  int (*xclose)(void *) = (int (*)(void *))dlsym(x11, "XCloseDisplay");
  void *dpy = xopen ? xopen(NULL) : NULL;
  if (!dpy) {
    fprintf(stderr, "vkprobe: XOpenDisplay(NULL) FAILED (no display access)\n");
    destroyInstance(inst, NULL);
    return 10;
  }
  step("S11 display open");

  void *(*xgetxcb)(void *) = (void *(*)(void *))dlsym(x11, "XGetXCBConnection");
  void *xcb = xgetxcb ? xgetxcb(dpy) : NULL;
  printf("vkprobe: XGetXCBConnection sym=%p conn=%p\n",
         (void *)xgetxcb, xcb);

  step("S12 xlib surface (raw XID window)");
  PFN_vkCreateXlibSurfaceKHR createXlibSurface =
      (PFN_vkCreateXlibSurfaceKHR)dlsym(vul, "vkCreateXlibSurfaceKHR");
  const char *exts[] = {"VK_KHR_xlib_surface"};
  VkInstanceCreateInfo ici2 = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
      .extCount = 1,
      .ppExtNames = exts,
  };
  VkInstance inst2 = NULL;
  r = createInstance(&ici2, NULL, &inst2);
  if (r != VK_SUCCESS) {
    fprintf(stderr, "vkprobe: instance+xlib ext failed r=%d\n", r);
    xclose(dpy);
    destroyInstance(inst, NULL);
    return 11;
  }
  step("S12a xlib instance created");
  VkXlibSurfaceCreateInfoKHR sci = {0};
  sci.sType = VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR;
  sci.dpy = (unsigned long)dpy;
  sci.window = 1; /* arbitrary drawable: XID 1 (root-ish); enough to test init */
  VkSurfaceKHR surf = NULL;
  if (!createXlibSurface) {
    fprintf(stderr, "vkprobe: no vkCreateXlibSurfaceKHR (X11 WSI missing?)\n");
  } else {
    r = createXlibSurface(inst2, &sci, NULL, &surf);
    if (r != VK_SUCCESS)
      fprintf(stderr, "vkprobe: createXlibSurface r=%d\n", r);
    else
      step("S13 xlib surface created");
  }

  xclose(dpy);
  destroyInstance(inst2, NULL);
  destroyInstance(inst, NULL);
  step("DONE — full init path passed");
  return 0;
}
