//
//  TvboxWorkerCoordinator.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  协调宿主内 Zero (免 JIT) 与独立 LiveProcess 子进程 HotSpot 21 (真 JIT) 双引擎生命周期：
//  - 新宿主且配对文件就绪：优先拉起 LiveProcess HotSpot 21 JIT Worker（支持非 TXM 与 iOS 26 TXM）
//  - 严格单飞串行化：防止多处入口并发拉起多个 LiveProcess 实例互相踩踏
//  - 动态端口回报：Worker 绑定实际端口后经 .worker_ipc/worker_ready_<nonce>.json 通知宿主，避免 9981 被占时误报 VPN 超时
//  - 旧宿主 / 未配置配对文件 / 本机通道未就绪 / JIT 失败：自动无缝回退宿主内 OpenJDK Zero + AppCDS，并给出真实阶段原因
//

import Foundation
import notify

public enum TvboxActiveEngineMode: String, Sendable {
    case starting = "starting"
    case hotspotJIT = "hotspot21-jit"
    case zeroFallback = "zero"
}

public final class TvboxWorkerCoordinator: @unchecked Sendable {
    public static let shared = TvboxWorkerCoordinator()

    private static let preferJITDefaultsKey = "TvboxRuntime.PreferJITWorker"
    private static let localAPIBaseURLKey = "TvboxRuntime.LocalAPIBaseURL"
    private static let localAPITokenKey = "TvboxRuntime.LocalAPIToken"
    private static let preferredPort: UInt16 = 9981

    /// 单飞串行锁：确保同一时刻只有一个线程执行 JIT Worker / Zero 启动与重启流程
    private let ensureLock = NSLock()
    private let lock = NSLock()
    private let lifecycleQueue = DispatchQueue(label: "tvbox.worker.coordinator", qos: .userInitiated)

    private var _activeMode: TvboxActiveEngineMode = .starting
    private var _activeWorkerPID: Int32 = 0
    private var _activeWorkerPort: UInt16 = 0
    private var _activeReadyFilePath: String = ""
    private var _fallbackReason: String = ""
    private var _cdsDumpScheduled = false
    private var _isDumpingCDS = false
    private let workerAuthToken: String = TvboxLoopbackHTTPServer.shared.authToken

    private static let wakeNotificationName = "cn.oily.gnoix.tvbox.worker.wake"

    private init() {}

    public var preferJITWorker: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.preferJITDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.preferJITDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.preferJITDefaultsKey)
        }
    }

    /// 引擎并发上限：默认 8（范围 1...12），搜索类请求以网络等待为主，适当并发可接近 TVBox 体验。
    public var maxConcurrencySetting: Int {
        get {
            let saved = UserDefaults.standard.integer(forKey: "TvboxRuntime.MaxConcurrency")
            if saved >= 1 && saved <= 12 { return saved }
            return 8
        }
        set {
            let clamped = max(1, min(12, newValue))
            UserDefaults.standard.set(clamped, forKey: "TvboxRuntime.MaxConcurrency")
        }
    }

    public var activeMode: TvboxActiveEngineMode {
        lock.lock()
        defer { lock.unlock() }
        return _activeMode
    }

    public var activeWorkerPID: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return _activeWorkerPID
    }

    public var activeWorkerPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _activeWorkerPort > 0 ? _activeWorkerPort : Self.preferredPort
    }

    public var fallbackReason: String {
        lock.lock()
        defer { lock.unlock() }
        return _fallbackReason
    }

    public var isDumpingCDS: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isDumpingCDS
    }

    public var currentBaseURLString: String? {
        lock.lock()
        let mode = _activeMode
        let pid = _activeWorkerPID
        let port = _activeWorkerPort > 0 ? _activeWorkerPort : Self.preferredPort
        lock.unlock()
        if mode == .hotspotJIT && pid > 0 {
            return "http://127.0.0.1:\(port)"
        }
        return TvboxLoopbackHTTPServer.shared.baseURLString
    }

    public var currentAuthToken: String {
        workerAuthToken
    }

    public var isHotSpotBundlePresent: Bool {
        let res = TvboxEmbeddedHost.shared.resourcePath
        let workerDylib = (res as NSString).appendingPathComponent("HotSpot21/libTvboxJITWorker.dylib")
        let jvmDylib = (res as NSString).appendingPathComponent("HotSpot21/lib/server/libjvm.dylib")
        let fm = FileManager.default
        return fm.fileExists(atPath: workerDylib) && fm.fileExists(atPath: jvmDylib)
    }

    // MARK: - Worker IPC 目录（置于 Documents/Plugins/tvbox-runtime/.worker_ipc 下，确保安全作用域书签稳定可用）

    private func prepareIPCDirectory() -> String {
        let resPath = TvboxEmbeddedHost.shared.resourcePath
        let pluginRoot = (resPath as NSString).deletingLastPathComponent
        let ipcDir = (pluginRoot as NSString).appendingPathComponent(".worker_ipc")
        let fm = FileManager.default
        try? fm.createDirectory(atPath: ipcDir, withIntermediateDirectories: true)

        // 清理 5 分钟前的过期状态/标志文件
        if let items = try? fm.contentsOfDirectory(atPath: ipcDir) {
            let cutoff = Date().addingTimeInterval(-300)
            for name in items {
                let full = (ipcDir as NSString).appendingPathComponent(name)
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let mtime = attrs[.modificationDate] as? Date,
                   mtime < cutoff {
                    try? fm.removeItem(atPath: full)
                }
            }
        }
        return ipcDir
    }

    private func readStatusLines(from path: String) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return []
        }
        return text
            .split(whereSeparator: { $0.isNewline })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func compactStageSummary(from lines: [String]) -> String {
        guard let last = lines.last else { return "" }
        if let idx = last.range(of: "] ") {
            return String(last[idx.upperBound...])
        }
        return last
    }

    private func dumpStatusTraceToDiagnosticLog(_ lines: [String], prefix: String) {
        guard !lines.isEmpty else {
            TvboxEmbeddedHost.shared.appendDiagnosticLog("\(prefix)：未收到 Worker 阶段回报（可能书签或 LiveProcess 入口未执行）")
            return
        }
        let tail = lines.suffix(12).joined(separator: " | ")
        TvboxEmbeddedHost.shared.appendDiagnosticLog("\(prefix)：\(tail)")
    }

    private func readReadyPort(from path: String) -> UInt16? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let num = (obj["port"] as? NSNumber)?.intValue,
              num > 0, num <= 65535 else {
            return nil
        }
        return UInt16(num)
    }

    // MARK: - 宿主零耦合探测（GnoixHeadlessWorkerHost）

    private static var workerHostClass: NSObject.Type? {
        NSClassFromString("GnoixHeadlessWorkerHost") as? NSObject.Type
    }

    public var isHostWorkerSupported: Bool {
        guard let cls = Self.workerHostClass else { return false }
        let sel = NSSelectorFromString("isSupported")
        guard cls.responds(to: sel), let method = class_getClassMethod(cls, sel) else { return false }
        typealias Fn = @convention(c) (AnyClass, Selector) -> Bool
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(cls, sel)
    }

    public var canHostEnableInAppJIT: Bool {
        guard let cls = Self.workerHostClass else { return false }
        let sel = NSSelectorFromString("canEnableInAppJIT")
        guard cls.responds(to: sel), let method = class_getClassMethod(cls, sel) else { return false }
        typealias Fn = @convention(c) (AnyClass, Selector) -> Bool
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(cls, sel)
    }

    public var hostHasTXM: Bool {
        guard let cls = Self.workerHostClass else { return false }
        let sel = NSSelectorFromString("hasTXM")
        guard cls.responds(to: sel), let method = class_getClassMethod(cls, sel) else { return false }
        typealias Fn = @convention(c) (AnyClass, Selector) -> Bool
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(cls, sel)
    }

    private func hostSpawnWorker(
        dylibPath: String,
        entrySymbol: String,
        configJSON: String,
        bookmarkPaths: [String],
        enableJIT: Bool,
        jitAbortPath: String?
    ) -> Int32 {
        guard let cls = Self.workerHostClass else { return 0 }
        let sel = NSSelectorFromString("spawnWorkerWithDylibPath:entrySymbol:configJSON:bookmarkPaths:enableJIT:jitAbortPath:")
        guard cls.responds(to: sel), let method = class_getClassMethod(cls, sel) else { return 0 }
        typealias Fn = @convention(c) (AnyClass, Selector, NSString, NSString, NSString, NSArray, ObjCBool, NSString?) -> Int32
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(
            cls,
            sel,
            dylibPath as NSString,
            entrySymbol as NSString,
            configJSON as NSString,
            bookmarkPaths as NSArray,
            ObjCBool(enableJIT),
            jitAbortPath as NSString?
        )
    }

    private func hostIsWorkerAlive(_ pid: Int32) -> Bool {
        guard pid > 0, let cls = Self.workerHostClass else { return false }
        let sel = NSSelectorFromString("isWorkerAlive:")
        guard cls.responds(to: sel), let method = class_getClassMethod(cls, sel) else { return false }
        typealias Fn = @convention(c) (AnyClass, Selector, Int32) -> Bool
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(cls, sel, pid)
    }

    private func hostTerminateWorker(_ pid: Int32) {
        guard pid > 0, let cls = Self.workerHostClass else { return }
        let sel = NSSelectorFromString("terminateWorker:")
        guard cls.responds(to: sel), let method = class_getClassMethod(cls, sel) else { return }
        typealias Fn = @convention(c) (AnyClass, Selector, Int32) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(cls, sel, pid)
    }

    // MARK: - 启动与自愈（单飞串行）

    public func bootstrapAsync() {
        lifecycleQueue.async { [weak self] in
            self?.ensureRunningSync(forceRestart: false)
        }
    }

    public func restartAsync() {
        lifecycleQueue.async { [weak self] in
            self?.ensureRunningSync(forceRestart: true)
        }
    }

    @discardableResult
    public func ensureRunningSync(forceRestart: Bool = false) -> String? {
        ensureLock.lock()
        defer { ensureLock.unlock() }

        lock.lock()
        let curMode = _activeMode
        let curPID = _activeWorkerPID
        let curPort = _activeWorkerPort > 0 ? _activeWorkerPort : Self.preferredPort
        let curReadyPath = _activeReadyFilePath
        lock.unlock()

        if !forceRestart {
            if curMode == .hotspotJIT && curPID > 0 && hostIsWorkerAlive(curPID) {
                if probeJITHealth(port: curPort, timeout: 0.5) {
                    return "http://127.0.0.1:\(curPort)"
                }
                // iOS 熄屏挂起可能回收子进程监听套接字（errno=9），先发唤醒通知给仍存活的热态 Worker 自愈，避免 30s 冷重启。
                notify_post(Self.wakeNotificationName)
                TvboxEmbeddedHost.shared.appendDiagnosticLog("🔔 检测到热态 Worker (pid=\(curPID)) 套接字无响应，尝试唤醒自愈…")
                for _ in 0..<6 {
                    Thread.sleep(forTimeInterval: 0.25)
                    if !hostIsWorkerAlive(curPID) {
                        break
                    }
                    let latestPort = (!curReadyPath.isEmpty ? readReadyPort(from: curReadyPath) : nil) ?? curPort
                    if probeJITHealth(port: latestPort, timeout: 0.4) {
                        let url = "http://127.0.0.1:\(latestPort)"
                        lock.lock()
                        _activeWorkerPort = latestPort
                        lock.unlock()
                        saveHostDefaults(baseURL: url)
                        TvboxEmbeddedHost.shared.appendDiagnosticLog("♻️ 热态 HotSpot 21 Worker 套接字自愈成功（免重启复用，127.0.0.1:\(latestPort)）")
                        return url
                    }
                }
            }
            if curMode == .zeroFallback && TvboxLoopbackHTTPServer.shared.isRunning {
                let ok = TvboxLoopbackHTTPServer.shared.ensureRunning(preferredPort: Self.preferredPort)
                if ok, let url = TvboxLoopbackHTTPServer.shared.baseURLString {
                    saveHostDefaults(baseURL: url)
                    return url
                }
            }
        }

        if forceRestart {
            if curPID > 0 {
                hostTerminateWorker(curPID)
            }
            TvboxLoopbackHTTPServer.shared.stop()
            lock.lock()
            _activeWorkerPID = 0
            _activeWorkerPort = 0
            _activeReadyFilePath = ""
            _activeMode = .starting
            _fallbackReason = ""
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.15)
        }

        // 先尝试 HotSpot 21 真 JIT Worker
        if let reason = tryStartHotSpotWorker() {
            // 降级到宿主内 Zero (免 JIT + AppCDS)
            if curPID > 0 {
                hostTerminateWorker(curPID)
            }
            lock.lock()
            _activeWorkerPID = 0
            _activeWorkerPort = 0
            _activeReadyFilePath = ""
            _activeMode = .zeroFallback
            _fallbackReason = reason
            lock.unlock()

            TvboxEmbeddedHost.shared.appendDiagnosticLog("ℹ️ 回退宿主内 OpenJDK Zero 模式（原因：\(reason)）")
            if TvboxLoopbackHTTPServer.shared.ensureRunning(preferredPort: Self.preferredPort),
               let url = TvboxLoopbackHTTPServer.shared.baseURLString {
                saveHostDefaults(baseURL: url)
                TvboxEmbeddedHost.shared.prewarmJVMAsync(delay: 1.5)
                scheduleZeroCDSDumpIfNeeded()
                return url
            }
            return nil
        }

        return currentBaseURLString
    }

    /// 尝试启动独立 HotSpot 21 JIT Worker；返回 nil 表示成功，返回非空字符串表示降级原因。
    private func tryStartHotSpotWorker() -> String? {
        guard preferJITWorker else {
            return "已手动关闭真 JIT 加速"
        }
        guard isHotSpotBundlePresent else {
            return "插件包内未包含 HotSpot21 资源"
        }
        guard isHostWorkerSupported else {
            return "当前宿主不支持无界面 LiveProcess 子进程（请更新宿主 IPA）"
        }
        guard canHostEnableInAppJIT else {
            return "未检测到本地配对文件 (PairingFile)，无法端内挂载真 JIT"
        }

        // 确保宿主内 HTTP 未占用 9981 端口
        TvboxLoopbackHTTPServer.shared.stop()

        let fm = FileManager.default
        let resPath = TvboxEmbeddedHost.shared.resourcePath
        let pluginRoot = (resPath as NSString).deletingLastPathComponent
        let storageRoot = TvboxEmbeddedHost.shared.storageRoot.path
        let workerLogsDir = TvboxEmbeddedHost.shared.workerLogsDir.path
        try? fm.createDirectory(atPath: workerLogsDir, withIntermediateDirectories: true)
        let workerDylib = (resPath as NSString).appendingPathComponent("HotSpot21/libTvboxJITWorker.dylib")

        let ipcDir = prepareIPCDirectory()
        let nonce = String(UUID().uuidString.prefix(8))
        let abortPath = (ipcDir as NSString).appendingPathComponent("worker_abort_\(nonce).flag")
        let readyPath = (ipcDir as NSString).appendingPathComponent("worker_ready_\(nonce).json")
        let statusPath = (ipcDir as NSString).appendingPathComponent("worker_status_\(nonce).log")

        let config: [String: Any] = [
            "resourcePath": resPath,
            "storageRoot": storageRoot,
            "cacheDir": workerLogsDir,
            "port": Int(Self.preferredPort),
            "authToken": workerAuthToken,
            "autoPrewarm": TvboxEmbeddedHost.shared.autoPrewarmEnabled,
            "maxConcurrency": maxConcurrencySetting,
            "readyFilePath": readyPath,
            "statusFilePath": statusPath
        ]
        guard let cfgData = try? JSONSerialization.data(withJSONObject: config),
              let cfgJSON = String(data: cfgData, encoding: .utf8) else {
            return "构造 JIT Worker 配置 JSON 失败"
        }

        let bookmarks = [ipcDir, pluginRoot, resPath, storageRoot, workerLogsDir]

        TvboxEmbeddedHost.shared.appendDiagnosticLog("🚀 正在拉起独立 LiveProcess HotSpot 21 真 JIT Worker (nonce=\(nonce))...")
        let pid = hostSpawnWorker(
            dylibPath: workerDylib,
            entrySymbol: "GnoixHeadlessWorkerMain",
            configJSON: cfgJSON,
            bookmarkPaths: bookmarks,
            enableJIT: true,
            jitAbortPath: abortPath
        )
        guard pid > 0 else {
            let lines = readStatusLines(from: statusPath)
            dumpStatusTraceToDiagnosticLog(lines, prefix: "📋 Worker 启动失败追踪")
            return "拉起 LiveProcess 子进程失败"
        }

        // 最多等待 90 秒：首次运行可能触发宿主自动下载并挂载 DDI（约 20MB），之后为 JIT 挂载 (1-6s) + HotSpot 21 启动 + HTTP 绑定
        let deadline = Date().timeIntervalSince1970 + 90.0
        var reportedPort: UInt16? = nil
        while Date().timeIntervalSince1970 < deadline {
            if let abortText = try? String(contentsOfFile: abortPath, encoding: .utf8) {
                let reason = abortText.trimmingCharacters(in: .whitespacesAndNewlines)
                let lines = readStatusLines(from: statusPath)
                dumpStatusTraceToDiagnosticLog(lines, prefix: "📋 Worker 中止追踪 (pid=\(pid))")
                hostTerminateWorker(pid)
                try? fm.removeItem(atPath: abortPath)
                if !reason.isEmpty && reason != "1" {
                    return "端内 JIT 挂载失败：\(reason)"
                }
                return "端内 JIT 挂载失败（请确认本机直连 / 回环通道可达，且已开启开发者模式；宿主会自动挂载 DDI）"
            }

            if !hostIsWorkerAlive(pid) {
                let lines = readStatusLines(from: statusPath)
                dumpStatusTraceToDiagnosticLog(lines, prefix: "📋 Worker 退出追踪 (pid=\(pid))")
                let lastStage = compactStageSummary(from: lines)
                if lastStage.isEmpty {
                    return "JIT Worker 子进程意外退出"
                }
                return "JIT Worker 子进程意外退出（\(lastStage)）"
            }

            if reportedPort == nil, let p = readReadyPort(from: readyPath) {
                reportedPort = p
                TvboxEmbeddedHost.shared.appendDiagnosticLog("📡 JIT Worker 已回报监听端口：127.0.0.1:\(p) (pid=\(pid))")
            }

            let probePort = reportedPort ?? Self.preferredPort
            if probeJITHealth(port: probePort, timeout: 0.6) {
                let url = "http://127.0.0.1:\(probePort)"
                lock.lock()
                _activeWorkerPID = pid
                _activeWorkerPort = probePort
                _activeReadyFilePath = readyPath
                _activeMode = .hotspotJIT
                _fallbackReason = ""
                lock.unlock()
                saveHostDefaults(baseURL: url)
                let lines = readStatusLines(from: statusPath)
                if !lines.isEmpty {
                    TvboxEmbeddedHost.shared.appendDiagnosticLog("📋 Worker 就绪阶段：\(compactStageSummary(from: lines))")
                }
                TvboxEmbeddedHost.shared.appendDiagnosticLog("✅ HotSpot 21 真 JIT Worker 已接管 \(url) (pid=\(pid))")
                scheduleHotSpotCDSDumpIfNeeded()
                return nil
            }
            Thread.sleep(forTimeInterval: 0.35)
        }

        let lines = readStatusLines(from: statusPath)
        dumpStatusTraceToDiagnosticLog(lines, prefix: "📋 Worker 超时追踪 (pid=\(pid))")
        hostTerminateWorker(pid)
        let lastStage = compactStageSummary(from: lines)
        if lastStage.isEmpty {
            return "等待 JIT Worker 就绪超时（未收到子进程阶段回报）"
        }
        return "等待 JIT Worker 就绪超时（最后阶段：\(lastStage)）"
    }

    private func probeJITHealth(port: UInt16, timeout: TimeInterval) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let sema = DispatchSemaphore(value: 0)
        var ok = false
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sema.signal() }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }
            if (obj["ok"] as? Bool) == true && (obj["mode"] as? String) == "on-device-jit" {
                ok = true
            }
        }
        task.resume()
        _ = sema.wait(timeout: .now() + timeout + 0.3)
        return ok
    }

    /// HotSpot 21 模式下借用独立短命 LiveProcess 后台一次性生成 AppCDS .jsa 归档（主 Worker 已脱离 TXM 调试器，互不冲突）。
    private func scheduleHotSpotCDSDumpIfNeeded() {
        guard isHostWorkerSupported, canHostEnableInAppJIT else { return }
        lock.lock()
        if _cdsDumpScheduled {
            lock.unlock()
            return
        }
        _cdsDumpScheduled = true
        lock.unlock()

        lifecycleQueue.asyncAfter(deadline: .now() + 12.0) { [weak self] in
            guard let self, self.activeMode == .hotspotJIT, self.canHostEnableInAppJIT else { return }
            self.fetchRemoteHealth { [weak self] health in
                guard let self, self.activeMode == .hotspotJIT else { return }
                let detail = health?["javaDetail"] as? [String: Any]
                let heapMB = (detail?["heapLimitMB"] as? NSNumber)?.uint64Value ?? TvboxEmbeddedHost.shared.heapLimitMB
                guard heapMB >= 128 else { return }

                let fm = FileManager.default
                let resPath = TvboxEmbeddedHost.shared.resourcePath
                let storageRoot = TvboxEmbeddedHost.shared.storageRoot.path
                let workerLogsDir = TvboxEmbeddedHost.shared.workerLogsDir.path
                try? fm.createDirectory(atPath: workerLogsDir, withIntermediateDirectories: true)
                let cdsDir = (storageRoot as NSString).appendingPathComponent("cds")
                try? fm.createDirectory(atPath: cdsDir, withIntermediateDirectories: true)
                let archivePath = (cdsDir as NSString).appendingPathComponent("hotspot21-\(heapMB)m.jsa")

                let hostJarPath = (resPath as NSString).appendingPathComponent("JavaHost/host.jar")
                let libJvmPath = (resPath as NSString).appendingPathComponent("HotSpot21/lib/server/libjvm.dylib")
                if let archiveAttrs = try? fm.attributesOfItem(atPath: archivePath),
                   let archiveSize = (archiveAttrs[.size] as? NSNumber)?.int64Value,
                   archiveSize > 1024 * 1024,
                   let archiveMtime = archiveAttrs[.modificationDate] as? Date {
                    let jarMtime = (try? fm.attributesOfItem(atPath: hostJarPath)[.modificationDate] as? Date) ?? .distantPast
                    let jvmMtime = (try? fm.attributesOfItem(atPath: libJvmPath)[.modificationDate] as? Date) ?? .distantPast
                    if archiveMtime >= jarMtime && archiveMtime >= jvmMtime {
                        return
                    }
                }

                let workerDylib = (resPath as NSString).appendingPathComponent("HotSpot21/libTvboxJITWorker.dylib")
                guard fm.fileExists(atPath: workerDylib) else { return }

                let ipcDir = self.prepareIPCDirectory()
                let nonce = String(UUID().uuidString.prefix(8))
                let abortPath = (ipcDir as NSString).appendingPathComponent("cds_abort_\(nonce).flag")
                let statusPath = (ipcDir as NSString).appendingPathComponent("cds_hs_status_\(nonce).log")

                let cfg: [String: Any] = [
                    "resourcePath": resPath,
                    "storageRoot": storageRoot,
                    "cacheDir": workerLogsDir,
                    "archivePath": archivePath,
                    "statusFilePath": statusPath
                ]
                guard let cfgData = try? JSONSerialization.data(withJSONObject: cfg),
                      let cfgJSON = String(data: cfgData, encoding: .utf8) else { return }

                self.lock.lock()
                self._isDumpingCDS = true
                self.lock.unlock()

                TvboxEmbeddedHost.shared.appendDiagnosticLog("📦 [CDS] 正在后台生成 HotSpot 21 AppCDS 归档：\(URL(fileURLWithPath: archivePath).lastPathComponent)")
                let pluginRoot = (resPath as NSString).deletingLastPathComponent
                let pid = self.hostSpawnWorker(
                    dylibPath: workerDylib,
                    entrySymbol: "GnoixTvboxHotSpotDumpCDSMain",
                    configJSON: cfgJSON,
                    bookmarkPaths: [ipcDir, pluginRoot, resPath, storageRoot, workerLogsDir],
                    enableJIT: true,
                    jitAbortPath: abortPath
                )
                guard pid > 0 else {
                    self.lock.lock()
                    self._isDumpingCDS = false
                    self.lock.unlock()
                    TvboxEmbeddedHost.shared.appendDiagnosticLog("⚠️ [CDS] 拉起 HotSpot 21 CDS 生成子进程失败")
                    return
                }

                self.lifecycleQueue.async {
                    defer {
                        self.lock.lock()
                        self._isDumpingCDS = false
                        self.lock.unlock()
                    }
                    let deadline = Date().timeIntervalSince1970 + 45.0
                    while Date().timeIntervalSince1970 < deadline {
                        if !self.hostIsWorkerAlive(pid) {
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.5)
                    }
                    if self.hostIsWorkerAlive(pid) {
                        self.hostTerminateWorker(pid)
                    }
                    if let attrs = try? fm.attributesOfItem(atPath: archivePath),
                       let size = (attrs[.size] as? NSNumber)?.int64Value,
                       size > 1024 * 1024 {
                        let mb = Double(size) / (1024.0 * 1024.0)
                        TvboxEmbeddedHost.shared.appendDiagnosticLog(String(format: "✅ [CDS] HotSpot 21 共享归档生成完成（%.1f MB，下次重启引擎生效）", mb))
                    } else {
                        let lines = self.readStatusLines(from: statusPath)
                        self.dumpStatusTraceToDiagnosticLog(lines, prefix: "⚠️ [CDS] HotSpot 21 共享归档未生成")
                    }
                }
            }
        }
    }

    /// Zero 模式下借用短命 LiveProcess 后台一次性生成 AppCDS .jsa 归档，不阻塞宿主、不影响当前播放。
    private func scheduleZeroCDSDumpIfNeeded() {
        guard isHostWorkerSupported else { return }
        lock.lock()
        if _cdsDumpScheduled {
            lock.unlock()
            return
        }
        _cdsDumpScheduled = true
        lock.unlock()

        let fm = FileManager.default
        let resPath = TvboxEmbeddedHost.shared.resourcePath
        let storageRoot = TvboxEmbeddedHost.shared.storageRoot.path
        let workerLogsDir = TvboxEmbeddedHost.shared.workerLogsDir.path
        try? fm.createDirectory(atPath: workerLogsDir, withIntermediateDirectories: true)
        let ver = TvboxEmbeddedHost.shared.runtimeVersion
        let heapMB = TvboxEmbeddedHost.shared.heapLimitMB
        let cdsDir = (storageRoot as NSString).appendingPathComponent("cds")
        try? fm.createDirectory(atPath: cdsDir, withIntermediateDirectories: true)
        let archivePath = (cdsDir as NSString).appendingPathComponent("zero-\(ver)-\(heapMB)m.jsa")

        if let attrs = try? fm.attributesOfItem(atPath: archivePath),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 1024 * 1024 {
            return
        }

        lifecycleQueue.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self, self.activeMode == .zeroFallback else { return }
            let mainBinary = Bundle(for: TvboxWorkerCoordinator.self).executablePath ?? ""
            guard !mainBinary.isEmpty, fm.fileExists(atPath: mainBinary) else { return }

            let ipcDir = self.prepareIPCDirectory()
            let nonce = String(UUID().uuidString.prefix(8))
            let statusPath = (ipcDir as NSString).appendingPathComponent("cds_status_\(nonce).log")

            let cfg: [String: Any] = [
                "resourcePath": resPath,
                "storageRoot": storageRoot,
                "cacheDir": workerLogsDir,
                "archivePath": archivePath,
                "statusFilePath": statusPath
            ]
            guard let cfgData = try? JSONSerialization.data(withJSONObject: cfg),
                  let cfgJSON = String(data: cfgData, encoding: .utf8) else { return }

            TvboxEmbeddedHost.shared.appendDiagnosticLog("📦 [CDS] 正在后台通过短命子进程生成 Zero AppCDS 归档：\(URL(fileURLWithPath: archivePath).lastPathComponent)")
            let pluginRoot = (resPath as NSString).deletingLastPathComponent
            let _ = self.hostSpawnWorker(
                dylibPath: mainBinary,
                entrySymbol: "GnoixTvboxZeroDumpCDSMain",
                configJSON: cfgJSON,
                bookmarkPaths: [ipcDir, pluginRoot, resPath, storageRoot, workerLogsDir],
                enableJIT: false,
                jitAbortPath: nil
            )
        }
    }

    private func saveHostDefaults(baseURL: String) {
        UserDefaults.standard.set(baseURL, forKey: Self.localAPIBaseURLKey)
        UserDefaults.standard.set(workerAuthToken, forKey: Self.localAPITokenKey)
    }

    // MARK: - 远程 Worker 指标与健康查询

    public func fetchRemoteHealth(completion: @escaping ([String: Any]?) -> Void) {
        let port = activeWorkerPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil)
                return
            }
            completion(obj)
        }.resume()
    }

    public func fetchRemoteMetrics(completion: @escaping ([TvboxSourceMetric]) -> Void) {
        let port = activeWorkerPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/metrics") else {
            completion([])
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        req.setValue("Bearer \(workerAuthToken)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dict = obj["sources"] as? [String: [String: Any]] else {
                completion([])
                return
            }
            var list: [TvboxSourceMetric] = []
            for (k, v) in dict {
                list.append(TvboxSourceMetric(
                    key: k,
                    success: (v["success"] as? NSNumber)?.intValue ?? 0,
                    failure: (v["failure"] as? NSNumber)?.intValue ?? 0,
                    totalLatency: (v["totalLatency"] as? NSNumber)?.doubleValue ?? 0,
                    lastLatency: (v["lastLatency"] as? NSNumber)?.doubleValue ?? 0,
                    lastError: (v["lastError"] as? String) ?? "",
                    lastSeen: (v["lastSeen"] as? NSNumber)?.intValue ?? 0
                ))
            }
            list.sort { $0.lastSeen == $1.lastSeen ? $0.key < $1.key : $0.lastSeen > $1.lastSeen }
            completion(list)
        }.resume()
    }

    public func resetRemoteMetrics(completion: (() -> Void)? = nil) {
        let port = activeWorkerPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/metrics/reset") else {
            completion?()
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        req.setValue("Bearer \(workerAuthToken)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: req) { _, _, _ in
            completion?()
        }.resume()
    }

    public func triggerRemoteWarm(completion: ((Bool) -> Void)? = nil) {
        let port = activeWorkerPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/warm") else {
            completion?(false)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        req.setValue("Bearer \(workerAuthToken)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion?(false)
                return
            }
            completion?((obj["warming"] as? Bool) ?? false)
        }.resume()
    }

    public func triggerRemoteTrim(completion: ((Bool) -> Void)? = nil) {
        let port = activeWorkerPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/trim") else {
            completion?(false)
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        req.setValue("Bearer \(workerAuthToken)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            completion?(ok)
        }.resume()
    }
}
