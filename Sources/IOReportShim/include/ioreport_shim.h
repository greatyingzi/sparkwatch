#ifndef IO_REPORT_SHIM_H
#define IO_REPORT_SHIM_H

/// macOS 本机免 root 硬件采样（供 SparkWatch `isLocal` 节点使用）。
///
/// - 功耗：IOReport `Energy Model` 通道（GPU 走 `GPU Energy`（nJ）；
///   CPU 走 `EACC_CPU*/PACC*_CPU*` 集群通道之和（mJ）），运行时 dlopen
///   `/usr/lib/libIOReport.dylib`，不链接私有库、不要求管理员权限。
/// - CPU 利用率：`host_processor_info(PROCESSOR_CPU_LOAD_INFO)` 两次采样差分。
///
/// 两者都需要两次采样才能出值：**首次调用只建立基线并返回 0**，
/// 之后返回 1 并填出结果。计数复位/异常（负值或超量程）时只重设基线并返回 0。

/// 功耗输出（瓦特）。返回 1=可用，0=基线未就绪或采集失败。
int sw_local_power_sample(double *cpu_watts, double *gpu_watts);

/// CPU 总利用率（0..100，全部核心平均口径）。返回 1=可用，0=基线未就绪或失败。
int sw_local_cpu_usage(double *usage_pct);

#endif
