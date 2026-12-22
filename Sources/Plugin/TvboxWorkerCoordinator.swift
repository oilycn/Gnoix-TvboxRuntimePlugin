//
//  TvboxWorkerCoordinator.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  协调宿主内 Zero (免 JIT) 与独立 LiveProcess 子进程 HotSpot 21 (真 JIT) 双引擎生命周期：
//  - 新宿主且配对文件就绪：优先拉起 LiveProcess HotSpot 21 JIT Worker（支持非 TXM 与 iOS 26 TXM）
//  - 旧宿主 / 未配置配对文件 / VPN 未开 / JIT 失败：自动无缝回退宿主内 OpenJDK Zero + AppCDS
//  - Zero 模式下若 Zero AppCDS 归档尚不存在，空闲时借用短命 LiveProcess 后台生成以加速后续冷启动
//

import Foundation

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

    private let lock = NSLock()
    private let lifecycleQueue = DispatchQueue(label: "tvbox.worker.coordinator", qos: .userInitiated)

    private var _activeMode: TvboxActiveEngineMode = .starting
    private var _activeWorkerPID: Int32 = 0
    private var _fallbackReason: String = ""
    private var _cdsDumpScheduled = false
    private let workerAuthToken: String = TvboxLoopbackHTTPServer.shared.authToken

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

    public var fallbackReason: String {
        lock.lock()
        defer { lock.unlock() }
        return _fallbackReason
    }

    public var currentBaseURLString: String? {
        lock.lock()
        let mode = _activeMode
        let pid = _activeWorkerPID
        lock.unlock()
        if mode == .hotspotJIT && pid > 0 {
            return "http://127.0.0.1:\(Self.preferredPort)"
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

    // MARK: - 启动与自愈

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
        lock.lock()
        let curMode = _activeMode
        let curPID = _activeWorkerPID
        lock.unlock()

        if !forceRestart {
            if curMode == .hotspotJIT && curPID > 0 && hostIsWorkerAlive(curPID) && probeJITHealth(timeout: 0.6) {
                return "http://127.0.0.1:\(Self.preferredPort)"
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
        let storageRoot = TvboxEmbeddedHost.shared.storageRoot.path
        let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first?.path ?? NSTemporaryDirectory()
        let workerDylib = (resPath as NSString).appendingPathComponent("HotSpot21/libTvboxJITWorker.dylib")
        let abortPath = (storageRoot as NSString).appendingPathComponent("worker_jit_abort.flag")
        try? fm.removeItem(atPath: abortPath)

        let config: [String: Any] = [
            "resourcePath": resPath,
            "storageRoot": storageRoot,
            "cacheDir": cacheDir,
            "port": Int(Self.preferredPort),
            "authToken": workerAuthToken
        ]
        guard let cfgData = try? JSONSerialization.data(withJSONObject: config),
              let cfgJSON = String(data: cfgData, encoding: .utf8) else {
            return "构造 JIT Worker 配置 JSON 失败"
        }

        let pluginRoot = (resPath as NSString).deletingLastPathComponent
        let bookmarks = [pluginRoot, resPath, storageRoot, cacheDir]

        TvboxEmbeddedHost.shared.appendDiagnosticLog("🚀 正在拉起独立 LiveProcess HotSpot 21 真 JIT Worker...")
        let pid = hostSpawnWorker(
            dylibPath: workerDylib,
            entrySymbol: "GnoixHeadlessWorkerMain",
            configJSON: cfgJSON,
            bookmarkPaths: bookmarks,
            enableJIT: true,
            jitAbortPath: abortPath
        )
        guard pid > 0 else {
            return "拉起 LiveProcess 子进程失败"
        }

        // 最多等待 18 秒：含端内 JIT 挂载 (1-5s) + HotSpot 21 启动与 TXM 祝福 (1-4s)
        let deadline = Date().timeIntervalSince1970 + 18.0
        while Date().timeIntervalSince1970 < deadline {
            if let abortText = try? String(contentsOfFile: abortPath, encoding: .utf8) {
                let reason = abortText.trimmingCharacters(in: .whitespacesAndNewlines)
                hostTerminateWorker(pid)
                try? fm.removeItem(atPath: abortPath)
                if !reason.isEmpty && reason != "1" {
                    return "端内 JIT 挂载失败：\(reason)"
                }
                return "端内 JIT 挂载失败（请确认回环 VPN 已连接）"
            }
            if !hostIsWorkerAlive(pid) {
                return "JIT Worker 子进程意外退出"
            }
            if probeJITHealth(timeout: 0.6) {
                let url = "http://127.0.0.1:\(Self.preferredPort)"
                lock.lock()
                _activeWorkerPID = pid
                _activeMode = .hotspotJIT
                _fallbackReason = ""
                lock.unlock()
                saveHostDefaults(baseURL: url)
                TvboxEmbeddedHost.shared.appendDiagnosticLog("✅ HotSpot 21 真 JIT Worker 已接管 \(url) (pid=\(pid))")
                return nil
            }
            Thread.sleep(forTimeInterval: 0.35)
        }

        hostTerminateWorker(pid)
        return "等待 JIT Worker 就绪超时（请检查回环 VPN 状态）"
    }

    private func probeJITHealth(timeout: TimeInterval) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(Self.preferredPort)/health") else { return false }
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
        let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first?.path ?? NSTemporaryDirectory()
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

            let cfg: [String: Any] = [
                "resourcePath": resPath,
                "storageRoot": storageRoot,
                "cacheDir": cacheDir,
                "archivePath": archivePath
            ]
            guard let cfgData = try? JSONSerialization.data(withJSONObject: cfg),
                  let cfgJSON = String(data: cfgData, encoding: .utf8) else { return }

            TvboxEmbeddedHost.shared.appendDiagnosticLog("📦 [CDS] 正在后台通过短命子进程生成 Zero AppCDS 归档：\(URL(fileURLWithPath: archivePath).lastPathComponent)")
            let pluginRoot = (resPath as NSString).deletingLastPathComponent
            let _ = self.hostSpawnWorker(
                dylibPath: mainBinary,
                entrySymbol: "GnoixTvboxZeroDumpCDSMain",
                configJSON: cfgJSON,
                bookmarkPaths: [pluginRoot, resPath, storageRoot, cacheDir],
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
        guard let url = URL(string: "http://127.0.0.1:\(Self.preferredPort)/health") else {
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
        guard let url = URL(string: "http://127.0.0.1:\(Self.preferredPort)/metrics") else {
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
}
