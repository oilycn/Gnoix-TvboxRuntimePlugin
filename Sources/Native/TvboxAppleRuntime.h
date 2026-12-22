//
//  TvboxAppleRuntime.h
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  基于 jo32/tvbox-silicon 的 Runtime/AppleRuntime/Native/AppleRuntime.m 适配。
//

#ifndef TVBOX_APPLE_RUNTIME_H
#define TVBOX_APPLE_RUNTIME_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 向内嵌 OpenJDK Zero 运行时投递一次 JSON 请求，返回 heap 分配的 UTF-8 JSON 字符串（调用方须 free）。
/// 必须在 >= 8MB 栈的工作线程上调用，严禁在主线程或默认 512KB 栈的 GCD 线程直接调用。
char *TVAppleRuntimeRequest(const char *resourcePath, const char *requestJSON);

/// 若 JVM 尚未启动且未失败，则在当前线程完成 OpenJDK Zero 启动（必须在 >= 8MB 栈线程调用）。
/// 返回 true 表示 JVM 已就绪，false 表示启动失败或桩模式不可用。
bool TVAppleRuntimeEnsureStarted(const char *resourcePath);

/// 若 JVM 已启动，则投递 {"command":"trim"} 释放空闲插件运行时与堆内存；未启动时什么也不做。
void TVAppleRuntimeTrimIfStarted(const char *resourcePath);

/// JVM 是否已成功启动。
bool TVAppleRuntimeIsStarted(void);

/// JVM 是否已进入不可恢复的失败状态。
bool TVAppleRuntimeHasFailed(void);

/// 当前进程实际分配（或探测）的 Java 堆上限（MB）。
unsigned long long TVAppleRuntimeHeapLimitMB(void);

/// 最近一次启动或请求错误信息（若无则返回空字符串；调用方须 free）。
char *TVAppleRuntimeCopyLastError(void);

/// 返回当前原生运行时日志文件路径（Caches/tvbox-runtime.log；调用方须 free）。
char *TVAppleRuntimeCopyLogPath(void);

/// 返回当前 Java 输出日志文件路径（Caches/tvbox-java.log；调用方须 free）。
char *TVAppleRuntimeCopyJavaLogPath(void);

/// 线程安全地向 Caches/tvbox-runtime.log 追加一行带时间戳的日志。
void TVAppleRuntimeAppendLog(const char *message);

/// 当前 JVM 是否已成功启用 AppCDS 类数据共享归档。
bool TVAppleRuntimeIsCDSActive(void);

/// 配置自定义存储与日志目录（Worker 子进程指向宿主沙盒目录；宿主内模式默认使用本进程标准目录）。
void TVAppleRuntimeSetStoragePaths(const char *storageRoot, const char *cacheDir);

/// 返回当前运行时引擎标识（如 "on-device" / "on-device-jit"）。
const char *TVAppleRuntimeEngineMode(void);

/// 返回当前运行时虚拟机名称（如 "OpenJDK Zero (免 JIT)" / "OpenJDK 21 HotSpot (JIT)"）。
const char *TVAppleRuntimeVMName(void);

/// 在当前独立子进程中执行一次性 -Xshare:dump 生成 AppCDS 归档文件（完成后会调用 exit）。
bool TVAppleRuntimeDumpCDS(const char *resourcePath, const char *archivePath);

#ifdef __cplusplus
}
#endif

#endif /* TVBOX_APPLE_RUNTIME_H */
