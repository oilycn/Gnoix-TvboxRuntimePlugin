//
//  TvboxNodeHost.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  nodejs-mobile + 上游 Runtime/NodeHost 适配：在本机运行 CatPawOpen（猫源）Node bundle。
//  Node 在一个进程内只能启动一次；控制服务通过回环端口 + token 与宿主通信。
//

import CryptoKit
import Darwin
import Foundation

final class TvboxNodeHost: @unchecked Sendable {
    static let shared = TvboxNodeHost()

    struct Control: Codable {
        var port: Int?
        var token: String?
        var error: String?
    }

    private struct CachedBundle {
        let path: String
        let digest: String
        let apiURL: String
        let fetchedAt: Date
    }

    private let startLock = NSLock()
    private var control: Control?
    private var launchFailure: String?
    private var startAttempted = false
    private var nodeHandle: UnsafeMutableRawPointer?

    private let cacheLock = NSLock()
    private var bundleCache: [String: CachedBundle] = [:]
    private let bundleCacheTTL: TimeInterval = 3600
    private let maxBundleBytes = 32 * 1024 * 1024
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 16
        config.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: config)
    }

    var resourcePath: String { TvboxEmbeddedHost.shared.resourcePath }
    var rootDirectory: URL { TvboxEmbeddedHost.shared.storageRoot.appendingPathComponent("Node", isDirectory: true) }
    private var bundlesDirectory: URL { rootDirectory.appendingPathComponent("Bundles", isDirectory: true) }
    private var profilesDirectory: URL { rootDirectory.appendingPathComponent("Profiles", isDirectory: true) }
    private var controlFileURL: URL { rootDirectory.appendingPathComponent("control.json") }
    private var relistenFileURL: URL { rootDirectory.appendingPathComponent("relisten") }

    func nodeMobilePath() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let staged = ProcessInfo.processInfo.environment["GNOIX_NODE_STAGE_ROOT"], !staged.isEmpty {
            candidates.append(staged + "/NodeMobile.framework/NodeMobile")
        }
        candidates.append(resourcePath + "/Frameworks/NodeMobile.framework/NodeMobile")
        if let privateFW = Bundle.main.privateFrameworksURL {
            candidates.append(privateFW.appendingPathComponent("NodeMobile.framework/NodeMobile").path)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Frameworks/NodeMobile.framework/NodeMobile").path)
        let appexBundle = Bundle.main.bundleURL
        let appBundle = appexBundle.deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(appBundle.appendingPathComponent("Frameworks/NodeMobile.framework/NodeMobile").path)
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    var isAvailable: Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: resourcePath + "/NodeHost/main.mjs") else { return false }
        return nodeMobilePath() != nil
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        for dir in [rootDirectory, bundlesDirectory, profilesDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = rootDirectory
        try? mutable.setResourceValues(values)
    }

    /// Worker 进程只能 dlopen 自己容器内的动态库：把 NodeMobile.framework 通过 clonefile 暂存到 LP 容器。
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
        let sourceFramework = resourcePath + "/Frameworks/NodeMobile.framework"
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceFramework + "/NodeMobile") else {
            // 分发证书模式：framework 已在 Gnoix.app/Frameworks，无需暂存
            Self.stagePrepared = true
            return
        }
        let stageRoot = (lpHome as NSString).appendingPathComponent("Documents/GnoixWorkerStage/NodeRuntime")
        let stagedFramework = (stageRoot as NSString).appendingPathComponent("NodeMobile.framework")
        let marker = (stageRoot as NSString).appendingPathComponent(".version")
        let version = (try? String(contentsOfFile: resourcePath + "/node-runtime-version", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "node-mobile-26.13.0-tvbox.2"
        let current = (try? String(contentsOfFile: marker, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if current != version || !fm.fileExists(atPath: stagedFramework + "/NodeMobile") {
            try? fm.removeItem(atPath: stagedFramework)
            try? fm.createDirectory(atPath: stagedFramework, withIntermediateDirectories: true)
            let enumerator = fm.enumerator(atPath: sourceFramework)
            while let relative = enumerator?.nextObject() as? String {
                let src = (sourceFramework as NSString).appendingPathComponent(relative)
                let dst = (stagedFramework as NSString).appendingPathComponent(relative)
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
            try? version.write(toFile: marker, atomically: true, encoding: .utf8)
        }
        setenv("GNOIX_NODE_STAGE_ROOT", stageRoot, 1)
        Self.stagePrepared = true
    }

    // MARK: - 启动 Node

    private func startIfNeeded() throws -> Control {
        startLock.lock()
        defer { startLock.unlock() }
        if let control, control.port != nil, control.token != nil { return control }
        if let launchFailure { throw NSError(domain: "TvboxNode", code: 1, userInfo: [NSLocalizedDescriptionKey: launchFailure]) }
        if startAttempted, let control, let error = control.error {
            throw NSError(domain: "TvboxNode", code: 2, userInfo: [NSLocalizedDescriptionKey: error])
        }
        startAttempted = true
        do {
            let launched = try launchNode()
            if let error = launched.error, !error.isEmpty {
                launchFailure = error
                throw NSError(domain: "TvboxNode", code: 3, userInfo: [NSLocalizedDescriptionKey: error])
            }
            control = launched
            return launched
        } catch {
            launchFailure = error.localizedDescription
            throw error
        }
    }

    private func launchNode() throws -> Control {
        prepareWorkerStageIfNeeded()
        ensureDirectories()
        guard let mobilePath = nodeMobilePath() else {
            throw NSError(domain: "TvboxNode", code: 10, userInfo: [NSLocalizedDescriptionKey: "未找到 NodeMobile 运行时"])
        }
        guard let handle = dlopen(mobilePath, RTLD_NOW) else {
            let reason = dlerror().map { String(cString: $0) } ?? "dlopen 失败"
            throw NSError(domain: "TvboxNode", code: 11, userInfo: [NSLocalizedDescriptionKey: "加载 NodeMobile 失败：\(reason)"])
        }
        guard let symbol = dlsym(handle, "node_start") else {
            throw NSError(domain: "TvboxNode", code: 12, userInfo: [NSLocalizedDescriptionKey: "NodeMobile 缺少 node_start 符号"])
        }
        nodeHandle = handle
        typealias NodeStart = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
        let nodeStart = unsafeBitCast(symbol, to: NodeStart.self)
        let mainScript = resourcePath + "/NodeHost/main.mjs"
        guard FileManager.default.fileExists(atPath: mainScript) else {
            throw NSError(domain: "TvboxNode", code: 13, userInfo: [NSLocalizedDescriptionKey: "缺少 NodeHost/main.mjs"])
        }
        let controlPath = controlFileURL.path
        let relistenPath = relistenFileURL.path
        try? FileManager.default.removeItem(at: controlFileURL)
        FileManager.default.createFile(atPath: relistenPath, contents: nil)

        let arguments = ["node", mainScript, controlPath, relistenPath]
        let thread = Thread { [weak self] in
            let strings = arguments.map { Array($0.utf8CString) }
            let total = strings.reduce(0) { $0 + $1.count }
            let block = UnsafeMutablePointer<CChar>.allocate(capacity: max(1, total))
            var argv: [UnsafeMutablePointer<CChar>?] = []
            var offset = 0
            for string in strings {
                (block + offset).initialize(from: string, count: string.count)
                argv.append(block + offset)
                offset += string.count
            }
            argv.append(nil)
            let status = argv.withUnsafeMutableBufferPointer { nodeStart(Int32(arguments.count), $0.baseAddress) }
            let stopped = Control(port: nil, token: nil, error: "Node 运行时已退出（status \(status)），请重启 App 后重试")
            if let data = try? JSONEncoder().encode(stopped) {
                try? data.write(to: URL(fileURLWithPath: controlPath), options: .atomic)
            }
            self?.markStopped(stopped)
        }
        thread.name = "nodejs"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 2 << 20
        thread.start()

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let data = try? Data(contentsOf: controlFileURL),
               let parsed = try? JSONDecoder().decode(Control.self, from: data) {
                if let error = parsed.error, !error.isEmpty {
                    throw NSError(domain: "TvboxNode", code: 14, userInfo: [NSLocalizedDescriptionKey: error])
                }
                if let port = parsed.port, port > 0, let token = parsed.token, !token.isEmpty {
                    return parsed
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NSError(domain: "TvboxNode", code: 15, userInfo: [NSLocalizedDescriptionKey: "Node 运行环境启动超时"])
    }

    private func markStopped(_ stopped: Control) {
        startLock.lock()
        control = stopped
        launchFailure = stopped.error
        startLock.unlock()
    }

    private func rawControlFromFile() -> Control? {
        guard let data = try? Data(contentsOf: controlFileURL),
              let parsed = try? JSONDecoder().decode(Control.self, from: data) else { return nil }
        return parsed
    }

    private func relistenIfPossible(stale: Control) -> Control? {
        let deadline = Date().addingTimeInterval(5)
        if let existing = rawControlFromFile(), existing.port != nil, existing.port != stale.port,
           existing.token != nil {
            return existing
        }
        if let handle = try? FileHandle(forWritingTo: relistenFileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("\n".utf8))
            try? handle.close()
        }
        while Date() < deadline {
            if let fresh = rawControlFromFile(), fresh.port != nil, fresh.port != stale.port, fresh.token != nil {
                startLock.lock()
                control = fresh
                startLock.unlock()
                return fresh
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    // MARK: - bundle 下载

    func fetchBundle(urlString: String, timeout: TimeInterval = 20) throws -> (path: String, digest: String, apiURL: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let inputURL = URL(string: trimmed) ?? URL(string: trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? trimmed),
              let scheme = inputURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw NSError(domain: "TvboxNode", code: 20, userInfo: [NSLocalizedDescriptionKey: "无效的 CatPawOpen bundle 地址：\(trimmed)"])
        }
        var bundleURL = inputURL
        if inputURL.path.lowercased().hasSuffix(".js.md5") {
            // 校验文件存在时，实际 bundle 是去掉 .md5 的地址
            bundleURL = inputURL.deletingPathExtension()
        }
        let apiURL = bundleURL.absoluteString
        let now = Date()
        cacheLock.lock()
        if let cached = bundleCache[apiURL],
           now.timeIntervalSince(cached.fetchedAt) < bundleCacheTTL,
           FileManager.default.fileExists(atPath: cached.path) {
            cacheLock.unlock()
            return (cached.path, cached.digest, cached.apiURL)
        }
        cacheLock.unlock()

        var output: Data?
        var failure: Error?
        for attempt in 1...3 {
            var request = URLRequest(url: bundleURL)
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
                    attemptError = NSError(domain: "TvboxNode", code: http.statusCode,
                                           userInfo: [NSLocalizedDescriptionKey: "下载 CatPawOpen bundle 失败（HTTP \(http.statusCode)）"])
                    return
                }
                guard let data else {
                    attemptError = NSError(domain: "TvboxNode", code: 21, userInfo: [NSLocalizedDescriptionKey: "下载 CatPawOpen bundle 返回空内容"])
                    return
                }
                attemptData = data
            }
            task.resume()
            let deadline = Date().addingTimeInterval(max(10, timeout) + 5)
            while semaphore.wait(timeout: .now() + 0.25) == .timedOut {
                if Date() >= deadline {
                    task.cancel()
                    attemptError = NSError(domain: "TvboxNode", code: 22, userInfo: [NSLocalizedDescriptionKey: "下载 CatPawOpen bundle 超时"])
                    break
                }
            }
            if let attemptError {
                failure = attemptError
                TvboxEmbeddedHost.shared.appendDiagnosticLog("⚠️ Node bundle 下载失败（第 \(attempt)/3 次）：\(attemptError.localizedDescription)")
                if attempt < 3 { Thread.sleep(forTimeInterval: 0.5); continue }
            } else if let attemptData, !attemptData.isEmpty {
                output = attemptData
                failure = nil
                break
            }
        }
        if let failure { throw failure }
        guard let data = output, !data.isEmpty else {
            throw NSError(domain: "TvboxNode", code: 23, userInfo: [NSLocalizedDescriptionKey: "CatPawOpen bundle 内容为空"])
        }
        guard data.count <= maxBundleBytes else {
            throw NSError(domain: "TvboxNode", code: 24, userInfo: [NSLocalizedDescriptionKey: "CatPawOpen bundle 超过 32 MB 上限"])
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        ensureDirectories()
        let bundlePath = bundlesDirectory.appendingPathComponent("\(digest).js").path
        if !FileManager.default.fileExists(atPath: bundlePath) {
            try data.write(to: URL(fileURLWithPath: bundlePath), options: .atomic)
        }
        cacheLock.lock()
        bundleCache[apiURL] = CachedBundle(path: bundlePath, digest: digest, apiURL: apiURL, fetchedAt: Date())
        cacheLock.unlock()
        return (bundlePath, digest, apiURL)
    }

    func profileDirectory(bundleAPI: String, origin: String) -> URL {
        ensureDirectories()
        let key = Self.sha256Hex("\(bundleAPI)\n\(origin)")
        let dir = profilesDirectory.appendingPathComponent(key, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 调用 Node Host

    private func sendControl(_ object: [String: Any], control: Control, timeout: TimeInterval) -> [String: Any]? {
        guard let port = control.port, let token = control.token,
              let url = URL(string: "http://127.0.0.1:\(port)/call") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue(token, forHTTPHeaderField: "x-yingxia-token")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        request.httpBody = body
        let semaphore = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        session.dataTask(with: request) { data, _, _ in
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = obj
            }
            semaphore.signal()
        }.resume()
        if semaphore.wait(timeout: .now() + timeout + 2) == .timedOut { return nil }
        return result
    }

    func cancel(operationID: String) {
        guard !operationID.isEmpty else { return }
        startLock.lock()
        let current = control
        let attempted = startAttempted
        startLock.unlock()
        guard attempted, let current else { return }
        _ = sendControl(["sourceOperation": "cancel", "operationId": operationID], control: current, timeout: 2)
    }

    func trim() {
        guard let current = try? startIfNeeded() else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = self.sendControl(["trim": true], control: current, timeout: 5)
        }
    }

    /// 同步返回 NodeHost `/call` 的原始 JSON 响应体；超时/取消返回对应错误。
    func call(
        bundlePath: String,
        api: String,
        profile: URL,
        params: [String: String],
        operationID: String,
        timeout: TimeInterval,
        shouldCancel: (() -> Bool)?
    ) -> (data: Data?, errorMessage: String?, cancelled: Bool, timedOut: Bool) {
        var current: Control
        do {
            current = try startIfNeeded()
        } catch {
            return (nil, error.localizedDescription, false, false)
        }
        let input: [String: Any] = [
            "operationId": operationID,
            "bundle": bundlePath,
            "api": api,
            "settings": "",
            "profile": profile.path,
            "cloudAccounts": "",
            "proxy": NSNull(),
            "params": params,
            "drives": [String: String]()
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: input) else {
            return (nil, "构造 Node 请求失败", false, false)
        }

        func post(_ control: Control) -> (Data?, Error?) {
            guard let port = control.port, let token = control.token,
                  let url = URL(string: "http://127.0.0.1:\(port)/call") else {
                return (nil, NSError(domain: "TvboxNode", code: 30, userInfo: [NSLocalizedDescriptionKey: "Node 控制端口不可用"]))
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = timeout + 12
            request.setValue(token, forHTTPHeaderField: "x-yingxia-token")
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = bodyData
            let semaphore = DispatchSemaphore(value: 0)
            var data: Data?
            var error: Error?
            let task = session.dataTask(with: request) { responseData, response, responseError in
                if let responseError {
                    error = responseError
                } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    error = NSError(domain: "TvboxNode", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Node 控制服务 HTTP \(http.statusCode)"])
                } else {
                    data = responseData
                }
                semaphore.signal()
            }
            task.resume()
            let deadline = Date().addingTimeInterval(timeout + 8)
            while semaphore.wait(timeout: .now() + 0.25) == .timedOut {
                if shouldCancel?() == true {
                    task.cancel()
                    _ = sendControl(["sourceOperation": "cancel", "operationId": operationID], control: control, timeout: 2)
                    return (nil, nil)
                }
                if Date() >= deadline {
                    task.cancel()
                    _ = sendControl(["sourceOperation": "cancel", "operationId": operationID], control: control, timeout: 2)
                    return (nil, NSError(domain: "TvboxNode", code: 31, userInfo: [NSLocalizedDescriptionKey: "Node 请求超时"]))
                }
            }
            if let error { return (nil, error) }
            return (data, nil)
        }

        var (data, error) = post(current)
        if let urlError = error as? URLError,
           [.cannotConnectToHost, .networkConnectionLost, .timedOut].contains(urlError.code),
           let fresh = relistenIfPossible(stale: current) {
            current = fresh
            (data, error) = post(fresh)
        }
        if shouldCancel?() == true {
            _ = sendControl(["sourceOperation": "cancel", "operationId": operationID], control: current, timeout: 2)
            return (nil, nil, true, false)
        }
        if let error {
            let ns = error as NSError
            let timedOut = ns.domain == "TvboxNode" && ns.code == 31
            return (nil, error.localizedDescription, false, timedOut)
        }
        return (data, nil, false, false)
    }

    func clearStorage() {
        let fm = FileManager.default
        cacheLock.lock()
        bundleCache.removeAll()
        cacheLock.unlock()
        for dir in [bundlesDirectory, profilesDirectory] {
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in items { try? fm.removeItem(at: item) }
            }
        }
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
