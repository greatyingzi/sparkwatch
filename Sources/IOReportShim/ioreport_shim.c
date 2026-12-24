#include "ioreport_shim.h"

#include <dlfcn.h>
#include <string.h>
#include <time.h>
#include <mach/mach.h>
#include <mach/processor_info.h>
#include <CoreFoundation/CoreFoundation.h>

typedef void *IOReportSubscriptionRef;
typedef CFDictionaryRef (*fn_copy)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
typedef IOReportSubscriptionRef (*fn_sub)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
typedef CFDictionaryRef (*fn_samples)(IOReportSubscriptionRef, CFMutableDictionaryRef, CFTypeRef);
typedef CFStringRef (*fn_str)(CFDictionaryRef);
typedef int64_t (*fn_int)(CFDictionaryRef, int32_t);

static fn_copy g_copy;
static fn_sub g_sub;
static fn_samples g_samples;
static fn_str g_get_group;
static fn_str g_get_chan;
static fn_str g_get_unit;
static fn_int g_get_val;
static IOReportSubscriptionRef g_subscription;
static CFMutableDictionaryRef g_channels;
static int g_initialized;
static int g_power_baseline;
static double g_last_cpu_j;
static double g_last_gpu_j;
static double g_last_time;

static double monotonic_seconds(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static double unit_to_joules(const char *unit) {
  if (!unit) return 1.0;
  if (strcmp(unit, "nJ") == 0) return 1e-9;
  if (strcmp(unit, "uJ") == 0 || strcmp(unit, "µJ") == 0) return 1e-6;
  if (strcmp(unit, "mJ") == 0) return 1e-3;
  if (strcmp(unit, "kJ") == 0) return 1e3;
  return 1.0;  // J
}

static int ensure_init(void) {
  if (g_initialized) return g_subscription != NULL;
  g_initialized = 1;
  void *lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW);
  if (!lib) return 0;
  g_copy = (fn_copy)dlsym(lib, "IOReportCopyChannelsInGroup");
  g_sub = (fn_sub)dlsym(lib, "IOReportCreateSubscription");
  g_samples = (fn_samples)dlsym(lib, "IOReportCreateSamples");
  g_get_group = (fn_str)dlsym(lib, "IOReportChannelGetGroup");
  g_get_chan = (fn_str)dlsym(lib, "IOReportChannelGetChannelName");
  g_get_unit = (fn_str)dlsym(lib, "IOReportChannelGetUnitLabel");
  g_get_val = (fn_int)dlsym(lib, "IOReportSimpleGetIntegerValue");
  if (!g_copy || !g_sub || !g_samples || !g_get_group || !g_get_chan || !g_get_unit || !g_get_val) {
    return 0;
  }
  CFDictionaryRef raw = g_copy(CFSTR("Energy Model"), NULL, 0, 0, 0);
  if (!raw) return 0;
  CFMutableDictionaryRef channels = CFDictionaryCreateMutableCopy(
      kCFAllocatorDefault, CFDictionaryGetCount(raw), raw);
  CFRelease(raw);
  if (!channels) return 0;
  CFMutableDictionaryRef dict = NULL;
  g_subscription = g_sub(NULL, channels, &dict, 0, NULL);
  if (dict) CFRelease(dict);
  if (!g_subscription) {
    CFRelease(channels);
    return 0;
  }
  g_channels = channels;
  return 1;
}

int sw_local_power_sample(double *cpu_watts, double *gpu_watts) {
  if (cpu_watts) *cpu_watts = 0;
  if (gpu_watts) *gpu_watts = 0;
  if (!ensure_init()) return 0;

  CFDictionaryRef sample = g_samples(g_subscription, g_channels, NULL);
  if (!sample) return 0;
  CFArrayRef arr = (CFArrayRef)CFDictionaryGetValue(sample, CFSTR("IOReportChannels"));
  if (!arr) return 0;

  double cpu_j = 0;
  double gpu_j = 0;
  CFIndex n = CFArrayGetCount(arr);
  for (CFIndex i = 0; i < n; i++) {
    CFDictionaryRef item = (CFDictionaryRef)CFArrayGetValueAtIndex(arr, i);
    CFStringRef grp = g_get_group(item);
    if (!grp) continue;
    char gb[64] = {0};
    CFStringGetCString(grp, gb, sizeof gb, kCFStringEncodingUTF8);
    if (strcmp(gb, "Energy Model") != 0) continue;

    CFStringRef chref = g_get_chan(item);
    if (!chref) continue;
    char cb[64] = {0};
    CFStringGetCString(chref, cb, sizeof cb, kCFStringEncodingUTF8);
    CFStringRef uref = g_get_unit(item);
    char ub[16] = {0};
    if (uref) CFStringGetCString(uref, ub, sizeof ub, kCFStringEncodingUTF8);
    int64_t raw = g_get_val(item, 0);
    double joules = (double)raw * unit_to_joules(ub);

    if (strcmp(cb, "GPU Energy") == 0) {
      gpu_j += joules;
    } else if (strstr(cb, "SRAM") == NULL && strstr(cb, "CPM") == NULL &&
               (strncmp(cb, "EACC_CPU", 8) == 0 || strstr(cb, "_CPU") != NULL)) {
      cpu_j += joules;
    }
  }

  double t = monotonic_seconds();
  if (!g_power_baseline) {
    // 首个样本只是基线（实测首轮 IOReport 值未初始化/为 0）。
    g_power_baseline = 1;
    g_last_cpu_j = cpu_j;
    g_last_gpu_j = gpu_j;
    g_last_time = t;
    return 0;
  }
  double dt = t - g_last_time;
  if (dt <= 0.001) return 0;
  double cpu_w = (cpu_j - g_last_cpu_j) / dt;
  double gpu_w = (gpu_j - g_last_gpu_j) / dt;
  g_last_cpu_j = cpu_j;
  g_last_gpu_j = gpu_j;
  g_last_time = t;
  // 计数复位或异常值：这一拍不出数，下一拍重新基线。
  if (cpu_w < 0 || gpu_w < 0 || cpu_w > 2000 || gpu_w > 2000) return 0;
  if (cpu_watts) *cpu_watts = cpu_w;
  if (gpu_watts) *gpu_watts = gpu_w;
  return 1;
}

static unsigned long long g_prev_total_ticks;
static unsigned long long g_prev_idle_ticks;
static int g_usage_baseline;

int sw_local_cpu_usage(double *usage_pct) {
  if (usage_pct) *usage_pct = 0;
  natural_t num_cpus = 0;
  processor_info_array_t info = NULL;
  mach_msg_type_number_t count = 0;
  kern_return_t kr = host_processor_info(
      mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &num_cpus, &info, &count);
  if (kr != KERN_SUCCESS || !info || count == 0) return 0;

  unsigned long long total = 0;
  unsigned long long idle = 0;
  for (natural_t i = 0; i < num_cpus; i++) {
    natural_t base = i * CPU_STATE_MAX;
    total += info[base + CPU_STATE_USER] + info[base + CPU_STATE_SYSTEM] +
             info[base + CPU_STATE_IDLE] + info[base + CPU_STATE_NICE];
    idle += info[base + CPU_STATE_IDLE];
  }
  vm_deallocate(mach_task_self(), (vm_address_t)info, count * sizeof(integer_t));

  if (!g_usage_baseline) {
    g_usage_baseline = 1;
    g_prev_total_ticks = total;
    g_prev_idle_ticks = idle;
    return 0;
  }
  unsigned long long dt = total - g_prev_total_ticks;
  unsigned long long di = idle - g_prev_idle_ticks;
  g_prev_total_ticks = total;
  g_prev_idle_ticks = idle;
  if (dt == 0 || di > dt) return 0;
  double pct = 100.0 * ((double)(dt - di) / (double)dt);
  if (pct < 0 || pct > 100) return 0;
  if (usage_pct) *usage_pct = pct;
  return 1;
}
