# Gnoix TVBox Runtime Plugin

Gnoix 的独立开源 **TVBox JAR 运行时** 插件。目标是在 iPhone / iPad 本机直接运行 TVBox 的 Android JAR / DEX 爬虫源（`csp_*`），**不依赖任何外部桥接服务器**。

- 独立插件：不放进影幕（`YingMuPlugin`），也不放进宿主（`Gnoix`）
- 插件内嵌 [tvbox-silicon](https://github.com/jo32/tvbox-silicon) 的 Apple 运行时：
  - OpenJDK Zero 解释器 JVM（无 JIT）
  - DEX → JVM class 按需转换与缓存
  - unidbg / Unicorn TCI（native guard JAR 的 ARM64 模拟）
  - JavaHost 与 TVBox Spider 接口
- 插件启动后在本机 `127.0.0.1` 暴露和现有桥接一致的 HTTP 接口（`/health`、`/t4`、`/batch`、`/warm`、`/metrics`、`/upstream`）
- 影幕侧只需把本机地址作为第一优先桥接，原局域网桥接继续作为可选后备

## 当前进度

- [x] 建立仓库与 GPL-3.0 许可
- [ ] GitHub Actions 构建 AppleRuntime（`libTVAppleRuntime.a` + `lib/modules` + `JavaHost`）
- [ ] 插件源码：接入 `EmbeddedJarHost` / `LocalJarHost`
- [ ] 本地 HTTP 服务（对齐 `scripts/yingmu_bridge/bridge.py` 的接口）
- [ ] 打包 `.gnoixplugin` 并发布

## 构建

目前先通过 GitHub Actions 手动触发 `Build Apple Runtime (iOS)` workflow，验证并缓存 Apple 运行时产物：

1. 打开 Actions → `Build Apple Runtime (iOS)` → Run workflow
2. 成功后下载 artifact `AppleRuntime-ios`

上游 Apple 运行时要求 iOS 17+；首次构建较慢（OpenJDK host JDK + iOS Zero target + native bindings），后续依赖 Actions 缓存。

## 上游与许可

- 运行时来自 [jo32/tvbox-silicon](https://github.com/jo32/tvbox-silicon)，许可证 **GPL-3.0**，固定版本见 `.github/workflows/build-runtime.yml` 中的 `TVBOX_SILICON_COMMIT`
- OpenJDK 来自 [openjdk/mobile](https://github.com/openjdk/mobile)（GPLv2 + Classpath Exception，具体以 tvbox-silicon 的构建脚本与第三方声明为准）
- 本插件按 **GPL-3.0** 分发，详见 `LICENSE`
- 插件与 Gnoix 宿主、影幕插件相互独立，通过本机回环 HTTP 通信
