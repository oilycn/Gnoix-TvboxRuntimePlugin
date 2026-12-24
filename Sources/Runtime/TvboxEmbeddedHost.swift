//
//  TvboxEmbeddedHost.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  封装内嵌 OpenJDK Zero 运行时的 8MB 大栈工作池、JAR 缓存、响应合并与按源统计。
//

import CryptoKit
import Foundation

// MARK: - 原生 C 桥接符号

@_silgen_name("TVAppleRuntimeRequest")
private func nativeRuntimeRequest(_ resourcePath: UnsafePointer<CChar>, _ requestJSON: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?

@_silgen_name("TVAppleRuntimeEnsureStarted")
private func nativeRuntimeEnsureStarted(_ resourcePath: UnsafePointer<CChar>) -> Bool

@_silgen_name("TVAppleRuntimeTrimIfStarted")
private func nativeRuntimeTrimIfStarted(_ resourcePath: UnsafePointer<CChar>)

@_silgen_name("TVAppleRuntimeIsStarted")
private func nativeRuntimeIsStarted() -> Bool

@_silgen_name("TVAppleRuntimeHasFailed")
private func nativeRuntimeHasFailed() -> Bool

@_silgen_name("TVAppleRuntimeHeapLimitMB")
private func nativeRuntimeHeapLimitMB() -> UInt64

@_silgen_name("TVAppleRuntimeCopyLastError")
private func nativeRuntimeCopyLastError() -> UnsafeMutablePointer<CChar>?

@_silgen_name("TVAppleRuntimeCopyLogPath")
private func nativeRuntimeCopyLogPath() -> UnsafeMutablePointer<CChar>?

@_silgen_name("TVAppleRuntimeCopyJavaLogPath")
private func nativeRuntimeCopyJavaLogPath() -> UnsafeMutablePointer<CChar>?

@_silgen_name("TVAppleRuntimeAppendLog")
private func nativeRuntimeAppendLog(_ message: UnsafePointer<CChar>)

@_silgen_name("TVAppleRuntimeIsCDSActive")
private func nativeRuntimeIsCDSActive() -> Bool

@_silgen_name("TVAppleRuntimeEngineMode")
private func nativeRuntimeEngineMode() -> UnsafePointer<CChar>

@_silgen_name("TVAppleRuntimeVMName")
private func nativeRuntimeVMName() -> UnsafePointer<CChar>

// MARK: - 统计与快照模型

public struct TvboxQueueStats: Sendable {
    public var active: Int
    public var waiting: Int
    public var completed: Int
    public var failed: Int
}

public struct TvboxSourceMetric: Codable, Identifiable, Sendable {
    public var id: String { key }
    public var key: String
    public var success: Int
    public var failure: Int
    public var totalLatency: Double
    public var lastLatency: Double
    public var lastError: String
    public var lastSeen: Int

    public var avgLatency: Double {
        let denom = max(1, success)
        return (totalLatency / Double(denom) * 100).rounded() / 100
    }

    enum CodingKeys: String, CodingKey {
        case key, success, failure, totalLatency, lastLatency, lastError, lastSeen
    }

    public init(key: String, success: Int = 0, failure: Int = 0, totalLatency: Double = 0, lastLatency: Double = 0, lastError: String = "", lastSeen: Int = 0) {
        self.key = key
        self.success = success
        self.failure = failure
        self.totalLatency = totalLatency
        self.lastLatency = lastLatency
        self.lastError = lastError
        self.lastSeen = lastSeen
    }
}

public struct TvboxRuntimeSnapshot: Sendable {
    public let isAvailable: Bool
    public let runtimeVersion: String
    public let resourcePath: String
    public let jvmStarted: Bool
    public let jvmFailed: Bool
    public let heapLimitMB: UInt64
    public let lastError: String
    public let logPath: String
    public let queue: TvboxQueueStats
    public let cacheBytes: Int64
    public let warming: Bool
    public let maxConcurrency: Int
    public let metrics: [TvboxSourceMetric]
}

// MARK: - 大栈 JNI 调用器（必须 >= 8MB 栈，绝不能在 GCD 默认 512KB 线程上调用）

final class TvboxLargeStackRunner {
    private static let stackSize = 8 * 1024 * 1024

    static func run<T>(name: String, work: @escaping () -> T) -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var output: T!
        let thread = Thread {
            output = work()
            semaphore.signal()
        }
        thread.name = name
        thread.stackSize = stackSize
        thread.qualityOfService = .userInitiated
        thread.start()
        semaphore.wait()
        return output
    }

    static func runAsync(name: String, work: @escaping () -> Void) {
        let thread = Thread {
            work()
        }
        thread.name = name
        thread.stackSize = stackSize
        thread.qualityOfService = .utility
        thread.start()
    }
}

// MARK: - 核心运行时管理器

public final class TvboxEmbeddedHost: @unchecked Sendable {
    public static let shared = TvboxEmbeddedHost()
    public static let serviceVersion: String = {
        if let version = Bundle(for: TvboxEmbeddedHost.self).infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "1.2.5"
    }()

    private static let autoPrewarmDefaultsKey = "TvboxRuntime.AutoPrewarmJVM"
    private var workerAutoPrewarmOverride: Bool?

    /// Worker 子进程同步宿主侧预热开关（不共享 UserDefaults）。
    public func configureWorkerPrewarm(enabled: Bool) {
        stateLock.lock()
        workerAutoPrewarmOverride = enabled
        stateLock.unlock()
    }

    /// Worker 子进程同步宿主侧并发上限（不共享 UserDefaults）；必须在 HTTP 服务启动前调用。
    public func configureWorkerConcurrency(_ value: Int) {
        let clamped = max(1, min(12, value))
        stateLock.lock()
        maxConcurrency = clamped
        stateLock.unlock()
        concurrencySemaphore = DispatchSemaphore(value: clamped)
    }

    /// 启动插件后是否在后台静默预热 JVM 与本地已缓存 JAR 的热点源（默认开启）。
    public var autoPrewarmEnabled: Bool {
        get {
            stateLock.lock()
            let overrideVal = workerAutoPrewarmOverride
            stateLock.unlock()
            if let overrideVal {
                return overrideVal
            }
            if UserDefaults.standard.object(forKey: Self.autoPrewarmDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.autoPrewarmDefaultsKey)
        }
        set {
            stateLock.lock()
            workerAutoPrewarmOverride = nil
            stateLock.unlock()
            UserDefaults.standard.set(newValue, forKey: Self.autoPrewarmDefaultsKey)
        }
    }

    /// 搜索类请求以网络等待为主（HotSpot 已启用真 JIT），默认并发上限提高到 8，接近 TVBox 的多源并发；
    /// 可通过 UserDefaults / Worker 配置覆盖（范围 1...12）。
    public private(set) var maxConcurrency: Int = {
        let saved = UserDefaults.standard.integer(forKey: "TvboxRuntime.MaxConcurrency")
        if saved >= 1 && saved <= 12 { return saved }
        return 8
    }()

    private static let maxJarBytes = 64 * 1024 * 1024
    private static let responseCacheLimit = 256

    private let stateLock = NSLock()
    private let jarLock = NSLock()
    private let cacheLock = NSLock()
    private let warmLock = NSLock()
    private var concurrencySemaphore: DispatchSemaphore

    private var queueStats = TvboxQueueStats(active: 0, waiting: 0, completed: 0, failed: 0)
    /// 客户端主动取消的请求 ID（值记录取消时间，便于定期清理），供 /cancel 立即释放 JVM 请求槽位。
    private var cancelledRequests: [String: TimeInterval] = [:]
    private static let cancelledRequestRetention: TimeInterval = 120
    private var detailIDs: [String: String] = [:]
    private var loadedAPIs: Set<String> = []
    private var apiLatencyEMA: [String: Double] = [:]
    private var metrics: [String: TvboxSourceMetric] = [:]
    private var lastMetricsSave: TimeInterval = 0
    private var lastSourceSave: TimeInterval = 0
    private var isWarming = false
    private var isPrewarming = false
    private var convertedAheadJars: Set<String> = []
    private var runtimeGenerations: [String: Int] = [:]
    private var activePhase: String = "idle"
    private var activeSourceKey: String = ""
    private var activeSiteDirPath: String = ""
    private var activeStartedAt: TimeInterval = 0

    private struct CachedEntry {
        let expiresAt: TimeInterval
        let status: Int
        let body: Data
    }

    private final class InflightWaiter {
        let semaphore = DispatchSemaphore(value: 0)
    }

    private var responseCache: [String: CachedEntry] = [:]
    private var inflightWaiters: [String: [InflightWaiter]] = [:]

    private let urlSession: URLSession

    public private(set) var resourcePath: String
    public private(set) var storageRoot: URL
    public private(set) var workerLogsDir: URL
    private var jarsDir: URL
    private var runtimesDir: URL
    private var sitesDir: URL
    private var extCacheDir: URL
    private var metricsFile: URL
    private var sourcesFile: URL

    /// Worker 子进程注入宿主共享的插件资源与存储目录（须在启动 HTTP 服务前调用）。
    public func configure(resourcePath: String, storageRoot: URL) {
        let fm = FileManager.default
        stateLock.lock()
        self.resourcePath = resourcePath
        self.storageRoot = storageRoot
        self.workerLogsDir = storageRoot.appendingPathComponent("logs", isDirectory: true)
        self.jarsDir = storageRoot.appendingPathComponent("jars", isDirectory: true)
        self.runtimesDir = storageRoot.appendingPathComponent("runtimes", isDirectory: true)
        self.sitesDir = storageRoot.appendingPathComponent("sites", isDirectory: true)
        self.extCacheDir = storageRoot.appendingPathComponent("ext-cache", isDirectory: true)
        self.metricsFile = storageRoot.appendingPathComponent("metrics.json")
        self.sourcesFile = storageRoot.appendingPathComponent("last_sources.json")
        stateLock.unlock()

        for dir in [storageRoot, workerLogsDir, jarsDir, runtimesDir, sitesDir, extCacheDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        loadMetrics()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.pruneLogsIfNeeded()
        }
    }

    /// 在 8MB 大栈线程同步完成 JVM 启动（供 HotSpot 21 JIT Worker 在对外暴露 /health 前调用）。
    public func ensureJVMStartedSync() -> Bool {
        guard isAvailable, !jvmFailed else { return false }
        if jvmStarted { return true }
        let res = resourcePath
        return TvboxLargeStackRunner.run(name: "tvbox-jvm-boot") {
            res.withCString { nativeRuntimeEnsureStarted($0) }
        }
    }

    private init() {
        let initialConcurrency = maxConcurrency
        self.concurrencySemaphore = DispatchSemaphore(value: initialConcurrency)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 120
        self.urlSession = URLSession(configuration: config)

        let bundle = Bundle(for: TvboxEmbeddedHost.self)
        self.resourcePath = bundle.resourcePath ?? Bundle.main.resourcePath ?? ""

        let fm = FileManager.default
        let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first
        let appSupportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        // 放在宿主 Documents 根目录下的隐藏点目录：既受 LiveProcess 安全作用域书签 100% 读写覆盖，又在插件覆盖升级时保留缓存。
        let root: URL
        if let docsDir {
            root = docsDir.appendingPathComponent(".GnoixTvboxRuntime", isDirectory: true)
        } else {
            let baseDir = appSupportDir
                ?? fm.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            root = baseDir.appendingPathComponent("GnoixTvboxRuntime", isDirectory: true)
        }
        self.storageRoot = root
        self.workerLogsDir = root.appendingPathComponent("logs", isDirectory: true)
        self.jarsDir = root.appendingPathComponent("jars", isDirectory: true)
        self.runtimesDir = root.appendingPathComponent("runtimes", isDirectory: true)
        self.sitesDir = root.appendingPathComponent("sites", isDirectory: true)
        self.extCacheDir = root.appendingPathComponent("ext-cache", isDirectory: true)
        self.metricsFile = root.appendingPathComponent("metrics.json")
        self.sourcesFile = root.appendingPathComponent("last_sources.json")

        for dir in [root, workerLogsDir, jarsDir, runtimesDir, sitesDir, extCacheDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableRoot = root
        try? mutableRoot.setResourceValues(resourceValues)

        Self.migrateLegacyStorageIfNeeded(to: root)

        loadMetrics()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.pruneLogsIfNeeded()
        }
    }

    private static func migrateLegacyStorageIfNeeded(to newRoot: URL) {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return
        }
        let legacyRoot = appSupport.appendingPathComponent("GnoixTvboxRuntime", isDirectory: true)
        let stdLegacy = (legacyRoot.path as NSString).standardizingPath
        let stdNew = (newRoot.path as NSString).standardizingPath
        guard stdLegacy != stdNew, fm.fileExists(atPath: legacyRoot.path) else {
            return
        }
        let items = ["jars", "runtimes", "sites", "cds", "metrics.json", "last_sources.json"]
        for name in items {
            let src = legacyRoot.appendingPathComponent(name)
            let dst = newRoot.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else {
                continue
            }
            do {
                try fm.moveItem(at: src, to: dst)
            } catch {
                try? fm.copyItem(at: src, to: dst)
            }
        }
    }

    // MARK: - 状态查询

    public var hasPythonRuntime: Bool { TvboxPythonHost.shared.isAvailable }
    public var hasNodeRuntime: Bool { TvboxNodeHost.shared.isAvailable }
    public var hasJSRuntime: Bool { TvboxScriptHost.shared.isAvailable }

    public var isAvailable: Bool {
        let fm = FileManager.default
        let hostJar = (resourcePath as NSString).appendingPathComponent("JavaHost/host.jar")
        let bindingsJar = (resourcePath as NSString).appendingPathComponent("JavaHost/apple-bindings.jar")
        let modulesFile = (resourcePath as NSString).appendingPathComponent("lib/lib/modules")
        return fm.fileExists(atPath: hostJar)
            && fm.fileExists(atPath: bindingsJar)
            && fm.fileExists(atPath: modulesFile)
    }

    public var runtimeVersion: String {
        let path = (resourcePath as NSString).appendingPathComponent("runtime-version")
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "未知" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知" : trimmed
    }

    public var jvmStarted: Bool { nativeRuntimeIsStarted() }
    public var jvmFailed: Bool { nativeRuntimeHasFailed() }
    public var heapLimitMB: UInt64 { nativeRuntimeHeapLimitMB() }
    public var cdsActive: Bool { nativeRuntimeIsCDSActive() }
    public var engineMode: String { String(cString: nativeRuntimeEngineMode()) }
    public var vmName: String { String(cString: nativeRuntimeVMName()) }

    public var lastError: String {
        guard let ptr = nativeRuntimeCopyLastError() else { return "" }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    public var logPath: String {
        guard let ptr = nativeRuntimeCopyLogPath() else { return "" }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    public var javaLogPath: String {
        guard let ptr = nativeRuntimeCopyJavaLogPath() else { return "" }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    private func log(_ message: String) {
        message.withCString { nativeRuntimeAppendLog($0) }
    }

    internal func appendDiagnosticLog(_ message: String) {
        log(message)
    }

    private var workerRuntimeLogPath: String {
        workerLogsDir.appendingPathComponent("tvbox-runtime.log").path
    }

    private var workerJavaLogPath: String {
        workerLogsDir.appendingPathComponent("tvbox-java.log").path
    }

    private var legacyWorkerFallbackLogPath: String {
        storageRoot.appendingPathComponent("tvbox-worker.log").path
    }

    private var workerFallbackSubdirLogPath: String {
        workerLogsDir.appendingPathComponent("tvbox-worker.log").path
    }

    public func readRecentLog(maxBytes: Int = 64 * 1024) -> String {
        var sections: [String] = []
        let hostPath = logPath
        let stdHost = (hostPath as NSString).standardizingPath

        if let hostContent = Self.readTailIfNonEmpty(path: hostPath, maxBytes: maxBytes) {
            sections.append("--- 宿主协调日志 ---\n\(hostContent)")
        }

        let workerPath = workerRuntimeLogPath
        if (workerPath as NSString).standardizingPath != stdHost,
           let workerContent = Self.readTailIfNonEmpty(path: workerPath, maxBytes: maxBytes) {
            sections.append("--- JIT Worker 运行日志 ---\n\(workerContent)")
        }

        let workerFbPath = workerFallbackSubdirLogPath
        if (workerFbPath as NSString).standardizingPath != stdHost,
           let workerFbContent = Self.readTailIfNonEmpty(path: workerFbPath, maxBytes: maxBytes) {
            sections.append("--- JIT Worker 回退日志 ---\n\(workerFbContent)")
        }

        let legacyFbPath = legacyWorkerFallbackLogPath
        if let legacyFbContent = Self.readTailIfNonEmpty(path: legacyFbPath, maxBytes: maxBytes) {
            sections.append("--- Worker 遗留日志 ---\n\(legacyFbContent)")
        }

        if let fatalSummary = readLatestHotSpotFatalHeader(maxBytes: 4 * 1024) {
            sections.append(fatalSummary)
        }

        if sections.isEmpty {
            return "暂无原生运行时日志。"
        }
        return sections.joined(separator: "\n\n")
    }

    public func readRecentJavaLog(maxBytes: Int = 64 * 1024) -> String {
        var sections: [String] = []
        let workerJava = workerJavaLogPath
        let hostJava = javaLogPath
        let stdWorkerJava = (workerJava as NSString).standardizingPath
        let stdHostJava = (hostJava as NSString).standardizingPath

        let workerContent = Self.readTailIfNonEmpty(path: workerJava, maxBytes: maxBytes)
        let hostContent = (stdHostJava != stdWorkerJava) ? Self.readTailIfNonEmpty(path: hostJava, maxBytes: maxBytes) : nil

        if let workerContent, let hostContent {
            sections.append("--- JIT Worker Java 输出 ---\n\(workerContent)")
            sections.append("--- 宿主 Zero Java 输出 ---\n\(hostContent)")
            return sections.joined(separator: "\n\n")
        }
        if let workerContent {
            return workerContent
        }
        if let hostContent {
            return hostContent
        }
        return "暂无 Java 输出日志（JVM 尚未启动或未产生输出）。"
    }

    private func readLatestHotSpotFatalHeader(maxBytes: Int) -> String? {
        let fm = FileManager.default
        let dirs = deduplicatedPaths([
            workerLogsDir.path,
            logPath.isEmpty ? "" : (logPath as NSString).deletingLastPathComponent
        ])
        var latestPath: String?
        var latestDate: Date = .distantPast
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items where name.hasPrefix("tvbox-hotspot-fatal-") && name.hasSuffix(".log") {
                let full = (dir as NSString).appendingPathComponent(name)
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let mtime = attrs[.modificationDate] as? Date,
                   mtime > latestDate {
                    latestDate = mtime
                    latestPath = full
                }
            }
        }
        guard let latestPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: latestPath)),
              !data.isEmpty else {
            return nil
        }
        let slice = data.count > maxBytes ? data.prefix(maxBytes) : data[...]
        let text = String(decoding: slice, as: UTF8.self)
        let name = (latestPath as NSString).lastPathComponent
        return "--- 最新 HotSpot 崩溃头摘要（\(name)）---\n\(text)"
    }

    private func deduplicatedPaths(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for path in raw where !path.isEmpty {
            let std = (path as NSString).standardizingPath
            if seen.insert(std).inserted {
                result.append(path)
            }
        }
        return result
    }

    private static func readTailIfNonEmpty(path: String, maxBytes: Int) -> String? {
        guard !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty else {
            return nil
        }
        let slice = data.count > maxBytes ? data.suffix(maxBytes) : data[...]
        let text = String(decoding: slice, as: UTF8.self)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private static func readTail(path: String, maxBytes: Int, emptyText: String) -> String {
        readTailIfNonEmpty(path: path, maxBytes: maxBytes) ?? emptyText
    }

    private static let maxLogFileBytes: Int64 = 512 * 1024
    private static let keepLogTailBytes: Int = 256 * 1024

    /// 自动裁剪超限日志并清理过期历史归档、崩溃日志和临时导出文件。
    public func pruneLogsIfNeeded() {
        let fm = FileManager.default
        let logFiles = deduplicatedPaths([
            logPath,
            javaLogPath,
            workerRuntimeLogPath,
            workerJavaLogPath,
            workerFallbackSubdirLogPath,
            legacyWorkerFallbackLogPath
        ])
        for path in logFiles {
            trimLogFile(at: path, maxBytes: Self.maxLogFileBytes, keepBytes: Self.keepLogTailBytes)
        }

        let logDirs = deduplicatedPaths([
            logPath.isEmpty ? "" : (logPath as NSString).deletingLastPathComponent,
            workerLogsDir.path
        ])
        let fatalCutoff = Date().addingTimeInterval(-24 * 3600)
        for dir in logDirs {
            for obsolete in ["tvbox-runtime.previous.log", "tvbox-java.previous.log"] {
                try? fm.removeItem(atPath: (dir as NSString).appendingPathComponent(obsolete))
            }
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                for name in items where name.hasPrefix("tvbox-embedded-jvm-fatal-") || name.hasPrefix("tvbox-hotspot-fatal-") {
                    let full = (dir as NSString).appendingPathComponent(name)
                    if let attrs = try? fm.attributesOfItem(atPath: full),
                       let mtime = attrs[.modificationDate] as? Date,
                       mtime < fatalCutoff {
                        try? fm.removeItem(atPath: full)
                    }
                }
            }
        }

        let tmpDir = fm.temporaryDirectory.path
        if let items = try? fm.contentsOfDirectory(atPath: tmpDir) {
            let tmpCutoff = Date().addingTimeInterval(-3600)
            for name in items where (name.hasPrefix("TvboxRuntime_Logs_") || name.hasPrefix("YingHe_Logs_")) && name.hasSuffix(".txt") {
                let full = (tmpDir as NSString).appendingPathComponent(name)
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let mtime = attrs[.modificationDate] as? Date,
                   mtime < tmpCutoff {
                    try? fm.removeItem(atPath: full)
                }
            }
        }
    }

    public func clearLogs() {
        let fm = FileManager.default
        let logFiles = deduplicatedPaths([
            logPath,
            javaLogPath,
            workerRuntimeLogPath,
            workerJavaLogPath,
            workerFallbackSubdirLogPath,
            legacyWorkerFallbackLogPath
        ])
        for path in logFiles {
            if fm.fileExists(atPath: path) {
                try? Data().write(to: URL(fileURLWithPath: path), options: .atomic)
            }
        }
        let logDirs = deduplicatedPaths([
            logPath.isEmpty ? "" : (logPath as NSString).deletingLastPathComponent,
            workerLogsDir.path
        ])
        for dir in logDirs {
            for obsolete in ["tvbox-runtime.previous.log", "tvbox-java.previous.log"] {
                try? fm.removeItem(atPath: (dir as NSString).appendingPathComponent(obsolete))
            }
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                for name in items where name.hasPrefix("tvbox-embedded-jvm-fatal-") || name.hasPrefix("tvbox-hotspot-fatal-") {
                    try? fm.removeItem(atPath: (dir as NSString).appendingPathComponent(name))
                }
            }
        }
    }

    private func trimLogFile(at path: String, maxBytes: Int64, keepBytes: Int) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize > maxBytes,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              data.count > keepBytes else {
            return
        }
        var tail = data.suffix(keepBytes)
        if let newlineIndex = tail.firstIndex(of: 0x0A), newlineIndex < tail.endIndex {
            let next = tail.index(after: newlineIndex)
            if next < tail.endIndex {
                tail = tail[next...]
            }
        }
        try? Data(tail).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// 导出包含概览、按源统计、原生/请求日志与 Java 输出日志的临时 `.txt` 文件，供系统分享。
    public func exportDiagnosticLogURL(
        activeEngineDescription: String? = nil,
        workerPID: Int32? = nil,
        remoteHealth: [String: Any]? = nil,
        remoteMetrics: [TvboxSourceMetric]? = nil
    ) -> URL? {
        pruneLogsIfNeeded()
        let snap = snapshot()
        let timestamp = Int(Date().timeIntervalSince1970)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("YingHe_Logs_\(timestamp).txt")

        let detail = remoteHealth?["javaDetail"] as? [String: Any]
        let queueDict = remoteHealth?["queue"] as? [String: Any]
        let effectiveJVMStarted = (remoteHealth?["javaStarted"] as? Bool) ?? snap.jvmStarted
        let effectiveJVMFailed = (detail?["failed"] as? Bool) ?? snap.jvmFailed
        let effectiveHeapMB = (detail?["heapLimitMB"] as? NSNumber)?.uint64Value ?? snap.heapLimitMB
        let effectiveLastError = (detail?["lastError"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? snap.lastError
        let effectiveActive = (queueDict?["active"] as? NSNumber)?.intValue ?? snap.queue.active
        let effectiveWaiting = (queueDict?["waiting"] as? NSNumber)?.intValue ?? snap.queue.waiting
        let effectiveCompleted = (queueDict?["completed"] as? NSNumber)?.intValue ?? snap.queue.completed
        let effectiveFailed = (queueDict?["failed"] as? NSNumber)?.intValue ?? snap.queue.failed
        let effectiveMetrics = (remoteMetrics?.isEmpty == false ? remoteMetrics! : snap.metrics)

        var lines: [String] = []
        lines.append("=== 影核诊断报告 ===")
        lines.append("导出时间：\(ISO8601DateFormatter().string(from: Date()))")
        lines.append("插件版本：\(Self.serviceVersion) | runtime-version：\(snap.runtimeVersion)")
        if let activeEngineDescription, !activeEngineDescription.isEmpty {
            let pidPart = (workerPID ?? 0) > 0 ? " | Worker PID：\(workerPID!)" : ""
            lines.append("执行引擎：\(activeEngineDescription)\(pidPart)")
        }
        lines.append("本机可用：\(snap.isAvailable) | JVM 已启动：\(effectiveJVMStarted) | JVM 失败：\(effectiveJVMFailed)")
        lines.append("堆内存上限：\(effectiveHeapMB) MB | 并发上限：\(snap.maxConcurrency)")
        lines.append("请求统计：活跃=\(effectiveActive) 等待=\(effectiveWaiting) 成功=\(effectiveCompleted) 失败=\(effectiveFailed)")
        lines.append("缓存占用：\(ByteCountFormatter.string(fromByteCount: snap.cacheBytes, countStyle: .file))")
        lines.append("共享存储：\(storageRoot.path)")
        if !effectiveLastError.isEmpty {
            lines.append("最近错误：\(effectiveLastError)")
        }
        lines.append("")
        lines.append("=== 按源统计（\(effectiveMetrics.count)）===")
        if effectiveMetrics.isEmpty {
            lines.append("（暂无）")
        } else {
            for item in effectiveMetrics {
                lines.append("- \(item.key): 成功=\(item.success) 失败=\(item.failure) 均耗时=\(String(format: "%.2fs", item.avgLatency)) 最近耗时=\(String(format: "%.2fs", item.lastLatency)) 错误=\(item.lastError)")
            }
        }
        lines.append("")
        lines.append("=== 原生与请求日志（宿主：\(logPath) | Worker：\(workerRuntimeLogPath)）===")
        lines.append(readRecentLog(maxBytes: 256 * 1024))
        lines.append("")
        lines.append("=== Java 输出日志（Worker：\(workerJavaLogPath) | 宿主：\(javaLogPath)）===")
        lines.append(readRecentJavaLog(maxBytes: 256 * 1024))

        let content = lines.joined(separator: "\n")
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            log("导出诊断日志失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 返回实时准备与运行进度（仅读取当前活跃源本次请求写入的 preparation-progress.json）。
    public func progressPayload() -> [String: Any] {
        guard isAvailable else {
            return [
                "active": false,
                "jvmStarted": false,
                "stage": "unavailable",
                "message": "本机运行时缺少核心资源",
                "source": "",
                "elapsed": 0,
                "converted": 0,
                "reused": 0,
                "host": ""
            ]
        }
        guard !jvmFailed else {
            return [
                "active": false,
                "jvmStarted": false,
                "stage": "failed",
                "message": "本机引擎启动失败，请重启 App",
                "source": "",
                "elapsed": 0,
                "converted": 0,
                "reused": 0,
                "host": ""
            ]
        }

        stateLock.lock()
        let phase = activePhase
        let sourceKey = activeSourceKey
        let sitePath = activeSiteDirPath
        let startedAt = activeStartedAt
        let activeCount = queueStats.active
        stateLock.unlock()

        let started = jvmStarted
        let elapsed = startedAt > 0 ? max(0, ((Date().timeIntervalSince1970 - startedAt) * 10).rounded() / 10) : 0

        if activeCount > 0 || phase != "idle" {
            if phase == "downloading_jar" {
                return [
                    "active": true,
                    "jvmStarted": started,
                    "stage": "downloading_jar",
                    "message": "正在下载该源的 JAR 文件…",
                    "source": sourceKey,
                    "elapsed": elapsed,
                    "converted": 0,
                    "reused": 0,
                    "host": ""
                ]
            }

            if phase == "recovering" {
                return [
                    "active": true,
                    "jvmStarted": started,
                    "stage": "recovering",
                    "message": "正在恢复本机运行时…",
                    "source": sourceKey,
                    "elapsed": elapsed,
                    "converted": 0,
                    "reused": 0,
                    "host": ""
                ]
            }

            if !started {
                return [
                    "active": true,
                    "jvmStarted": false,
                    "stage": "starting_jvm",
                    "message": "正在启动本机引擎…",
                    "source": sourceKey,
                    "elapsed": elapsed,
                    "converted": 0,
                    "reused": 0,
                    "host": ""
                ]
            }

            let prep = readPreparationProgress(preferredSitePath: sitePath, since: startedAt)
            let stage = prep.stage
            let message: String
            switch stage {
            case "preparing":
                message = "正在初始化爬虫源…"
            case "converting":
                message = prep.converted > 0 ? "正在首次转译类文件（\(prep.converted)）…" : "正在首次转译类文件…"
            case "reusing":
                message = "正在加载本地缓存…"
            case "loading":
                message = !prep.host.isEmpty ? "正在连接 \(prep.host)…" : "正在获取站点数据…"
            default:
                message = "正在获取数据…"
            }
            return [
                "active": true,
                "jvmStarted": true,
                "stage": stage.isEmpty ? "running" : stage,
                "message": message,
                "source": sourceKey,
                "elapsed": elapsed,
                "converted": prep.converted,
                "reused": prep.reused,
                "host": prep.host
            ]
        }

        return [
            "active": false,
            "jvmStarted": started,
            "stage": "idle",
            "message": "",
            "source": "",
            "elapsed": 0,
            "converted": 0,
            "reused": 0,
            "host": ""
        ]
    }

    private func readPreparationProgress(preferredSitePath: String, since: TimeInterval) -> (stage: String, converted: Int, reused: Int, host: String) {
        guard !preferredSitePath.isEmpty else {
            return ("", 0, 0, "")
        }
        let fm = FileManager.default
        let fileURL = URL(fileURLWithPath: preferredSitePath).appendingPathComponent("preparation-progress.json")
        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return ("", 0, 0, "")
        }
        if since > 0 && mtime.timeIntervalSince1970 < since - 0.5 {
            return ("", 0, 0, "")
        }
        guard let data = try? Data(contentsOf: fileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", 0, 0, "")
        }
        let stage = (obj["stage"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let converted = (obj["converted"] as? NSNumber)?.intValue ?? 0
        let reused = (obj["reused"] as? NSNumber)?.intValue ?? 0
        let host = (obj["host"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (stage, converted, reused, host)
    }

    public func healthPayload() -> (status: Int, body: [String: Any]) {
        let available = isAvailable
        let failed = jvmFailed
        let started = jvmStarted
        let ok = available && !failed

        stateLock.lock()
        let stats = queueStats
        stateLock.unlock()

        warmLock.lock()
        let warming = isWarming
        warmLock.unlock()

        let detail: [String: Any] = [
            "alive": ok,
            "started": started,
            "failed": failed,
            "cds": cdsActive,
            "vm": vmName,
            "pid": Int(getpid()),
            "heapLimitMB": heapLimitMB,
            "runtimeVersion": runtimeVersion,
            "lastError": lastError
        ]
        let payload: [String: Any] = [
            "ok": ok,
            "service": "gnoix-tvbox-runtime",
            "version": Self.serviceVersion,
            "mode": engineMode,
            "vm": vmName,
            "cds": cdsActive,
            "pid": Int(getpid()),
            "warming": warming,
            "java": ok,
            "javaStarted": started,
            "javaDetail": detail,
            "progress": progressPayload(),
            "maxConcurrency": maxConcurrency,
            "engines": {
                var list = ["jar"]
                if hasPythonRuntime { list.append("python") }
                if hasNodeRuntime { list.append("node") }
                if hasJSRuntime { list.append("js") }
                return list
            }(),
            "python": ["available": hasPythonRuntime],
            "node": ["available": hasNodeRuntime],
            "js": ["available": hasJSRuntime],
            "queue": [
                "active": stats.active,
                "waiting": stats.waiting,
                "completed": stats.completed,
                "failed": stats.failed
            ]
        ]
        return (ok ? 200 : 503, payload)
    }

    public func metricsPayload() -> [String: Any] {
        stateLock.lock()
        let snapshot = metrics
        stateLock.unlock()

        var sourcesDict: [String: Any] = [:]
        for (key, item) in snapshot {
            sourcesDict[key] = [
                "success": item.success,
                "failure": item.failure,
                "totalLatency": item.totalLatency,
                "lastLatency": item.lastLatency,
                "avgLatency": item.avgLatency,
                "lastError": item.lastError,
                "lastSeen": item.lastSeen
            ]
        }
        return ["sources": sourcesDict, "count": sourcesDict.count]
    }

    public func snapshot() -> TvboxRuntimeSnapshot {
        stateLock.lock()
        let stats = queueStats
        let sortedMetrics = metrics.values.sorted { lhs, rhs in
            if lhs.lastSeen == rhs.lastSeen { return lhs.key < rhs.key }
            return lhs.lastSeen > rhs.lastSeen
        }
        stateLock.unlock()

        warmLock.lock()
        let warming = isWarming
        warmLock.unlock()

        return TvboxRuntimeSnapshot(
            isAvailable: isAvailable,
            runtimeVersion: runtimeVersion,
            resourcePath: resourcePath,
            jvmStarted: jvmStarted,
            jvmFailed: jvmFailed,
            heapLimitMB: heapLimitMB,
            lastError: lastError,
            logPath: logPath,
            queue: stats,
            cacheBytes: calculateCacheBytes(),
            warming: warming,
            maxConcurrency: maxConcurrency,
            metrics: sortedMetrics
        )
    }

    // MARK: - 维护操作

    public func trimIfStarted() {
        TvboxPythonHost.shared.trimIfStarted()
        TvboxNodeHost.shared.trim()
        guard isAvailable else { return }
        resourcePath.withCString { nativeRuntimeTrimIfStarted($0) }
    }

    /// 在独立 8MB 栈线程上同步执行 JVM trim，释放已损坏的旧 SharedPluginRuntime。
    /// 注意：调用方不得持有 stateLock 或 cacheLock。
    private func trimSync() {
        guard isAvailable, jvmStarted, !jvmFailed else { return }
        let resources = resourcePath
        let trimJSON = "{\"command\":\"trim\"}"
        let _ = TvboxLargeStackRunner.run(name: "tvbox-recover-trim") {
            resources.withCString { resPtr in
                trimJSON.withCString { cmdPtr in
                    if let outPtr = nativeRuntimeRequest(resPtr, cmdPtr) {
                        defer { free(outPtr) }
                        return String(cString: outPtr)
                    }
                    return ""
                }
            }
        }
    }

    public func resetMetrics() {
        stateLock.lock()
        metrics.removeAll()
        loadedAPIs.removeAll()
        apiLatencyEMA.removeAll()
        lastMetricsSave = 0
        stateLock.unlock()
        try? FileManager.default.removeItem(at: metricsFile)
    }

    public func clearCache() {
        let fm = FileManager.default
        cacheLock.lock()
        responseCache.removeAll()
        cacheLock.unlock()

        stateLock.lock()
        loadedAPIs.removeAll()
        apiLatencyEMA.removeAll()
        for (jarHash, gen) in runtimeGenerations {
            runtimeGenerations[jarHash] = gen + 1
        }
        stateLock.unlock()

        warmLock.lock()
        convertedAheadJars.removeAll()
        warmLock.unlock()

        trimIfStarted()

        jarLock.lock()
        for dir in [jarsDir, runtimesDir, sitesDir] {
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in items { try? fm.removeItem(at: item) }
            }
        }
        jarLock.unlock()
        try? fm.removeItem(at: sourcesFile)
        TvboxPythonHost.shared.clearStorage()
        TvboxNodeHost.shared.clearStorage()
    }

    private func calculateCacheBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for dir in [jarsDir, runtimesDir, sitesDir] {
            guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
            for case let fileURL as URL in enumerator {
                if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    // MARK: - 统一多引擎入口 /run（Python，后续可扩展 QuickJS / Node）

    private static func errorJSON(_ message: String, code: String? = nil, extra: [String: Any] = [:]) -> Data {
        var obj: [String: Any] = ["error": message]
        if let code, !code.isEmpty { obj["errorCode"] = code }
        for (k, v) in extra { obj[k] = v }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    public func handleRun(
        body: Data,
        query: [String: String],
        publicBase: String,
        token: String,
        isClientCancelled: (() -> Bool)? = nil
    ) -> (status: Int, body: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return (400, Self.errorJSON("请求体不是有效 JSON 对象"))
        }
        let engine = ((root["engine"] as? String) ?? query["engine"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard engine == "python" || engine == "node" || engine == "js" else {
            return (400, Self.errorJSON("不支持的引擎：\(engine.isEmpty ? "未指定" : engine)"))
        }
        if engine == "node" {
            return handleRunNode(root: root, query: query, isClientCancelled: isClientCancelled)
        }
        if engine == "js" {
            return handleRunJS(root: root, query: query, isClientCancelled: isClientCancelled)
        }
        guard hasPythonRuntime else {
            return (503, Self.errorJSON("本机未安装 Python 运行环境，请安装包含 PythonHost 的影核完整版"))
        }

        let source = root["source"] as? [String: Any] ?? [:]
        let rawParams = root["params"] as? [String: Any] ?? [:]
        var params: [String: String] = [:]
        for (k, v) in rawParams {
            if v is NSNull { continue }
            params[k] = "\(v)"
        }
        let rid = ((root["rid"] as? String) ?? query["request"] ?? query["rid"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = ((source["key"] as? String)?.isEmpty == false ? (source["key"] as! String) : nil)
            ?? ((source["name"] as? String) ?? "python")

        var scriptURL = ((source["api"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawExt = ((source["ext"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var ext = rawExt
        if scriptURL.lowercased().hasPrefix("py_"), Self.looksLikePythonURL(rawExt) {
            scriptURL = rawExt
            ext = ""
        }
        guard let scriptURLParsed = URL(string: scriptURL),
              let scheme = scriptURLParsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return (400, Self.errorJSON("Python 源缺少有效的脚本地址", extra: ["engine": "python"]))
        }
        let key = ((source["key"] as? String) ?? displayName).trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = ((source["origin"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedTimeout = max(3, min(140, (root["timeout"] as? NSNumber)?.doubleValue ?? 60))
        let action: String = {
            if params["play"]?.isEmpty == false { return "play" }
            if params["ids"]?.isEmpty == false { return "detail" }
            if let wd = params["wd"], !wd.isEmpty { return "search(\(wd.prefix(24)))" }
            if let t = params["t"], !t.isEmpty { return "category(\(t))" }
            return "home"
        }()

        let started = Date().timeIntervalSince1970
        log("➡️ Python 请求开始 [\(action)] key=\(displayName) api=\(scriptURL.prefix(120)) timeout=\(Int(requestedTimeout))s")

        // 脚本下载与缓存不占用并发槽位，避免慢脚本源拖住 JAR/Python 请求队列。
        let scriptPath: String
        let digest: String
        do {
            let fetched = try TvboxPythonHost.shared.fetchScript(
                urlString: scriptURL,
                timeout: min(30, requestedTimeout)
            )
            scriptPath = fetched.path
            digest = fetched.digest
        } catch {
            let elapsed = Date().timeIntervalSince1970 - started
            let msg = error.localizedDescription
            log("❌ Python 脚本下载失败 key=\(displayName)：\(msg)")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg)
            return (502, Self.errorJSON("Python 脚本下载失败：\(msg)", code: "python_script_download", extra: ["engine": "python"]))
        }

        // 与 JAR 共享总并发上限，并按请求 rid 支持显式取消。
        let explicitRID = rid
        if !explicitRID.isEmpty, isRequestCancelled(explicitRID) {
            clearRequestCancelled(explicitRID)
            return (499, Data())
        }
        stateLock.lock()
        queueStats.waiting += 1
        stateLock.unlock()

        var cancelledWhileQueued = false
        while true {
            if concurrencySemaphore.wait(timeout: .now() + 0.25) == .success { break }
            let cancelledNow = isClientCancelled?() == true
                || (!explicitRID.isEmpty && isRequestCancelled(explicitRID))
            if cancelledNow {
                cancelledWhileQueued = true
                break
            }
        }
        stateLock.lock()
        queueStats.waiting = max(0, queueStats.waiting - 1)
        if cancelledWhileQueued {
            stateLock.unlock()
            if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }
            return (499, Data())
        }
        queueStats.active += 1
        stateLock.unlock()

        var released = false
        func releaseSlot() {
            guard !released else { return }
            released = true
            concurrencySemaphore.signal()
            stateLock.lock()
            queueStats.active = max(0, queueStats.active - 1)
            stateLock.unlock()
        }
        defer {
            releaseSlot()
            if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }
        }

        let profilePaths = TvboxPythonHost.shared.profilePaths(
            scriptURL: scriptURL,
            key: key,
            origin: origin,
            digest: digest
        )
        let input: [String: Any] = [
            "session": profilePaths.session,
            "script": scriptPath,
            "cache": profilePaths.cache.path,
            "profile": profilePaths.profile.path,
            "api": scriptURL,
            "key": key,
            "ext": ext,
            "params": params,
            "timeoutSeconds": requestedTimeout,
            "request": explicitRID.isEmpty ? UUID().uuidString : explicitRID,
            "drives": [String: String]()
        ]
        guard let inputData = try? JSONSerialization.data(withJSONObject: input),
              let inputJSON = String(data: inputData, encoding: .utf8) else {
            return (500, Self.errorJSON("构造 Python 请求 JSON 失败", extra: ["engine": "python"]))
        }

        let done = DispatchSemaphore(value: 0)
        var responseText: String?
        TvboxLargeStackRunner.runAsync(name: "tvbox-py-\(String(input["request"] as? String ?? "").prefix(8))") {
            responseText = TvboxPythonHost.shared.requestOnCurrentThread(inputJSON)
            done.signal()
        }

        let requestID = input["request"] as? String ?? ""
        let outerDeadline = Date().addingTimeInterval(requestedTimeout + 12)
        while true {
            let remaining = outerDeadline.timeIntervalSinceNow
            if remaining <= 0 {
                TvboxPythonHost.shared.cancel(requestID: requestID)
                let elapsed = Date().timeIntervalSince1970 - started
                let msg = "Python 请求超时（\(Int(requestedTimeout))s）"
                log("⏱ Python 请求超时 [\(action)] key=\(displayName)")
                recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg)
                return (504, Self.errorJSON(msg, code: "source_timeout", extra: ["engine": "python"]))
            }
            if done.wait(timeout: .now() + min(0.25, remaining)) == .success { break }
            let cancelledNow = isClientCancelled?() == true
                || (!explicitRID.isEmpty && isRequestCancelled(explicitRID))
            if cancelledNow {
                TvboxPythonHost.shared.cancel(requestID: requestID)
                log("🛑 Python 请求已取消 [\(action)] key=\(displayName)")
                return (499, Data())
            }
        }

        let elapsed = Date().timeIntervalSince1970 - started
        guard let responseText,
              let responseData = responseText.data(using: .utf8),
              let envelope = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any] else {
            let msg = "Python 运行时返回非 JSON"
            log("❌ \(msg) [\(action)] key=\(displayName)")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg)
            return (502, Self.errorJSON(msg, code: "python_invalid_response", extra: ["engine": "python"]))
        }

        if let errorObj = envelope["error"] {
            let msg = "\(errorObj)"
            let code = (envelope["errorCode"] as? String) ?? "python_error"
            log("❌ Python 插件返回错误 [\(action)] key=\(displayName) (\(String(format: "%.2fs", elapsed)))：\(String(msg.prefix(240)))")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg.isEmpty ? "Python 插件请求失败" : msg)
            var extra: [String: Any] = ["engine": "python"]
            if let drive = envelope["drive"] { extra["drive"] = drive }
            if let missing = envelope["missingClass"] { extra["missingClass"] = missing }
            return (502, Self.errorJSON(msg.isEmpty ? "Python 插件请求失败" : msg, code: code, extra: extra))
        }

        var finalObject: Any = [String: Any]()
        if let resultValue = envelope["result"], !(resultValue is NSNull) {
            if let text = resultValue as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
                        finalObject = parsed
                    } else {
                        finalObject = ["result": trimmed]
                    }
                }
            } else {
                finalObject = resultValue
            }
        }
        recordEngineMetric(name: displayName, success: true, elapsed: elapsed)
        guard JSONSerialization.isValidJSONObject(finalObject),
              let outData = try? JSONSerialization.data(withJSONObject: finalObject) else {
            return (200, Data("{}".utf8))
        }
        log("✅ Python 请求完成 [\(action)] key=\(displayName) (\(String(format: "%.2fs", elapsed))) bytes=\(outData.count)")
        return (200, outData)
    }

    private func handleRunNode(
        root: [String: Any],
        query: [String: String],
        isClientCancelled: (() -> Bool)?
    ) -> (status: Int, body: Data) {
        guard hasNodeRuntime else {
            return (503, Self.errorJSON("本机未安装 Node 运行环境，请安装包含 NodeMobile 的影核完整版"))
        }
        let source = root["source"] as? [String: Any] ?? [:]
        let rawParams = root["params"] as? [String: Any] ?? [:]
        var params: [String: String] = [:]
        for (k, v) in rawParams {
            if v is NSNull { continue }
            params[k] = "\(v)"
        }
        let catPawPath = ((source["catPawOpen"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !catPawPath.isEmpty { params["catPawOpen"] = catPawPath }
        let rid = ((root["rid"] as? String) ?? query["request"] ?? query["rid"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = ((source["key"] as? String)?.isEmpty == false ? (source["key"] as! String) : nil)
            ?? ((source["name"] as? String) ?? "node")
        let bundleURL = ((source["api"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = ((source["origin"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleURL.isEmpty else {
            return (400, Self.errorJSON("Node 源缺少 CatPawOpen bundle 地址", extra: ["engine": "node"]))
        }
        let requestedTimeout = max(3, min(140, (root["timeout"] as? NSNumber)?.doubleValue ?? 60))
        let action: String = {
            if params["catConfig"] != nil { return "config" }
            if params["play"]?.isEmpty == false { return "play" }
            if params["ids"]?.isEmpty == false { return "detail" }
            if let wd = params["wd"], !wd.isEmpty { return "search(\(wd.prefix(24)))" }
            if let t = params["t"], !t.isEmpty { return "category(\(t))" }
            return "home"
        }()
        let started = Date().timeIntervalSince1970
        log("➡️ Node 请求开始 [\(action)] key=\(displayName) api=\(bundleURL.prefix(120)) timeout=\(Int(requestedTimeout))s")

        let bundlePath: String
        let apiURL: String
        do {
            let fetched = try TvboxNodeHost.shared.fetchBundle(urlString: bundleURL, timeout: min(45, requestedTimeout))
            bundlePath = fetched.path
            apiURL = fetched.apiURL
        } catch {
            let elapsed = Date().timeIntervalSince1970 - started
            let msg = error.localizedDescription
            log("❌ Node bundle 下载失败 key=\(displayName)：\(msg)")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg)
            return (502, Self.errorJSON("CatPawOpen bundle 下载失败：\(msg)", code: "node_bundle_download", extra: ["engine": "node"]))
        }

        let explicitRID = rid
        if !explicitRID.isEmpty, isRequestCancelled(explicitRID) {
            clearRequestCancelled(explicitRID)
            return (499, Data())
        }
        stateLock.lock()
        queueStats.waiting += 1
        stateLock.unlock()
        var cancelledWhileQueued = false
        while true {
            if concurrencySemaphore.wait(timeout: .now() + 0.25) == .success { break }
            let cancelledNow = isClientCancelled?() == true
                || (!explicitRID.isEmpty && isRequestCancelled(explicitRID))
            if cancelledNow { cancelledWhileQueued = true; break }
        }
        stateLock.lock()
        queueStats.waiting = max(0, queueStats.waiting - 1)
        if cancelledWhileQueued {
            stateLock.unlock()
            if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }
            return (499, Data())
        }
        queueStats.active += 1
        stateLock.unlock()
        var released = false
        func releaseSlot() {
            guard !released else { return }
            released = true
            concurrencySemaphore.signal()
            stateLock.lock()
            queueStats.active = max(0, queueStats.active - 1)
            stateLock.unlock()
        }
        defer {
            releaseSlot()
            if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }
        }

        let profile = TvboxNodeHost.shared.profileDirectory(bundleAPI: apiURL, origin: origin)
        let operationID = explicitRID.isEmpty ? UUID().uuidString : explicitRID
        let result = TvboxNodeHost.shared.call(
            bundlePath: bundlePath,
            api: apiURL,
            profile: profile,
            params: params,
            operationID: operationID,
            timeout: requestedTimeout,
            shouldCancel: { [weak self] in
                guard let self else { return true }
                return isClientCancelled?() == true
                    || (!explicitRID.isEmpty && self.isRequestCancelled(explicitRID))
            }
        )
        let elapsed = Date().timeIntervalSince1970 - started
        if result.cancelled {
            log("🛑 Node 请求已取消 [\(action)] key=\(displayName)")
            return (499, Data())
        }
        if result.timedOut {
            let msg = "Node 请求超时（\(Int(requestedTimeout))s）"
            log("⏱ Node 请求超时 [\(action)] key=\(displayName)")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg)
            return (504, Self.errorJSON(msg, code: "source_timeout", extra: ["engine": "node"]))
        }
        if let message = result.errorMessage {
            log("❌ Node 请求失败 [\(action)] key=\(displayName) (\(String(format: "%.2fs", elapsed)))：\(String(message.prefix(240)))")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: message)
            return (502, Self.errorJSON(message, code: "node_error", extra: ["engine": "node"]))
        }
        guard let data = result.data,
              let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let msg = "Node 运行时返回非 JSON"
            log("❌ \(msg) [\(action)] key=\(displayName)")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg)
            return (502, Self.errorJSON(msg, code: "node_invalid_response", extra: ["engine": "node"]))
        }
        if let errorObj = envelope["error"] {
            let msg = "\(errorObj)"
            let code = (envelope["errorCode"] as? String) ?? "node_error"
            log("❌ Node 插件返回错误 [\(action)] key=\(displayName) (\(String(format: "%.2fs", elapsed)))：\(String(msg.prefix(240)))")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg.isEmpty ? "Node 插件请求失败" : msg)
            return (502, Self.errorJSON(msg.isEmpty ? "Node 插件请求失败" : msg, code: code, extra: ["engine": "node"]))
        }
        var finalObject: Any = [String: Any]()
        if let resultValue = envelope["result"], !(resultValue is NSNull) {
            if let text = resultValue as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
                        finalObject = parsed
                    } else {
                        finalObject = ["result": trimmed]
                    }
                }
            } else {
                finalObject = resultValue
            }
        }
        recordEngineMetric(name: displayName, success: true, elapsed: elapsed)
        guard JSONSerialization.isValidJSONObject(finalObject),
              let outData = try? JSONSerialization.data(withJSONObject: finalObject) else {
            return (200, Data("{}".utf8))
        }
        log("✅ Node 请求完成 [\(action)] key=\(displayName) (\(String(format: "%.2fs", elapsed))) bytes=\(outData.count)")
        return (200, outData)
    }

    private func handleRunJS(
        root: [String: Any],
        query: [String: String],
        isClientCancelled: (() -> Bool)?
    ) -> (status: Int, body: Data) {
        guard hasJSRuntime else {
            return (503, Self.errorJSON("本机未安装 QuickJS 脚本引擎，请更新影核运行时"))
        }
        let source = root["source"] as? [String: Any] ?? [:]
        let rawParams = root["params"] as? [String: Any] ?? [:]
        var params: [String: String] = [:]
        for (k, v) in rawParams {
            if v is NSNull { continue }
            params[k] = "\(v)"
        }
        let rid = ((root["rid"] as? String) ?? query["request"] ?? query["rid"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = ((source["key"] as? String)?.isEmpty == false ? (source["key"] as! String) : nil)
            ?? ((source["name"] as? String) ?? "js")
        let scriptURL = ((source["api"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = ((source["ext"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = ((source["origin"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = ((source["key"] as? String) ?? displayName).trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedTimeout = max(3, min(120, (root["timeout"] as? NSNumber)?.doubleValue ?? 60))
        let action: String = {
            if params["play"]?.isEmpty == false { return "play" }
            if params["ids"]?.isEmpty == false { return "detail" }
            if let wd = params["wd"], !wd.isEmpty { return "search(\(wd.prefix(24)))" }
            if let t = params["t"], !t.isEmpty { return "category(\(t))" }
            return "home"
        }()
        let started = Date().timeIntervalSince1970
        log("➡️ JS 请求开始 [\(action)] key=\(displayName) timeout=\(Int(requestedTimeout))s")

        let explicitRID = rid
        if !explicitRID.isEmpty, isRequestCancelled(explicitRID) {
            clearRequestCancelled(explicitRID)
            return (499, Data())
        }
        stateLock.lock(); queueStats.waiting += 1; stateLock.unlock()
        var cancelledWhileQueued = false
        while true {
            if concurrencySemaphore.wait(timeout: .now() + 0.25) == .success { break }
            let cancelledNow = isClientCancelled?() == true
                || (!explicitRID.isEmpty && isRequestCancelled(explicitRID))
            if cancelledNow { cancelledWhileQueued = true; break }
        }
        stateLock.lock(); queueStats.waiting = max(0, queueStats.waiting - 1)
        if cancelledWhileQueued {
            stateLock.unlock()
            if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }
            return (499, Data())
        }
        queueStats.active += 1
        stateLock.unlock()
        var released = false
        func releaseSlot() {
            guard !released else { return }
            released = true
            concurrencySemaphore.signal()
            stateLock.lock(); queueStats.active = max(0, queueStats.active - 1); stateLock.unlock()
        }
        defer {
            releaseSlot()
            if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }
        }

        let result = TvboxScriptHost.shared.perform(
            api: scriptURL,
            key: key,
            ext: ext,
            params: params,
            origin: origin,
            timeout: requestedTimeout,
            shouldCancel: { [weak self] in
                guard let self else { return true }
                return isClientCancelled?() == true
                    || (!explicitRID.isEmpty && self.isRequestCancelled(explicitRID))
            }
        )
        let elapsed = Date().timeIntervalSince1970 - started
        if result.cancelled {
            log("🛑 JS 请求已取消 [\(action)] key=\(displayName)")
            return (499, Data())
        }
        if result.timedOut {
            let msg = "JavaScript 请求超时（\(Int(requestedTimeout))s）"
            log("⏱ JS 请求超时 [\(action)] key=\(displayName)")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: msg)
            return (504, Self.errorJSON(msg, code: "source_timeout", extra: ["engine": "js"]))
        }
        if let message = result.error {
            log("❌ JS 请求失败 [\(action)] key=\(displayName) (\(String(format: "%.2fs", elapsed)))：\(String(message.prefix(240)))")
            recordEngineMetric(name: displayName, success: false, elapsed: elapsed, error: message)
            return (502, Self.errorJSON(message, code: "script_error", extra: ["engine": "js"]))
        }
        guard let data = result.data, !data.isEmpty else {
            return (502, Self.errorJSON("JavaScript 返回空结果", code: "script_error", extra: ["engine": "js"]))
        }
        recordEngineMetric(name: displayName, success: true, elapsed: elapsed)
        log("✅ JS 请求完成 [\(action)] key=\(displayName) (\(String(format: "%.2fs", elapsed))) bytes=\(data.count)")
        return (200, data)
    }

    private static func looksLikePythonURL(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if lower.hasPrefix("py_") || lower.hasPrefix("python_") || lower.hasPrefix("python:") { return true }
        return lower.range(of: #"\.py(?:$|[?#/])"#, options: .regularExpression) != nil
    }

    // MARK: - 对外 /t4 执行入口（含缓存、并发合并、限流）

    /// 客户端取消请求：记录 rid 并立即通知 JavaHost 停止该请求，避免被取消的慢请求继续占用并发槽位。
    public func cancelRequest(_ requestID: String) {
        let rid = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rid.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        cancelledRequests[rid] = now
        if cancelledRequests.count > 256 {
            let cutoff = now - Self.cancelledRequestRetention
            cancelledRequests = cancelledRequests.filter { $0.value >= cutoff }
        }
        stateLock.unlock()
        TvboxPythonHost.shared.cancel(requestID: rid)
        TvboxNodeHost.shared.cancel(operationID: rid)
        let cancelJSON = "{\"command\":\"cancel\",\"request\":\(Self.jsonString(rid))}"
        let resources = resourcePath
        TvboxLargeStackRunner.runAsync(name: "tvbox-explicit-cancel") {
            resources.withCString { resPtr in
                cancelJSON.withCString { cmdPtr in
                    if let ptr = nativeRuntimeRequest(resPtr, cmdPtr) { free(ptr) }
                }
            }
        }
    }

    private func isRequestCancelled(_ requestID: String) -> Bool {
        guard !requestID.isEmpty else { return false }
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        let stamp = cancelledRequests[requestID]
        let cancelled = stamp.map { now - $0 < Self.cancelledRequestRetention } ?? false
        if stamp != nil, !cancelled { cancelledRequests.removeValue(forKey: requestID) }
        stateLock.unlock()
        return cancelled
    }

    private func clearRequestCancelled(_ requestID: String) {
        guard !requestID.isEmpty else { return }
        stateLock.lock()
        cancelledRequests.removeValue(forKey: requestID)
        stateLock.unlock()
    }

    private static func jsonString(_ text: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [text]),
           let json = String(data: data, encoding: .utf8),
           json.count >= 2 {
            return String(json.dropFirst().dropLast())
        }
        return "\"\""
    }

    private func hasNoOtherWaiters(cacheKey: String) -> Bool {
        cacheLock.lock()
        let empty = (inflightWaiters[cacheKey]?.isEmpty ?? true)
        cacheLock.unlock()
        return empty
    }

    public func handleT4(
        query: [String: String],
        publicBase: String,
        token: String,
        isClientCancelled: (() -> Bool)? = nil
    ) -> (status: Int, body: Data) {
        let cacheKey = Self.responseCacheKey(query: query, publicBase: publicBase)
        let explicitRID = (query["rid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicitRID.isEmpty, isRequestCancelled(explicitRID) {
            clearRequestCancelled(explicitRID)
            return (499, Data())
        }

        while true {
            cacheLock.lock()
            let now = Date().timeIntervalSince1970
            if let entry = responseCache[cacheKey] {
                if entry.expiresAt > now {
                    cacheLock.unlock()
                    return (entry.status, entry.body)
                }
                responseCache.removeValue(forKey: cacheKey)
            }
            if inflightWaiters[cacheKey] != nil {
                let waiter = InflightWaiter()
                inflightWaiters[cacheKey]?.append(waiter)
                cacheLock.unlock()

                stateLock.lock()
                queueStats.waiting += 1
                stateLock.unlock()

                let api = (query["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let waitTimeout = effectiveTimeout(for: query, api: api)
                let waitDeadline = Date().timeIntervalSince1970 + waitTimeout
                var result: DispatchTimeoutResult = .timedOut
                var waiterCancelled = false
                while true {
                    let remaining = waitDeadline - Date().timeIntervalSince1970
                    if remaining <= 0 {
                        result = .timedOut
                        break
                    }
                    let slice = min(0.25, remaining)
                    if waiter.semaphore.wait(timeout: .now() + slice) == .success {
                        result = .success
                        break
                    }
                    if isClientCancelled?() == true || (!explicitRID.isEmpty && self.isRequestCancelled(explicitRID)) {
                        waiterCancelled = true
                        break
                    }
                }

                if waiterCancelled {
                    cacheLock.lock()
                    inflightWaiters[cacheKey]?.removeAll { $0 === waiter }
                    cacheLock.unlock()
                }

                stateLock.lock()
                queueStats.waiting = max(0, queueStats.waiting - 1)
                stateLock.unlock()

                if waiterCancelled {
                    return (499, Data())
                }

                if result == .timedOut {
                    return (504, Self.jsonData(["error": "相同请求仍在执行，请稍后重试"]))
                }
                cacheLock.lock()
                let fresh = responseCache[cacheKey]
                cacheLock.unlock()
                if let fresh, fresh.expiresAt > Date().timeIntervalSince1970 {
                    return (fresh.status, fresh.body)
                }
                return (502, Self.jsonData(["error": "相同请求未返回有效结果"]))
            }
            inflightWaiters[cacheKey] = []
            cacheLock.unlock()
            break
        }

        stateLock.lock()
        queueStats.waiting += 1
        stateLock.unlock()

        var cancelledWhileQueued = false
        while true {
            if concurrencySemaphore.wait(timeout: .now() + 0.25) == .success {
                break
            }
            let cancelledNow = isClientCancelled?() == true
                || (!explicitRID.isEmpty && isRequestCancelled(explicitRID))
            if cancelledNow && hasNoOtherWaiters(cacheKey: cacheKey) {
                cancelledWhileQueued = true
                break
            }
        }

        if cancelledWhileQueued {
            if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }
            stateLock.lock()
            queueStats.waiting = max(0, queueStats.waiting - 1)
            stateLock.unlock()
            cacheLock.lock()
            let waiters = inflightWaiters.removeValue(forKey: cacheKey) ?? []
            cacheLock.unlock()
            for waiter in waiters { waiter.semaphore.signal() }
            return (499, Data())
        }

        stateLock.lock()
        queueStats.waiting = max(0, queueStats.waiting - 1)
        queueStats.active += 1
        stateLock.unlock()

        let shouldCancel: (() -> Bool)? = { [weak self] in
            guard let self else { return false }
            if !explicitRID.isEmpty, self.isRequestCancelled(explicitRID) {
                return self.hasNoOtherWaiters(cacheKey: cacheKey)
            }
            guard let check = isClientCancelled else { return false }
            return check() && self.hasNoOtherWaiters(cacheKey: cacheKey)
        }
        let (status, body) = executeSpiderRequest(
            query: query,
            publicBase: publicBase,
            token: token,
            shouldCancel: shouldCancel
        )

        stateLock.lock()
        queueStats.active = max(0, queueStats.active - 1)
        if status != 499 {
            if (200..<300).contains(status) {
                queueStats.completed += 1
            } else {
                queueStats.failed += 1
            }
        }
        stateLock.unlock()

        concurrencySemaphore.signal()
        if !explicitRID.isEmpty { clearRequestCancelled(explicitRID) }

        if status == 499 {
            cacheLock.lock()
            let waiters = inflightWaiters.removeValue(forKey: cacheKey) ?? []
            cacheLock.unlock()
            for waiter in waiters { waiter.semaphore.signal() }
            return (499, Data())
        }

        let ttl = Self.responseTTL(query: query)
        let shouldNegativeCacheBroken: Bool = {
            guard status == 502,
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let errMsg = obj["error"] as? String else {
                return false
            }
            return Self.isBrokenRuntimeError(errMsg)
        }()
        cacheLock.lock()
        if status == 200 || (status == 502 && !shouldNegativeCacheBroken) {
            let effectiveTTL = status == 200 ? ttl : min(ttl, 5)
            responseCache[cacheKey] = CachedEntry(
                expiresAt: Date().timeIntervalSince1970 + effectiveTTL,
                status: status,
                body: body
            )
            if responseCache.count > Self.responseCacheLimit {
                let now = Date().timeIntervalSince1970
                responseCache = responseCache.filter { $0.value.expiresAt > now }
            }
        }
        let waiters = inflightWaiters.removeValue(forKey: cacheKey) ?? []
        cacheLock.unlock()
        for waiter in waiters { waiter.semaphore.signal() }

        return (status, body)
    }

    public func handleBatch(wd: String, sources: [[String: String]], baseQuery: [String: String], publicBase: String, token: String) -> [[String: Any]] {
        let limited = Array(sources.prefix(32))
        var results = Array<[String: Any]?>(repeating: nil, count: limited.count)
        let lock = NSLock()
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "tvbox.batch", attributes: .concurrent)

        for (index, source) in limited.enumerated() {
            group.enter()
            queue.async {
                var item = baseQuery
                for (k, v) in source { item[k] = v }
                item["wd"] = wd
                if item["pg"] == nil || item["pg"]?.isEmpty == true { item["pg"] = "1" }
                let started = Date().timeIntervalSince1970
                let (status, data) = self.handleT4(query: item, publicBase: publicBase, token: token)
                let elapsed = ((Date().timeIntervalSince1970 - started) * 100).rounded() / 100
                let key = item["key"] ?? item["api"] ?? ""
                let entry: [String: Any]
                if let obj = try? JSONSerialization.jsonObject(with: data) {
                    if (200..<300).contains(status) {
                        entry = ["key": key, "status": status, "payload": obj, "elapsed": elapsed]
                    } else {
                        let msg = (obj as? [String: Any])?["error"] as? String ?? "请求失败"
                        entry = ["key": key, "status": status, "error": msg, "elapsed": elapsed]
                    }
                } else {
                    entry = ["key": key, "status": status, "error": "无效 JSON 响应", "elapsed": elapsed]
                }
                lock.lock()
                results[index] = entry
                lock.unlock()
                group.leave()
            }
        }
        group.wait()
        return results.compactMap { $0 }
    }

    // MARK: - 后台预热

    /// 延迟在后台大栈线程静默拉起 JVM，并对本地已缓存 JAR 执行 ConvertAhead 预转译（绝不发起网络下载）。
    public func prewarmJVMAsync(delay: TimeInterval = 1.5) {
        guard isAvailable, !jvmFailed, autoPrewarmEnabled else { return }

        warmLock.lock()
        if isPrewarming {
            warmLock.unlock()
            return
        }
        isPrewarming = true
        warmLock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self else { return }
            guard self.isAvailable, !self.jvmFailed, self.autoPrewarmEnabled else {
                self.warmLock.lock()
                self.isPrewarming = false
                self.warmLock.unlock()
                return
            }

            TvboxLargeStackRunner.runAsync(name: "tvbox-prewarm") { [weak self] in
                guard let self else { return }
                defer {
                    self.warmLock.lock()
                    self.isPrewarming = false
                    self.warmLock.unlock()
                }
                guard self.isAvailable, !self.jvmFailed else { return }

                if !self.jvmStarted {
                    self.log("🔥 后台预热：正在提前启动本机 OpenJDK Zero 运行时")
                    let ok = self.resourcePath.withCString { nativeRuntimeEnsureStarted($0) }
                    if !ok {
                        self.log("⚠️ 后台预热：JVM 启动未成功")
                        return
                    }
                }

                guard self.isQueueIdle() else { return }
                self.runConvertAheadForCachedSources()
            }
        }
    }

    private func isQueueIdle() -> Bool {
        stateLock.lock()
        let idle = queueStats.active == 0 && queueStats.waiting == 0
        stateLock.unlock()
        return idle
    }

    private func runConvertAheadForCachedSources() {
        guard let data = try? Data(contentsOf: sourcesFile),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] else {
            return
        }

        // 仅聚合本地已缓存 JAR 的 spider 类名，不发起任何网络下载。
        var jarOrder: [String] = []
        var jarToURL: [String: URL] = [:]
        var jarToSpiders: [String: [String]] = [:]

        for entry in dict.values {
            let rawSpider = (entry["spider"] ?? entry["jar"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let api = (entry["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawSpider.isEmpty, api.hasPrefix("csp_") else { continue }
            guard let jarURL = existingCachedJarURL(raw: rawSpider) else { continue }

            let fileName = jarURL.lastPathComponent
            if jarToURL[fileName] == nil {
                jarOrder.append(fileName)
                jarToURL[fileName] = jarURL
                jarToSpiders[fileName] = []
            }
            let spiderName = String(api.dropFirst(4))
            if !spiderName.isEmpty, !(jarToSpiders[fileName]?.contains(spiderName) ?? false) {
                jarToSpiders[fileName]?.append(spiderName)
            }
        }

        let targets = Array(jarOrder.suffix(2))
        for fileName in targets {
            guard isQueueIdle(), let jarURL = jarToURL[fileName] else { return }
            let spiders = jarToSpiders[fileName] ?? []
            runConvertAhead(jarURL: jarURL, spiders: spiders)
        }
    }

    /// 请求成功后延迟在空闲时段自动预转译该 JAR 下常用源的热点类。
    private func scheduleIdleConvertAhead(jarURL: URL, api: String) {
        guard autoPrewarmEnabled, isAvailable, !jvmFailed else { return }
        let fileName = jarURL.lastPathComponent
        warmLock.lock()
        let alreadyDone = convertedAheadJars.contains(fileName)
        warmLock.unlock()
        guard !alreadyDone else { return }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self, self.isQueueIdle(), self.autoPrewarmEnabled, !self.jvmFailed else { return }
            self.warmLock.lock()
            let skip = self.convertedAheadJars.contains(fileName) || self.isPrewarming
            if !skip { self.isPrewarming = true }
            self.warmLock.unlock()
            guard !skip else { return }

            TvboxLargeStackRunner.runAsync(name: "tvbox-idle-convert") { [weak self] in
                guard let self else { return }
                defer {
                    self.warmLock.lock()
                    self.isPrewarming = false
                    self.warmLock.unlock()
                }
                guard self.isQueueIdle(), self.jvmStarted else { return }
                var spiders: [String] = []
                if api.hasPrefix("csp_") {
                    let s = String(api.dropFirst(4))
                    if !s.isEmpty { spiders.append(s) }
                }
                if let data = try? Data(contentsOf: self.sourcesFile),
                   let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] {
                    for entry in dict.values {
                        let rawSpider = (entry["spider"] ?? entry["jar"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let entryAPI = (entry["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !rawSpider.isEmpty, entryAPI.hasPrefix("csp_"),
                              let cached = self.existingCachedJarURL(raw: rawSpider),
                              cached.lastPathComponent == fileName else { continue }
                        let s = String(entryAPI.dropFirst(4))
                        if !s.isEmpty && !spiders.contains(s) {
                            spiders.append(s)
                        }
                    }
                }
                self.runConvertAhead(jarURL: jarURL, spiders: spiders)
            }
        }
    }

    private func runConvertAhead(jarURL: URL, spiders: [String]) {
        let fileName = jarURL.lastPathComponent
        warmLock.lock()
        let alreadyDone = convertedAheadJars.contains(fileName)
        warmLock.unlock()
        guard !alreadyDone else { return }

        let fm = FileManager.default
        let resources = resourcePath
        let jarHash = Self.sha256Hex(fileName)
        let conversionDir = runtimesDir
            .appendingPathComponent(jarHash, isDirectory: true)
            .appendingPathComponent("converted", isDirectory: true)
        try? fm.createDirectory(at: conversionDir, withIntermediateDirectories: true)

        var from = 0
        var totalConverted = 0
        var totalReused = 0
        var batches = 0
        var finishedAll = false
        let maxBatches = 30

        while batches < maxBatches {
            guard isQueueIdle() else {
                if totalConverted > 0 {
                    log("🔥 后台预转译让出：\(fileName) 已转换 \(totalConverted) 个类，复用 \(totalReused) 个")
                }
                return
            }
            batches += 1

            let payload: [String: Any] = [
                "command": "convertAhead",
                "jar": jarURL.path,
                "conversionCache": conversionDir.path,
                "spiders": spiders,
                "from": from,
                "batch": 10,
                "limit": 300
            ]
            guard let payloadData = try? JSONSerialization.data(withJSONObject: payload),
                  let payloadJSON = String(data: payloadData, encoding: .utf8) else {
                break
            }

            let rawResponse: String? = resources.withCString { resPtr in
                payloadJSON.withCString { cmdPtr in
                    guard let outPtr = nativeRuntimeRequest(resPtr, cmdPtr) else { return nil }
                    defer { free(outPtr) }
                    return String(cString: outPtr)
                }
            }
            guard let rawResponse,
                  let respData = rawResponse.data(using: .utf8),
                  let envelope = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                  let result = envelope["result"] as? [String: Any] else {
                break
            }

            let converted = (result["converted"] as? NSNumber)?.intValue ?? 0
            let reused = (result["reused"] as? NSNumber)?.intValue ?? 0
            let next = (result["next"] as? NSNumber)?.intValue ?? from
            let done = (result["done"] as? Bool) ?? false
            let stopped = (result["stopped"] as? String) ?? ""

            totalConverted += converted
            totalReused += reused

            if done {
                finishedAll = true
                break
            }
            if !stopped.isEmpty || next <= from {
                break
            }
            from = next
        }

        if finishedAll {
            warmLock.lock()
            convertedAheadJars.insert(fileName)
            warmLock.unlock()
        }
        if totalConverted > 0 {
            log("🔥 后台预转译完成：\(fileName) 新增转换 \(totalConverted) 个类，复用 \(totalReused) 个")
        }
    }

    @discardableResult
    public func warmAsync() -> Bool {
        warmLock.lock()
        if isWarming {
            warmLock.unlock()
            return false
        }
        isWarming = true
        warmLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            defer {
                self.warmLock.lock()
                self.isWarming = false
                self.warmLock.unlock()
            }
            self.runWarm()
        }
        return true
    }

    /// HotSpot 21 Worker 就绪后在后台静默预热最近使用的 1 个本地已缓存 JAR 源（绝不发起网络下载）。
    public func prewarmRecentRuntimeAsync(delay: TimeInterval = 0.8, publicBase: String, token: String) {
        guard isAvailable, !jvmFailed, autoPrewarmEnabled else { return }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self, self.isAvailable, !self.jvmFailed, self.autoPrewarmEnabled, self.isQueueIdle() else {
                return
            }
            let recent = self.sortedRecentSources()
            guard let target = recent.first(where: { entry in
                let rawSpider = (entry["spider"] ?? entry["jar"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let api = (entry["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return !rawSpider.isEmpty && api.hasPrefix("csp_") && self.existingCachedJarURL(raw: rawSpider) != nil
            }) else {
                return
            }
            let key = (target["key"] ?? target["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let api = (target["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.log("🔥 后台预热最近常用源运行时：key=\(key) api=\(api)")
            var homeQuery = target
            homeQuery.removeValue(forKey: "lastUsed")
            homeQuery["pg"] = "1"
            let _ = self.handleT4(query: homeQuery, publicBase: publicBase, token: token)
        }
    }

    private func sortedRecentSources() -> [[String: String]] {
        guard let data = try? Data(contentsOf: sourcesFile),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] else {
            return []
        }
        return dict.values.sorted { lhs, rhs in
            let l = Int(lhs["lastUsed"] ?? "0") ?? 0
            let r = Int(rhs["lastUsed"] ?? "0") ?? 0
            return l > r
        }
    }

    private func runWarm() {
        guard isAvailable else { return }
        let entries = Array(sortedRecentSources().prefix(2))
        for var entry in entries {
            entry.removeValue(forKey: "lastUsed")
            guard waitIdle(seconds: 20) else { continue }
            var homeQuery = entry
            homeQuery["pg"] = "1"
            let _ = executeSpiderRequest(query: homeQuery, publicBase: "", token: "")
            guard waitIdle(seconds: 20) else { continue }
            var searchQuery = entry
            searchQuery["wd"] = "测试"
            searchQuery["pg"] = "1"
            let (status, _) = executeSpiderRequest(query: searchQuery, publicBase: "", token: "")
            if (200..<300).contains(status), let api = entry["api"]?.trimmingCharacters(in: .whitespacesAndNewlines), !api.isEmpty {
                let tKey = Self.timeoutKey(api: api, query: entry)
                stateLock.lock()
                loadedAPIs.insert(tKey)
                stateLock.unlock()
            }
        }
    }

    private func waitIdle(seconds: TimeInterval) -> Bool {
        let deadline = Date().timeIntervalSince1970 + seconds
        while Date().timeIntervalSince1970 < deadline {
            stateLock.lock()
            let active = queueStats.active
            stateLock.unlock()
            if active == 0 { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    // MARK: - 单次请求执行

    private enum NativeInvokeResult {
        case response(String)
        case timedOut
        case cancelled
    }

    private func executeSpiderRequest(
        query: [String: String],
        publicBase: String,
        token: String,
        shouldCancel: (() -> Bool)? = nil
    ) -> (status: Int, body: Data) {
        let started = Date().timeIntervalSince1970
        guard isAvailable else {
            let err = "本机 TVBox 运行时缺少 AppleRuntime 资源（JavaHost 或 lib/lib/modules）"
            recordMetric(query: query, success: false, elapsed: Date().timeIntervalSince1970 - started, error: err)
            return (503, Self.jsonData(["error": err]))
        }

        let api = (query["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard api.hasPrefix("csp_") else {
            return (400, Self.jsonData(["error": "不支持的 api：\(api)"]))
        }
        let sourceLabel = (query["key"]?.isEmpty == false ? query["key"]! : api)
        let action: String = {
            if let play = query["play"], !play.isEmpty { return "play" }
            if let ids = query["ids"], !ids.isEmpty { return "detail" }
            if let wd = query["wd"], !wd.isEmpty { return "search(\(wd.prefix(24)))" }
            if let t = query["t"], !t.isEmpty { return "category(\(t))" }
            return "home"
        }()

        let timeout = effectiveTimeout(for: query, api: api)
        log("➡️ 请求开始 [\(action)] key=\(sourceLabel) api=\(api) timeout=\(Int(timeout))s")

        let rawSpider = (query["spider"] ?? query["jar"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let needsDownload = existingCachedJarURL(raw: rawSpider) == nil
        stateLock.lock()
        activePhase = needsDownload ? "downloading_jar" : (jvmStarted ? "running" : "starting_jvm")
        activeSourceKey = sourceLabel
        activeStartedAt = started
        stateLock.unlock()

        defer {
            stateLock.lock()
            if queueStats.active <= 1 {
                activePhase = "idle"
                activeSourceKey = ""
                activeSiteDirPath = ""
                activeStartedAt = 0
            }
            stateLock.unlock()
        }

        let jarPath: URL
        do {
            jarPath = try resolveJar(raw: rawSpider)
        } catch {
            let msg = error.localizedDescription
            log("❌ JAR 解析失败 [\(action)] key=\(sourceLabel)：\(msg)")
            recordMetric(query: query, success: false, elapsed: Date().timeIntervalSince1970 - started, error: msg)
            return (502, Self.jsonData(["error": msg]))
        }

        recordSource(query: query)

        let jarHash = Self.sha256Hex(jarPath.lastPathComponent)
        let tKey = Self.timeoutKey(api: api, query: query)
        var lastEnvelope: [String: Any]?

        for attempt in 0...1 {
            stateLock.lock()
            let generation = runtimeGenerations[jarHash] ?? 0
            stateLock.unlock()

            let rid = (query["rid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let requestID = rid.isEmpty ? UUID().uuidString : rid
            let payload = buildInputPayload(
                query: query,
                api: api,
                jarPath: jarPath,
                requestID: requestID,
                deadline: Int(timeout),
                runtimeGeneration: generation
            )
            let siteDirPath = (payload["cache"] as? String) ?? ""
            if !siteDirPath.isEmpty {
                let staleProgress = URL(fileURLWithPath: siteDirPath).appendingPathComponent("preparation-progress.json")
                try? FileManager.default.removeItem(at: staleProgress)
            }
            stateLock.lock()
            activePhase = jvmStarted ? "running" : "starting_jvm"
            activeSourceKey = sourceLabel
            activeSiteDirPath = siteDirPath
            activeStartedAt = started
            stateLock.unlock()

            guard let payloadData = try? JSONSerialization.data(withJSONObject: payload),
                  let payloadJSON = String(data: payloadData, encoding: .utf8) else {
                return (500, Self.jsonData(["error": "构造运行时请求 JSON 失败"]))
            }

            let invokeResult = invokeNative(json: payloadJSON, requestID: requestID, timeout: timeout, shouldCancel: shouldCancel)
            let rawResponse: String
            switch invokeResult {
            case .response(let text):
                rawResponse = text
            case .cancelled:
                log("🛑 客户端已断开，已主动取消请求 [\(action)] key=\(sourceLabel) id=\(requestID.prefix(8))")
                return (499, Data())
            case .timedOut:
                let msg = "插件请求超时（\(Int(timeout))s）"
                log("⏱ 请求超时 [\(action)] key=\(sourceLabel) api=\(api) id=\(requestID.prefix(8))")
                recordMetric(query: query, success: false, elapsed: Date().timeIntervalSince1970 - started, error: msg)
                return (504, Self.jsonData(["error": msg]))
            }

            let elapsed = Date().timeIntervalSince1970 - started
            guard let envData = rawResponse.data(using: .utf8),
                  let envelope = try? JSONSerialization.jsonObject(with: envData) as? [String: Any] else {
                let msg = "JVM 返回非 JSON：\(String(rawResponse.prefix(200)))"
                log("❌ JVM 响应异常 [\(action)] key=\(sourceLabel) (\(String(format: "%.2fs", elapsed)))：\(msg)")
                recordMetric(query: query, success: false, elapsed: elapsed, error: msg)
                return (502, Self.jsonData(["error": msg]))
            }

            if let errorObj = envelope["error"] {
                let msg = "\(errorObj)"
                if attempt == 0 && Self.isBrokenRuntimeError(msg) {
                    log("♻️ 检测到运行时壳状态异常 [\(action)] key=\(sourceLabel) gen=\(generation)：\(String(msg.prefix(200)))，正在重置运行时并自动重试")
                    stateLock.lock()
                    activePhase = "recovering"
                    stateLock.unlock()

                    trimSync()

                    stateLock.lock()
                    let currentGen = runtimeGenerations[jarHash] ?? 0
                    if currentGen == generation {
                        runtimeGenerations[jarHash] = generation + 1
                    }
                    loadedAPIs.remove(tKey)
                    stateLock.unlock()

                    cacheLock.lock()
                    responseCache = responseCache.filter { $0.value.status == 200 }
                    cacheLock.unlock()
                    continue
                }
                log("❌ 插件返回错误 [\(action)] key=\(sourceLabel) (\(String(format: "%.2fs", elapsed)))：\(String(msg.prefix(300)))")
                recordMetric(query: query, success: false, elapsed: elapsed, error: msg.isEmpty ? "插件请求失败" : msg)
                return (502, Self.jsonData(["error": msg.isEmpty ? "插件请求失败" : msg]))
            }

            lastEnvelope = envelope
            break
        }

        let elapsed = Date().timeIntervalSince1970 - started
        guard let envelope = lastEnvelope else {
            let msg = "插件请求失败"
            recordMetric(query: query, success: false, elapsed: elapsed, error: msg)
            return (502, Self.jsonData(["error": msg]))
        }

        stateLock.lock()
        loadedAPIs.insert(tKey)
        if let wd = query["wd"], !wd.isEmpty {
            let prev = apiLatencyEMA[tKey] ?? 0
            apiLatencyEMA[tKey] = prev <= 0 ? elapsed : prev * 0.7 + elapsed * 0.3
        }
        stateLock.unlock()

        let resultValue = envelope["result"]
        let finalObject: Any
        if resultValue == nil || resultValue is NSNull {
            finalObject = [String: Any]()
        } else if let str = resultValue as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                finalObject = [String: Any]()
            } else if let strData = trimmed.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: strData) {
                finalObject = parsed
            } else {
                let msg = "插件返回非 JSON：\(String(trimmed.prefix(200)))"
                log("❌ 插件结果非 JSON [\(action)] key=\(sourceLabel) (\(String(format: "%.2fs", elapsed)))：\(msg)")
                recordMetric(query: query, success: false, elapsed: elapsed, error: msg)
                return (502, Self.jsonData(["error": msg]))
            }
        } else {
            finalObject = resultValue as Any
        }

        let rewritten = Self.rewriteLocalProxy(value: finalObject, publicBase: publicBase, token: token)
        recordMetric(query: query, success: true, elapsed: elapsed)
        scheduleIdleConvertAhead(jarURL: jarPath, api: api)
        guard JSONSerialization.isValidJSONObject(rewritten),
              let outData = try? JSONSerialization.data(withJSONObject: rewritten) else {
            log("✅ 请求完成 [\(action)] key=\(sourceLabel) (\(String(format: "%.2fs", elapsed))) bytes=2")
            return (200, Data("{}".utf8))
        }
        log("✅ 请求完成 [\(action)] key=\(sourceLabel) (\(String(format: "%.2fs", elapsed))) bytes=\(outData.count)")
        return (200, outData)
    }

    private func invokeNative(
        json: String,
        requestID: String,
        timeout: TimeInterval,
        shouldCancel: (() -> Bool)? = nil
    ) -> NativeInvokeResult {
        let done = DispatchSemaphore(value: 0)
        var response: String?
        let resources = resourcePath

        TvboxLargeStackRunner.runAsync(name: "tvbox-req-\(requestID.prefix(8))") {
            let result: String? = resources.withCString { resPtr in
                json.withCString { reqPtr in
                    guard let outPtr = nativeRuntimeRequest(resPtr, reqPtr) else { return nil }
                    defer { free(outPtr) }
                    return String(cString: outPtr)
                }
            }
            response = result
            done.signal()
        }

        let deadline = Date().timeIntervalSince1970 + timeout
        while true {
            let remaining = deadline - Date().timeIntervalSince1970
            if remaining <= 0 {
                sendCancelCommand(requestID: requestID, resources: resources)
                return .timedOut
            }
            let slice = min(0.25, remaining)
            if done.wait(timeout: .now() + slice) == .success {
                if let response {
                    return .response(response)
                }
                return .timedOut
            }
            if shouldCancel?() == true {
                sendCancelCommand(requestID: requestID, resources: resources)
                return .cancelled
            }
        }
    }

    private func sendCancelCommand(requestID: String, resources: String) {
        let cancelJSON = "{\"command\":\"cancel\",\"request\":\"\(requestID)\"}"
        TvboxLargeStackRunner.runAsync(name: "tvbox-cancel-\(requestID.prefix(8))") {
            resources.withCString { resPtr in
                cancelJSON.withCString { cmdPtr in
                    if let ptr = nativeRuntimeRequest(resPtr, cmdPtr) { free(ptr) }
                }
            }
        }
    }

    private static func timeoutKey(api: String, query: [String: String]) -> String {
        let key = (query["key"] ?? query["siteKey"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(api)|\(key)"
    }

    private func effectiveTimeout(for query: [String: String], api: String) -> TimeInterval {
        if let raw = query["timeout"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let custom = Double(raw), custom > 0 {
            // 允许调用方（如详情页跨源探测）指定更短的超时，避免慢源长时间占用并发槽位。
            return max(3, min(150, custom))
        }
        if let wd = query["wd"], !wd.isEmpty {
            let tKey = Self.timeoutKey(api: api, query: query)
            stateLock.lock()
            let cold = !loadedAPIs.contains(tKey)
            let average = apiLatencyEMA[tKey] ?? 0
            stateLock.unlock()
            if cold || average <= 0 {
                // 冷启动搜索含首次 spider.init / 类加载，放宽至 60s。
                return 60
            }
            return max(25, min(45, average * 3))
        }
        if let ids = query["ids"], !ids.isEmpty { return 60 }
        if let play = query["play"], !play.isEmpty { return 60 }
        // 首页 / 分类：150s 会让单个卡死请求长期占用槽位；90s 足够覆盖慢站。
        return 90
    }

    private static func isBrokenRuntimeError(_ message: String) -> Bool {
        let lower = message.lowercased()
        if lower.contains("spider.init(") && lower.contains("is null") {
            return true
        }
        if lower.contains("nullpointerexception")
            && (lower.contains("com.github.catvod.crawler.spider") || lower.contains("spider.")) {
            return true
        }
        if lower.contains("noclassdeffounderror") || lower.contains("exceptionininitializererror") {
            return true
        }
        if lower.contains("classnotfoundexception")
            && (lower.contains("com.github.catvod.spider") || lower.contains("dexclassloader")) {
            return true
        }
        if lower.contains("illegalstateexception")
            && (lower.contains("closed") || lower.contains("classloader")) {
            return true
        }
        return false
    }

    private func buildInputPayload(query: [String: String], api: String, jarPath: URL, requestID: String, deadline: Int, runtimeGeneration: Int = 0) -> [String: Any] {
        let key = (query["key"] ?? query["siteKey"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawExt = query["ext"] ?? ""
        let ext = Self.prefetchXPathExtIfNeeded(api: api, ext: rawExt, deadline: deadline, cacheDir: extCacheDir)
        // 使用 JAR 文件名而非绝对路径做哈希，避免 iOS 覆盖安装导致容器 UUID 变更时转译缓存失效。
        let jarHash = Self.sha256Hex(jarPath.lastPathComponent)
        // 恢复时递增 runtime 代际键以强制 InProcessHost 重建全新 ClassLoader/SharedPluginRuntime，
        // 同时保持 runtimeCache 仍指向 runtimes/<jarHash>，继续复用已转译的 converted/ 缓存。
        let runtimeKey = runtimeGeneration == 0 ? jarHash : "\(jarHash)-g\(runtimeGeneration)"
        let sessionKey = "\(key)|\(api)|\(String(ext.prefix(200)))"
        let sessionID = String(Self.sha256Hex(sessionKey).prefix(32))

        let runtimeDir = runtimesDir.appendingPathComponent(jarHash, isDirectory: true)
        let siteDir = sitesDir.appendingPathComponent(Self.sanitize(key), isDirectory: true)
        try? FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)

        var params: [String: Any] = [:]
        if let play = query["play"], !play.isEmpty {
            stateLock.lock()
            let detailID = detailIDs[sessionID] ?? ""
            stateLock.unlock()
            params["play"] = play
            params["flag"] = query["flag"] ?? ""
            if !detailID.isEmpty {
                params["detailID"] = detailID
            }
        } else if let ids = query["ids"], !ids.isEmpty {
            params["ids"] = ids
            stateLock.lock()
            detailIDs[sessionID] = ids
            stateLock.unlock()
        } else if let wd = query["wd"], !wd.isEmpty {
            params["wd"] = wd
            params["pg"] = (query["pg"]?.isEmpty == false) ? query["pg"]! : "1"
        } else if let t = query["t"], !t.isEmpty {
            params["t"] = t
            params["pg"] = (query["pg"]?.isEmpty == false) ? query["pg"]! : "1"
        }

        return [
            "runtime": runtimeKey,
            "runtimeCache": runtimeDir.path,
            "jar": jarPath.path,
            "session": sessionID,
            "cache": siteDir.path,
            "key": key,
            "api": api,
            "ext": ext,
            "deadline": deadline,
            "request": requestID,
            "params": params
        ]
    }

    // MARK: - JAR 下载与 MD5 缓存

    private func existingCachedJarURL(raw: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.components(separatedBy: ";md5;")
        let urlString = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let digest: String = parts.count > 1
            ? parts[1].components(separatedBy: ";")[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            : ""
        guard !urlString.isEmpty else { return nil }
        let urlKey = String(Self.sha256Hex(urlString).prefix(16))
        let fileName = digest.isEmpty ? "\(urlKey).jar" : "\(urlKey)-\(String(digest.prefix(12))).jar"
        let target = jarsDir.appendingPathComponent(fileName)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 {
            return target
        }
        return nil
    }

    private static func githubRawFallbackURL(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://gh-proxy.com/", "https://mirror.ghproxy.com/", "https://ghproxy.net/"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            break
        }
        guard value.hasPrefix("https://github.com/") || value.hasPrefix("http://github.com/") else { return nil }
        guard let range = value.range(of: "/raw/") else { return nil }
        let ownerRepo = String(value[value.index(value.startIndex, offsetBy: "https://github.com/".count)..<range.lowerBound])
        let path = String(value[range.upperBound...])
        guard ownerRepo.split(separator: "/").count == 2 else { return nil }
        return "https://raw.githubusercontent.com/\(ownerRepo)/\(path)"
    }

    private func resolveJar(raw: String) throws -> URL {
        guard !raw.isEmpty else {
            throw NSError(domain: "TvboxRuntime", code: 1, userInfo: [NSLocalizedDescriptionKey: "请求缺少 spider/jar 地址"])
        }
        let parts = raw.components(separatedBy: ";md5;")
        let urlString = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let digest: String = parts.count > 1
            ? parts[1].components(separatedBy: ";")[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            : ""

        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw NSError(domain: "TvboxRuntime", code: 2, userInfo: [NSLocalizedDescriptionKey: "不支持的 JAR 地址：\(urlString)"])
        }

        let urlKey = String(Self.sha256Hex(urlString).prefix(16))
        let fileName = digest.isEmpty ? "\(urlKey).jar" : "\(urlKey)-\(String(digest.prefix(12))).jar"
        let target = jarsDir.appendingPathComponent(fileName)

        jarLock.lock()
        defer { jarLock.unlock() }

        let fm = FileManager.default
        if !digest.isEmpty, let existing = try? fm.contentsOfDirectory(at: jarsDir, includingPropertiesForKeys: nil) {
            for item in existing {
                let name = item.lastPathComponent
                // iOS 上 contentsOfDirectory 返回 /private/var/... 而 target 可能是 /var/...，必须按文件名比较以免误删缓存。
                if name.hasPrefix("\(urlKey)-") && name != fileName {
                    try? fm.removeItem(at: item)
                }
            }
            let legacy = jarsDir.appendingPathComponent("\(urlKey).jar")
            if fm.fileExists(atPath: legacy.path) {
                try? fm.removeItem(at: legacy)
            }
        }

        if let attrs = try? fm.attributesOfItem(atPath: target.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 {
            return target
        }

        let dlStarted = Date().timeIntervalSince1970
        log("⬇️ 开始下载 JAR：\(urlString)")
        var candidateURLs: [URL] = [url]
        // gh-proxy 等 GitHub 镜像的 TLS 偶发失败时，自动追加 raw.githubusercontent.com 直连兜底。
        if let fallback = Self.githubRawFallbackURL(urlString), fallback != urlString,
           let fallbackURL = URL(string: fallback) {
            candidateURLs.append(fallbackURL)
        }
        var downloadedData: Data?
        var downloadError: Error?
        let attempts = max(3, candidateURLs.count)
        for attempt in 1...attempts {
            let targetURL = candidateURLs[min(attempt - 1, candidateURLs.count - 1)]
            var request = URLRequest(url: targetURL)
            request.timeoutInterval = 60
            request.setValue("okhttp/4.12.0", forHTTPHeaderField: "User-Agent")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            let downloadSemaphore = DispatchSemaphore(value: 0)
            var attemptData: Data?
            var attemptError: Error?
            let task = urlSession.dataTask(with: request) { data, response, error in
                if let error {
                    attemptError = error
                } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    attemptError = NSError(domain: "TvboxRuntime", code: http.statusCode,
                                           userInfo: [NSLocalizedDescriptionKey: "下载 JAR 失败（HTTP \(http.statusCode)）"])
                } else if let data {
                    attemptData = data
                } else {
                    attemptError = NSError(domain: "TvboxRuntime", code: 3, userInfo: [NSLocalizedDescriptionKey: "下载 JAR 返回空内容"])
                }
                downloadSemaphore.signal()
            }
            task.resume()
            downloadSemaphore.wait()
            if let attemptError {
                downloadError = attemptError
                log("⚠️ JAR 下载失败（第 \(attempt)/\(attempts) 次，\(targetURL.host ?? "-")）：\(attemptError.localizedDescription)")
                if attempt < attempts {
                    Thread.sleep(forTimeInterval: 0.4)
                    continue
                }
            } else if let attemptData {
                downloadedData = attemptData
                downloadError = nil
                if attempt > 1 {
                    log("✅ JAR 重试下载成功（第 \(attempt) 次）：\(targetURL.host ?? "-")")
                }
                break
            }
        }
        if let downloadError { throw downloadError }
        guard let data = downloadedData else {
            throw NSError(domain: "TvboxRuntime", code: 3, userInfo: [NSLocalizedDescriptionKey: "下载 JAR 失败"])
        }
        guard data.count >= 1024 else {
            throw NSError(domain: "TvboxRuntime", code: 4, userInfo: [NSLocalizedDescriptionKey: "JAR 内容过小：\(data.count) 字节"])
        }
        guard data.count <= Self.maxJarBytes else {
            throw NSError(domain: "TvboxRuntime", code: 5, userInfo: [NSLocalizedDescriptionKey: "JAR 体积超过 64 MB 上限"])
        }
        if !digest.isEmpty {
            let actual = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if actual != digest {
                NSLog("[TvboxRuntime] JAR md5 不一致：%@ 声明=%@ 实际=%@", urlString, digest, actual)
            }
        }

        let tempURL = target.appendingPathExtension("part")
        try data.write(to: tempURL, options: .atomic)
        if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
        try fm.moveItem(at: tempURL, to: target)
        log("📦 JAR 下载完成：\(target.lastPathComponent) (\(data.count) bytes, \(String(format: "%.2fs", Date().timeIntervalSince1970 - dlStarted)))")
        return target
    }

    // MARK: - 统计与源记录

    private func recordMetric(query: [String: String], success: Bool, elapsed: Double, error: String = "") {
        let name = (query["key"]?.isEmpty == false ? query["key"] : query["api"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
        recordEngineMetric(name: name, success: success, elapsed: elapsed, error: error)
    }

    internal func recordEngineMetric(name rawName: String, success: Bool, elapsed: Double, error: String = "") {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "unknown" : rawName
        let now = Date().timeIntervalSince1970
        var shouldSave = false

        stateLock.lock()
        var item = metrics[name] ?? TvboxSourceMetric(key: name)
        if success {
            item.success += 1
            item.totalLatency += elapsed
            item.lastLatency = (elapsed * 100).rounded() / 100
            item.lastError = ""
        } else {
            item.failure += 1
            item.lastError = String(error.prefix(200))
        }
        item.lastSeen = Int(now)
        metrics[name] = item
        if now - lastMetricsSave > 5 {
            lastMetricsSave = now
            shouldSave = true
        }
        let snapshot = shouldSave ? metrics : nil
        stateLock.unlock()

        if let snapshot {
            saveMetrics(snapshot)
        }
    }

    private func loadMetrics() {
        guard let data = try? Data(contentsOf: metricsFile),
              let decoded = try? JSONDecoder().decode([String: TvboxSourceMetric].self, from: data) else {
            return
        }
        metrics = decoded
    }

    private func saveMetrics(_ snapshot: [String: TvboxSourceMetric]) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        let temp = metricsFile.appendingPathExtension("tmp")
        try? data.write(to: temp, options: .atomic)
        try? FileManager.default.removeItem(at: metricsFile)
        try? FileManager.default.moveItem(at: temp, to: metricsFile)
    }

    private func recordSource(query: [String: String]) {
        let spider = (query["spider"] ?? query["jar"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let api = (query["api"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spider.isEmpty, api.hasPrefix("csp_") else { return }

        let now = Date().timeIntervalSince1970
        stateLock.lock()
        if now - lastSourceSave < 5 {
            stateLock.unlock()
            return
        }
        lastSourceSave = now
        stateLock.unlock()

        var dataDict: [String: [String: String]] = [:]
        if let raw = try? Data(contentsOf: sourcesFile),
           let parsed = try? JSONSerialization.jsonObject(with: raw) as? [String: [String: String]] {
            dataDict = parsed
        }
        let key = String(Self.sha256Hex(spider).prefix(16))
        dataDict[key] = [
            "spider": spider,
            "api": api,
            "key": (query["key"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            "ext": (query["ext"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            "lastUsed": String(Int(now))
        ]
        while dataDict.count > 6,
              let oldestKey = dataDict.min(by: {
                  (Int($0.value["lastUsed"] ?? "0") ?? 0) < (Int($1.value["lastUsed"] ?? "0") ?? 0)
              })?.key {
            dataDict.removeValue(forKey: oldestKey)
        }
        if let out = try? JSONSerialization.data(withJSONObject: dataDict) {
            let temp = sourcesFile.appendingPathExtension("tmp")
            try? out.write(to: temp, options: .atomic)
            try? FileManager.default.removeItem(at: sourcesFile)
            try? FileManager.default.moveItem(at: temp, to: sourcesFile)
        }
    }

    // MARK: - 工具方法

    private static func responseCacheKey(query: [String: String], publicBase: String) -> String {
        let spider = (query["spider"] ?? query["jar"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPagedAction = !(query["wd"] ?? "").isEmpty || !(query["t"] ?? "").isEmpty
        let rawPg = (query["pg"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPg = (hasPagedAction && rawPg.isEmpty) ? "1" : rawPg
        let fields = ["api", "key", "ext", "ac", "t", "wd", "ids", "play", "flag"]
        let raw = fields.map { "\($0)=\(query[$0] ?? "")" }.joined(separator: "|")
            + "|spider=\(spider)|pg=\(normalizedPg)|base=\(publicBase)"
        return sha256Hex(raw)
    }

    private static func responseTTL(query: [String: String]) -> TimeInterval {
        if let play = query["play"], !play.isEmpty { return 60 }
        if let wd = query["wd"], !wd.isEmpty { return 300 }
        if let ids = query["ids"], !ids.isEmpty { return 600 }
        return 120
    }

    private static func rewriteLocalProxy(value: Any, publicBase: String, token: String) -> Any {
        guard !publicBase.isEmpty else { return value }
        if let dict = value as? [String: Any] {
            var next: [String: Any] = [:]
            for (k, v) in dict { next[k] = rewriteLocalProxy(value: v, publicBase: publicBase, token: token) }
            return next
        }
        if let arr = value as? [Any] {
            return arr.map { rewriteLocalProxy(value: $0, publicBase: publicBase, token: token) }
        }
        if let str = value as? String {
            for prefix in ["http://127.0.0.1:9978", "http://localhost:9978"] where str.hasPrefix(prefix) {
                var url = publicBase + "/upstream" + String(str.dropFirst(prefix.count))
                if !token.isEmpty {
                    let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
                    url += (url.contains("?") ? "&" : "?") + "token=\(encoded)"
                }
                return url
            }
        }
        return value
    }

    /// XPathFilter（csp_XPathFilter）的 ext 通常是远端 JSON 配置 URL。插件内部用 OkHttp 拉取一次，
    /// 网络偶发失败时不会重试，随后 homeContent 直接 NPE（this.b is null）。这里用宿主 URLSession
    /// 提前拉取并落盘缓存：成功则直接把 JSON 文本作为 ext 传入（XPath 支持非 http 时按 JSON 解析），
    /// 失败则优先回退上次成功的缓存，仍失败才把原始 URL 交给插件自行处理。
    private static func prefetchXPathExtIfNeeded(api: String, ext: String, deadline: Int, cacheDir: URL) -> String {
        guard api.caseInsensitiveCompare("csp_XPathFilter") == .orderedSame else { return ext }
        let trimmed = ext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") else { return ext }
        guard let url = URL(string: trimmed) else { return ext }
        let fm = FileManager.default
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let cacheFile = cacheDir.appendingPathComponent("\(sha256Hex(trimmed)).json")
        let now = Date()
        if let attrs = try? fm.attributesOfItem(atPath: cacheFile.path),
           let modified = attrs[.modificationDate] as? Date,
           now.timeIntervalSince(modified) < 86_400,
           let data = try? Data(contentsOf: cacheFile),
           let text = String(data: data, encoding: .utf8),
           !text.isEmpty {
            return text
        }
        let singleTimeout = max(3.0, min(8.0, Double(max(deadline, 10)) / 6.0))
        let session = URLSession(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = singleTimeout
            config.timeoutIntervalForResource = singleTimeout
            config.connectionProxyDictionary = [:]
            config.httpMaximumConnectionsPerHost = 2
            return config
        }())
        defer { session.finishTasksAndInvalidate() }
        for attempt in 1...3 {
            var request = URLRequest(url: url)
            request.timeoutInterval = singleTimeout
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")
            let semaphore = DispatchSemaphore(value: 0)
            var body: Data?
            var failure: Error?
            session.dataTask(with: request) { data, response, error in
                defer { semaphore.signal() }
                if let error { failure = error; return }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    failure = NSError(domain: "TvboxExt", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
                    return
                }
                body = data
            }.resume()
            _ = semaphore.wait(timeout: .now() + singleTimeout + 2)
            if let body, !body.isEmpty, body.count <= 2 * 1024 * 1024,
               (try? JSONSerialization.jsonObject(with: body)) != nil,
               let text = String(data: body, encoding: .utf8), !text.isEmpty {
                try? body.write(to: cacheFile, options: .atomic)
                return text
            }
            if failure != nil, attempt < 3 {
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
        if let data = try? Data(contentsOf: cacheFile),
           let text = String(data: data, encoding: .utf8), !text.isEmpty {
            return text
        }
        return ext
    }

    private static func sanitize(_ name: String) -> String {
        // JavaHost 运行在 sun.jnu.encoding=US-ASCII 的 JVM 中，Path.of(cache) 遇到中文等非 ASCII
        // 字符会抛 InvalidPathException（如 csp_xpath_大师兄 / 曼波动漫）。这里只保留 ASCII
        // 文件名安全字符，并在发生替换时追加原始 key 的短哈希，避免 "_" 折叠后不同源撞目录。
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let scalars = Array(name.unicodeScalars)
        let cleaned = scalars.map { allowed.contains($0) ? Character($0) : "_" }
        var result = String(cleaned.prefix(70))
        let changed = scalars.contains { !allowed.contains($0) }
        if changed {
            result += "-" + String(sha256Hex(name).prefix(12))
        }
        if result.isEmpty || result == "-" { result = "site" }
        return result
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func jsonData(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
    }
}
