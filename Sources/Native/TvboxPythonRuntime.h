//
//  TvboxPythonRuntime.h
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  基于 jo32/tvbox-silicon 的 Runtime/AppleRuntime/Native/ApplePython.c 适配：
//  支持插件内嵌 Python.framework（开发证书）与宿主展平到 App/Frameworks（分发证书）两种布局。
//

#ifndef TVBOX_PYTHON_RUNTIME_H
#define TVBOX_PYTHON_RUNTIME_H

#ifdef __cplusplus
extern "C" {
#endif

/// 向内嵌 CPython 3.14 投递一次 PythonHost JSON 请求，返回 heap 分配的 UTF-8 JSON 字符串（调用方须 free）。
/// 必须在 >= 8MB 栈的工作线程上调用；首次调用会加载 Python.framework 并初始化解释器。
char *TVPythonRequest(const char *resourcePath, const char *requestJSON);

#ifdef __cplusplus
}
#endif

#endif /* TVBOX_PYTHON_RUNTIME_H */
