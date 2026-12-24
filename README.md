# 影核（Gnoix-TvboxRuntimePlugin）

**影核**是 Gnoix 的独立开源本机 **TVBox JAR 运行时引擎** 插件。目标是在 iPhone / iPad（iOS 17+）本机直接运行 TVBox 的 Android JAR / DEX 爬虫源（`csp_*`），**不依赖任何外部桥接服务器**。

- 独立插件：不放进影幕（`YingMuPlugin`），也不放进宿主（`Gnoix`）
- 插件内嵌 [tvbox-silicon](https://github.com/jo32/tvbox-silicon) 的 Apple 运行时：
  - OpenJDK Zero 解释器 JVM（无 JIT）
  - DEX → JVM class 按需转换与缓存（排除 iCloud 备份）
  - unidbg / Unicorn TCI（native guard JAR 的 ARM64 模拟）
  - JavaHost 与 TVBox Spider 接口
- 内嵌 CPython 3.14 + 上游 `PythonHost`：
  - 支持 TVBox Type 3 `.py` / `py_` Python 爬虫源（`requests`、`lxml`、`bs4`、`pyquery`、`pycryptodome` 等）
- 内嵌 QuickJS-ng + 上游 `ScriptRuntime` / `ScriptAssets`：
  - 支持 TVBox JavaScript（drpy / drpy2 / drpyS 等）源，兼容 TVBox QuickJS 全局环境与 `lib/*` 资源
  - 通过 `/run` `engine: "js"` 调用，与 Python / Node / JAR 共享本机回环服务、并发、取消与超时
- 内嵌 nodejs-mobile 26 + 上游 `NodeHost`：
  - 支持 CatPawOpen（猫源）Node bundle，导入 `index.js` / `index.js.md5` 时通过 `/run` `engine=node` 展开 `/config` 视频源
  - 复用 NodeHost 的 worker 隔离、取消、超时与媒体代理，NodeMobile 在 Worker 进程中按需暂存到 LP 容器
  - 通过统一 `POST /run`（`engine: "python"`）调用，与 JAR 共享本机回环服务、取消、超时与并发控制
  - 支持插件内嵌 `Frameworks/`（开发证书）与宿主展平到 `App/Frameworks/`（分发证书）两种加载布局
- 插件启动后在本机 `127.0.0.1`（默认 `9981`，被占用自动回退随机端口）暴露与本机桥接兼容的 HTTP 接口（`/health`、`/t4`、`/batch`、`/run`、`/warm`、`/metrics`、`/metrics/reset`、`/cancel`、`/upstream/*`），仅绑定回环地址，不会触发本地网络权限弹窗
- 影幕侧通过 `GnoixTvboxRuntimeBridge` 动态探测本机运行时并优先使用，局域网桥接继续作为可选后备

## 当前进度

- [x] 建立仓库与 GPL-3.0 许可
- [x] 修复 GitHub Actions 构建工作流（双层紧凑缓存 + `AppleRuntime-ios.tar.gz` + `SHA256SUMS` + 自动发布 Release）
- [x] 插件原生桥接：`Sources/Native/TvboxAppleRuntime.m`（适配 Gnoix：不劫持 `stderr`、不用 `atexit` 拦截宿主正常 `exit(0)`、堆上限 192–512 MB、内存压力自动 trim）
- [x] 运行时管理器：`Sources/Runtime/TvboxEmbeddedHost.swift`（8 MB 大栈工作线程、JAR MD5 缓存、响应合并与 TTL 缓存、按源统计与冷启动自适应超时）
- [x] 本机 HTTP 服务：`Sources/Server/TvboxLoopbackHTTPServer.swift`（POSIX BSD Socket，仅监听 `127.0.0.1`）
- [x] 插件入口与运维页：`TvboxRuntimePluginEntry.swift` / `TvboxRuntimeSettingsView.swift`
- [x] 独立拉取与打包脚本：`scripts/fetch_runtime.sh`、`scripts/build_plugin.sh`
- [x] 正式链接生成 `TvboxRuntimePlugin.gnoixplugin` 并通过架构 / 依赖 / 22 个关键导出符号审计
- [x] 发布 `v1.0.0` 到 GitHub Releases（附 `TvboxRuntimePlugin.gnoixplugin`、`AppleRuntime-ios.tar.gz`、`SHA256SUMS`）
- [x] 内嵌 CPython 3.14 + PythonHost（`/run` `engine=python`，`.py` 源解析与取消/超时/本地代理）
- [x] 复用上游 NodeHost + nodejs-mobile 26：支持 CatPawOpen（猫源）bundle，含 `/config` 源展开、`/run` `engine=node`、取消/超时/媒体代理地址
- [x] 复用上游 QuickJS-ng + ScriptRuntime + ScriptAssets：影核新增 `/run` `engine=js`，影幕 HTTP/HTTPS `.js` 源优先走 QuickJS，失败回退内置 JavaScriptCore 引擎
- [ ] 在真机 iOS 17+ 联合实测反馈并持续迭代

## 使用流程

### 1. 构建并发布 AppleRuntime

推一个 `runtime-v*` 标签，或在 GitHub Actions 手动运行 `Build Apple Runtime (iOS)`（勾选 `publish_release`）：

```bash
git tag runtime-v1.0.0
git push origin runtime-v1.0.0
```

工作流会自动构建并上传 `AppleRuntime-ios.tar.gz` 与 `SHA256SUMS` 到 GitHub Releases。

### 2. 拉取运行时产物

```bash
./scripts/fetch_runtime.sh --tag runtime-v1.0.0
# 或使用本地下载的归档
./scripts/fetch_runtime.sh --archive /path/to/AppleRuntime-ios.tar.gz
```

产物会校验 SHA-256 并解压至 `Vendor/AppleRuntime/iphoneos/`（已加入 `.gitignore`）。

### 2.5 构建并打包内嵌 Python 运行时（可选）

```bash
brew install python@3.14
HOST_PYTHON=/opt/homebrew/opt/python@3.14/bin/python3.14 ./scripts/build_apple_python.sh ios
./scripts/package_python_runtime.sh
# 解压/复制到 Vendor/ApplePython/iphoneos（或设置 APPLE_PYTHON_DIR 指向解压目录）
```

GitHub Actions 也可以手动运行 `Build ApplePython Runtime (iOS)` 工作流获取 `ApplePython-ios.tar.gz` 产物。

### 2.6 准备 NodeMobile 运行时（猫源，可选）

```bash
./scripts/fetch_node_mobile.sh
./scripts/package_node_runtime.sh
```

### 2.7 内置测试源

`Fixtures/tests/` 提供三类测试源订阅，推送到 GitHub 后可直接用 raw 地址导入：

- `python.json`：Python 源（`python_test.py`）
- `quickjs.json`：QuickJS JS 源（`quickjs_test.js`）
- `test_catpaw/index.js.md5`：CatPawOpen 猫源 bundle

### 3. 构建并打包 `.gnoixplugin`

需要本机已存在或可编译 `GnoixPluginKit.framework`（默认从 `../GNOIX` 查找，可用 `GNOIX_ROOT` 或 `PLUGINKIT_DIR` 覆盖）：

```bash
./scripts/build_plugin.sh
```

输出：`dist/TvboxRuntimePlugin.gnoixplugin`（严禁对主二进制 strip 导出符号，以保留 OpenJDK / JNA / Unicorn / Keystone / Capstone / CPython 的 `dlsym` 静态符号）。未提供 `Vendor/ApplePython/iphoneos` 时仍可构建仅 JAR 引擎的插件。

GitHub Actions 也可以手动运行 `Build TvboxRuntimePlugin` 工作流，分别传入 `runtime_tag` 与 `python_tag` 组装完整插件。

离线语法与类型校验（无需提前下载 `libTVAppleRuntime.a`）：

```bash
./scripts/build_plugin.sh --syntax-check
```

### 4. 导入 Gnoix

1. 打开 Gnoix → **设置 → Gnoix 插件 → 导入 Gnoix 插件**，选择 `TvboxRuntimePlugin.gnoixplugin`；
2. 彻底关闭并重新打开 Gnoix（系统低于 iOS 17.0 时加载器会自动跳过并提示原因）；
3. 进入 **设置 → 影核** 可查看 JVM 状态、堆上限、AppCDS 缓存、按源统计、日志，或执行释放内存 / 清理缓存；
4. 影幕会自动探测本机 `127.0.0.1` 运行时并优先使用，未开启或失败时自动回退到局域网桥接。

## 注意事项

- 上游 Apple 运行时要求 **iOS 17.0+**（仅真机 arm64）。
- 首次调用 JAR 源时才会懒加载 OpenJDK Zero JVM，首次调用 Python 源时才会加载 CPython；平时不占用额外运行时内存。
- Python 源依赖 iOS 适配版 CPython 3.14（`Python-Apple-support` + 上游 `PythonHost`），不含 `cffi` / `cryptography`，少数依赖这些库的 Python 源仍可能失败。
- OpenJDK Zero 在同一个进程内不支持销毁重建 JVM，出现启动失败后需重启 App；进入后台或收到内存警告时插件会自动投递 `trim` 释放空闲堆。
- 搜索/详情并发默认上限为 8（可在 设置 → 影核 → 搜索并发上限 调整为 1~12），搜索类请求以网络等待为主，HotSpot 真 JIT 下可接近 TVBox 的多源并发体验；客户端取消请求时会调用 `/cancel` 立即释放 JVM 并发槽位。

## 上游与许可

- 运行时来自 [jo32/tvbox-silicon](https://github.com/jo32/tvbox-silicon)，许可证 **GPL-3.0**，固定版本见 `.github/workflows/build-runtime.yml` 中的 `TVBOX_SILICON_COMMIT`
- OpenJDK 来自 [openjdk/mobile](https://github.com/openjdk/mobile)（GPLv2 + Classpath Exception）
- 完整第三方依赖与许可说明见 [NOTICE](./NOTICE)
- 本插件按 **GPL-3.0** 分发，详见 [LICENSE](./LICENSE)
