//
//  TvboxPythonHost.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  内嵌 CPython 3.14 + 上游 PythonHost 适配：
//  - 负责 .py 脚本下载与按内容摘要缓存
//  - 维护每源 profile / session 目录
//  - 通过 8MB 大栈线程调用 ApplePython.c（TVPythonRequest）
//

import CryptoKit
import Foundation

@_silgen_name("TVPythonRequest")
private func nativePythonRequest(_ resourcePath: UnsafePointer<CChar>, _ requestJSON: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?

final class TvboxPythonHost: @unchecked Sendable {
    static let shared = TvboxPythonHost()

    private struct CachedScript {
        let path: String
        let digest: String
        let fetchedAt: Date
    }

    private let cacheLock = NSLock()
    private var scriptCache: [String: CachedScript] = [:]
    private let scriptCacheTTL: TimeInterval = 1800
    private let maxScriptBytes = 16 * 1024 * 1024
    private let session: URLSession
    private let startedLock = NSLock()
    private var started = false

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: config)
    }

    var resourcePath: String { TvboxEmbeddedHost.shared.resourcePath }
    var rootDirectory: URL { TvboxEmbeddedHost.shared.storageRoot.appendingPathComponent("Python", isDirectory: true) }
    private var scriptsDirectory: URL { rootDirectory.appendingPathComponent("Scripts", isDirectory: true) }
    private var sessionsDirectory: URL { rootDirectory.appendingPathComponent("Sessions", isDirectory: true) }
    private var profilesDirectory: URL { rootDirectory.appendingPathComponent("Profiles", isDirectory: true) }

    /// 插件内嵌 Frameworks（开发证书）或宿主展平后的 App/Frameworks（分发证书）存在，且 PythonHost 资源齐全。
    var isAvailable: Bool {
        let fm = FileManager.default
        let res = resourcePath
        guard fm.fileExists(atPath: res + "/PythonHost/host.py"),
              fm.fileExists(atPath: res + "/python/lib") else { return false }
        if let staged = ProcessInfo.processInfo.environment["GNOIX_PYTHON_STAGE_ROOT"], !staged.isEmpty,
           fm.fileExists(atPath: staged + "/Frameworks/Python.framework/Python") {
            return true
        }
        if fm.fileExists(atPath: res + "/Frameworks/Python.framework/Python") { return true }
        var candidates: [URL] = []
        if let privateFW = Bundle.main.privateFrameworksURL { candidates.append(privateFW) }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true))
        // LiveProcess.appex 位于 Gnoix.app/PlugIns/LiveProcess.appex
        let appexBundle = Bundle.main.bundleURL
        let appBundle = appexBundle.deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(appBundle.appendingPathComponent("Frameworks", isDirectory: true))
        for dir in candidates {
            if fm.fileExists(atPath: dir.appendingPathComponent("Python.framework/Python").path) {
                return true
            }
        }
        return false
    }

    var isStarted: Bool {
        startedLock.lock()
        defer { startedLock.unlock() }
        return started
    }

    private func markStarted() {
        startedLock.lock()
        started = true
        startedLock.unlock()
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        for dir in [rootDirectory, scriptsDirectory, sessionsDirectory, profilesDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = rootDirectory
        try? mutable.setResourceValues(values)
    }

    /// Worker (App Extension) 只能 mmap 自己容器内的 Mach-O；先将 Frameworks 通过 APFS clonefile 暂存到 LP 容器。
    private static let stageLock = NSLock()
    private static var stagePrepared = false

    private func prepareWorkerStageIfNeeded() {
        Self.stageLock.lock()
        defer { Self.stageLock.unlock() }
        if Self.stagePrepared { return }

        let env = ProcessInfo.processInfo.environment
        guard let lpHome = env["LP_HOME_PATH"], !lpHome.isEmpty else {
            Self.stagePrepared = true
            return
        }
        let sourceFrameworks = (resourcePath as NSString).appendingPathComponent("Frameworks")
        let fm = FileManager.default
        // 分发证书模式：插件 Frameworks 已展平到 Gnoix.app/Frameworks，直接走 app fallback，无需暂存。
        guard fm.fileExists(atPath: sourceFrameworks),
              fm.fileExists(atPath: sourceFrameworks + "/Python.framework/Python") else {
            Self.stagePrepared = true
            return
        }
        let stageRoot = (lpHome as NSString).appendingPathComponent("Documents/GnoixWorkerStage/PythonRuntime")
        let stagedFrameworks = (stageRoot as NSString).appendingPathComponent("Frameworks")
        let marker = (stageRoot as NSString).appendingPathComponent(".version")
        let version = (try? String(contentsOfFile: resourcePath + "/python-runtime-version", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "python-runtime"
        let currentMarker = (try? String(contentsOfFile: marker, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if currentMarker != version || !fm.fileExists(atPath: stagedFrameworks + "/Python.framework/Python") {
            try? fm.removeItem(atPath: stagedFrameworks)
            try? fm.createDirectory(atPath: stagedFrameworks, withIntermediateDirectories: true)
            let enumerator = fm.enumerator(atPath: sourceFrameworks)
            while let relative = enumerator?.nextObject() as? String {
                let src = (sourceFrameworks as NSString).appendingPathComponent(relative)
                let dst = (stagedFrameworks as NSString).appendingPathComponent(relative)
                let attrs = try? fm.attributesOfItem(atPath: src)
                let type = attrs?[.type] as? FileAttributeType
                if type == .typeDirectory {
                    try? fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
                } else if type == .typeSymbolicLink {
                    if let target = try? fm.destinationOfSymbolicLink(atPath: src) {
                        try? fm.removeItem(atPath: dst)
                        try? fm.createSymbolicLink(atPath: dst, withDestinationPath: target)
                    }
                } else if type == .typeRegular {
                    try? fm.removeItem(atPath: dst)
                    if clonefile(src, dst, 0) != 0 {
                        try? fm.copyItem(atPath: src, toPath: dst)
                    }
                }
            }
            // 占位可执行文件路径：CPython 用其所在目录解析 .fwork 的 Frameworks/... 路径。
            let placeholder = (stageRoot as NSString).appendingPathComponent("TvboxRuntimePlugin")
            if !fm.fileExists(atPath: placeholder) {
                fm.createFile(atPath: placeholder, contents: Data(), attributes: [.posixPermissions: 0o755])
            }
            try? version.write(toFile: marker, atomically: true, encoding: .utf8)
        }
        setenv("GNOIX_PYTHON_STAGE_ROOT", stageRoot, 1)
        Self.stagePrepared = true
    }

    /// 必须在 >= 8MB 栈线程调用（首次加载 Python.framework / 初始化解释器）。
    func requestOnCurrentThread(_ json: String) -> String? {
        markStarted()
        prepareWorkerStageIfNeeded()
        let resources = resourcePath
        return resources.withCString { resPtr in
            json.withCString { reqPtr in
                guard let outPtr = nativePythonRequest(resPtr, reqPtr) else { return nil }
                defer { free(outPtr) }
                return String(cString: outPtr)
            }
        }
    }

    func cancel(requestID: String) {
        guard isStarted, !requestID.isEmpty else { return }
        let json = "{\"command\":\"cancel\",\"request\":\(Self.jsonString(requestID))}"
        let resource = resourcePath
        TvboxLargeStackRunner.runAsync(name: "tvbox-py-cancel") { [weak self] in
            guard let self else { return }
            _ = self.requestOnCurrentThread(json)
            _ = resource
        }
    }

    func trimIfStarted() {
        guard isStarted else { return }
        TvboxLargeStackRunner.runAsync(name: "tvbox-py-trim") { [weak self] in
            guard let self else { return }
            _ = self.requestOnCurrentThread("{\"command\":\"trim\"}")
        }
    }

    func restart(profile: String) -> Bool {
        guard isStarted, !profile.isEmpty else { return false }
        let json = "{\"command\":\"restart\",\"profile\":\(Self.jsonString(profile))}"
        let output = TvboxLargeStackRunner.run(name: "tvbox-py-restart") { [weak self] in
            self?.requestOnCurrentThread(json)
        }
        return output?.contains("\"result\": true") == true || output?.contains("\"result\":true") == true
    }

    /// 下载并缓存 Python 脚本；同一 URL 5 分钟内复用，按内容 SHA-256 存盘，脚本更新会产生新 session。
    func fetchScript(urlString: String, timeout: TimeInterval = 20) throws -> (path: String, digest: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? trimmed
        guard let url = URL(string: trimmed) ?? URL(string: encoded),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw NSError(domain: "TvboxPython", code: 1, userInfo: [NSLocalizedDescriptionKey: "无效的 Python 脚本地址：\(trimmed)"])
        }
        let now = Date()
        cacheLock.lock()
        if let cached = scriptCache[trimmed],
           now.timeIntervalSince(cached.fetchedAt) < scriptCacheTTL,
           FileManager.default.fileExists(atPath: cached.path) {
            cacheLock.unlock()
            return (cached.path, cached.digest)
        }
        cacheLock.unlock()

        let data = try downloadScript(url: url, timeout: timeout)
        guard data.count >= 16 else {
            throw NSError(domain: "TvboxPython", code: 2, userInfo: [NSLocalizedDescriptionKey: "Python 脚本内容为空"])
        }
        guard data.count <= maxScriptBytes else {
            throw NSError(domain: "TvboxPython", code: 3, userInfo: [NSLocalizedDescriptionKey: "Python 脚本超过 \(maxScriptBytes / 1024 / 1024) MB 上限"])
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        ensureDirectories()
        let scriptPath = scriptsDirectory.appendingPathComponent("\(digest).py").path
        if !FileManager.default.fileExists(atPath: scriptPath) {
            try data.write(to: URL(fileURLWithPath: scriptPath), options: .atomic)
        }
        cacheLock.lock()
        scriptCache[trimmed] = CachedScript(path: scriptPath, digest: digest, fetchedAt: Date())
        cacheLock.unlock()
        return (scriptPath, digest)
    }

    private func downloadScript(url: URL, timeout: TimeInterval) throws -> Data {
        var failure: Error?
        for attempt in 1...3 {
            var request = URLRequest(url: url)
            request.timeoutInterval = max(10, timeout)
            request.setValue("okhttp/4.12.0", forHTTPHeaderField: "User-Agent")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            let semaphore = DispatchSemaphore(value: 0)
            var attemptData: Data?
            var attemptError: Error?
            let task = session.dataTask(with: request) { data, response, error in
                defer { semaphore.signal() }
                if let error { attemptError = error; return }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    attemptError = NSError(domain: "TvboxPython", code: http.statusCode,
                                           userInfo: [NSLocalizedDescriptionKey: "下载 Python 脚本失败（HTTP \(http.statusCode)）"])
                    return
                }
                guard let data else {
                    attemptError = NSError(domain: "TvboxPython", code: 4, userInfo: [NSLocalizedDescriptionKey: "下载 Python 脚本返回空内容"])
                    return
                }
                attemptData = data
            }
            task.resume()
            let deadline = Date().addingTimeInterval(max(10, timeout) + 5)
            while semaphore.wait(timeout: .now() + 0.25) == .timedOut {
                if Date() >= deadline {
                    task.cancel()
                    attemptError = NSError(domain: "TvboxPython", code: 5, userInfo: [NSLocalizedDescriptionKey: "下载 Python 脚本超时"])
                    break
                }
            }
            if let attemptError {
                failure = attemptError
                if attempt < 3 { Thread.sleep(forTimeInterval: 0.5); continue }
            } else if let attemptData {
                return attemptData
            }
        }
        throw failure ?? NSError(domain: "TvboxPython", code: 6, userInfo: [NSLocalizedDescriptionKey: "下载 Python 脚本失败"])
    }

    /// 源 profile 标识：与上游一致，由脚本地址、站点 key 与订阅 origin 决定。
    func profilePaths(scriptURL: String, key: String, origin: String, digest: String) -> (profileKey: String, session: String, cache: URL, profile: URL) {
        let identity = "\(scriptURL)\n\(key)\n\(scriptURL)\n\(origin)"
        let profileKey = Self.sha256Hex(identity)
        let session = "\(profileKey)-\(digest)"
        ensureDirectories()
        let cache = sessionsDirectory.appendingPathComponent(session, isDirectory: true)
        let profile = profilesDirectory.appendingPathComponent(profileKey, isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        return (profileKey, session, cache, profile)
    }

    func clearStorage() {
        trimIfStarted()
        let fm = FileManager.default
        cacheLock.lock()
        scriptCache.removeAll()
        cacheLock.unlock()
        for dir in [scriptsDirectory, sessionsDirectory, profilesDirectory] {
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in items { try? fm.removeItem(at: item) }
            }
        }
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func jsonString(_ text: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [text]),
           let json = String(data: data, encoding: .utf8),
           json.count >= 2 {
            return String(json.dropFirst().dropLast())
        }
        return "\"\""
    }
}
