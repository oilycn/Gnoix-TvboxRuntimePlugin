//
//  TvboxLoopbackHTTPServer.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  纯 POSIX BSD Socket 本机回环 HTTP/1.1 服务器：
//  - 仅绑定 127.0.0.1（不触发 iOS 本地网络权限弹窗）
//  - 对齐 scripts/yingmu_bridge/bridge.py 的全部端点（/health、/t4、/batch、/warm、/metrics、/metrics/reset、/upstream/*）
//

import Darwin
import Foundation
import Security

public final class TvboxLoopbackHTTPServer: @unchecked Sendable {
    public static let shared = TvboxLoopbackHTTPServer()

    public private(set) var authToken: String
    private var writesHostUserDefaults = true
    private static let localAPIBaseURLKey = "TvboxRuntime.LocalAPIBaseURL"
    private static let localAPITokenKey = "TvboxRuntime.LocalAPIToken"

    private let lifecycleLock = NSLock()
    private let stateLock = NSLock()
    private let host: TvboxEmbeddedHost
    private var listenFD: Int32 = -1
    private var _port: UInt16 = 0
    private var _baseURLString: String?
    private var running = false
    private var manuallyStopped = false
    private var generation: UInt64 = 0
    private var preferredPort: UInt16 = 9981
    private var onRebound: ((UInt16) -> Void)?
    private let acceptQueue = DispatchQueue(label: "tvbox.http.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "tvbox.http.client", qos: .userInitiated, attributes: .concurrent)
    private let recoveryQueue = DispatchQueue(label: "tvbox.http.recovery", qos: .userInitiated)

    public var port: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _port
    }

    public var baseURLString: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _baseURLString
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running && listenFD >= 0 && _port > 0
    }

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 2 * 1024 * 1024

    private init(host: TvboxEmbeddedHost = .shared) {
        self.host = host
        self.authToken = Self.generateToken(byteCount: 16)
    }

    public func configureWorker(authToken: String?, writesHostUserDefaults: Bool) {
        stateLock.lock()
        if let authToken, !authToken.isEmpty {
            self.authToken = authToken
        }
        self.writesHostUserDefaults = writesHostUserDefaults
        stateLock.unlock()
    }

    public func setOnReboundHandler(_ handler: ((UInt16) -> Void)?) {
        stateLock.lock()
        self.onRebound = handler
        stateLock.unlock()
    }

    public func start(preferredPort: UInt16 = 9981) -> Bool {
        ensureRunning(preferredPort: preferredPort)
    }

    /// 探测本机回环监听套接字是否仍然存活；若因 iOS 长时间熄屏/挂起被内核回收则自动重建。
    /// 注意：锁顺序固定为 lifecycleLock -> stateLock，不在持有 stateLock 时执行探活或 close。
    @discardableResult
    public func ensureRunning(preferredPort: UInt16? = nil) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let targetPort: UInt16
        stateLock.lock()
        if let preferredPort, preferredPort > 0 {
            self.preferredPort = preferredPort
        }
        targetPort = self.preferredPort
        let currentRunning = running
        let currentFD = listenFD
        let currentPort = _port
        stateLock.unlock()

        if currentRunning && currentFD >= 0 && currentPort > 0 {
            if Self.probeListeningSocket(port: currentPort, timeoutMs: 250) {
                return true
            }
            host.appendDiagnosticLog("⚠️ 本机回环 HTTP 服务探活失败（127.0.0.1:\(currentPort)），准备重建监听套接字")
        }

        // 先失效旧代际并关闭旧监听套接字，避免旧端口占用或旧 acceptLoop 误清状态。
        stateLock.lock()
        let oldFD = listenFD
        listenFD = -1
        running = false
        _baseURLString = nil
        _port = 0
        generation &+= 1
        let newGeneration = generation
        stateLock.unlock()

        if oldFD >= 0 {
            Darwin.close(oldFD)
        }

        // 优先重试原定端口（首绑失败后短暂等待 50ms 再试一次），仍失败再回退随机可用端口。
        var bound = createAndBindSocket(preferredPort: targetPort)
        if bound == nil && targetPort > 0 {
            Thread.sleep(forTimeInterval: 0.05)
            bound = createAndBindSocket(preferredPort: targetPort)
        }
        if bound == nil {
            bound = createAndBindSocket(preferredPort: 0)
        }
        guard let (fd, actualPort) = bound else {
            host.appendDiagnosticLog("❌ 启动/重建本机 HTTP 服务失败：无法绑定 127.0.0.1（目标端口 \(targetPort)）")
            NSLog("[TvboxRuntime] 启动本机 HTTP 服务失败：无法绑定 127.0.0.1")
            return false
        }

        let newBaseURL = "http://127.0.0.1:\(actualPort)"
        stateLock.lock()
        self.manuallyStopped = false
        self.listenFD = fd
        self._port = actualPort
        self._baseURLString = newBaseURL
        self.running = true
        let shouldWriteDefaults = self.writesHostUserDefaults
        let currentToken = self.authToken
        let reboundHandler = self.onRebound
        stateLock.unlock()

        if shouldWriteDefaults {
            UserDefaults.standard.set(newBaseURL, forKey: Self.localAPIBaseURLKey)
            UserDefaults.standard.set(currentToken, forKey: Self.localAPITokenKey)
        }

        let actionLabel = (currentRunning || oldFD >= 0) ? "已重建" : "已启动"
        host.appendDiagnosticLog("🌐 本机 HTTP 服务\(actionLabel)：\(newBaseURL) (gen=\(newGeneration))")
        NSLog("[TvboxRuntime] 本机 HTTP 服务%@：%@", actionLabel, newBaseURL)

        reboundHandler?(actualPort)

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd, generation: newGeneration)
        }
        return true
    }

    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        stateLock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        manuallyStopped = true
        _baseURLString = nil
        _port = 0
        generation &+= 1
        stateLock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private static func probeListeningSocket(port: UInt16, timeoutMs: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        while true {
            let pr = Darwin.poll(&pfd, 1, timeoutMs)
            if pr < 0 && errno == EINTR { continue }
            guard pr > 0 else { return false }
            break
        }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else {
            return false
        }
        return soError == 0
    }

    private static func applyClientTimeouts(fd: Int32, readSeconds: Int = 15, writeSeconds: Int = 30) {
        var rcvTimeout = timeval(tv_sec: readSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
        var sndTimeout = timeval(tv_sec: writeSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private func createAndBindSocket(preferredPort: UInt16) -> (Int32, UInt16)? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = preferredPort.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            return nil
        }

        guard Darwin.listen(fd, 128) == 0 else {
            Darwin.close(fd)
            return nil
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &addrLen)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(fd)
            return nil
        }
        return (fd, UInt16(bigEndian: boundAddr.sin_port))
    }

    private func acceptLoop(listenFD: Int32, generation: UInt64) {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                let err = errno
                // 客户端瞬时中止/唤醒中断：绝不能退出监听循环。
                if err == EINTR || err == ECONNABORTED || err == ECONNRESET || err == EPROTO || err == EAGAIN || err == EWOULDBLOCK {
                    continue
                }
                // 临时资源紧张：短暂退避后继续接受连接。
                if err == EMFILE || err == ENFILE || err == ENOBUFS || err == ENOMEM {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                // 监听套接字已失效（如 iOS 长时间休眠回收 fd）：仅在仍是当前代际时清理状态并触发自动重建。
                var shouldCloseFD = false
                var shouldRebind = false
                var targetPort: UInt16 = 9981
                stateLock.lock()
                if self.generation == generation && self.listenFD == listenFD {
                    self.listenFD = -1
                    self.running = false
                    shouldCloseFD = true
                    shouldRebind = !self.manuallyStopped
                    targetPort = self.preferredPort
                }
                stateLock.unlock()
                if shouldCloseFD {
                    let errMsg = String(cString: strerror(err))
                    host.appendDiagnosticLog("⚠️ 本机 HTTP 监听套接字失效并退出循环（errno=\(err): \(errMsg), gen=\(generation)）")
                    Darwin.close(listenFD)
                    if shouldRebind {
                        scheduleAutoRebind(targetPort: targetPort, attempt: 1)
                    }
                }
                break
            }
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            Self.applyClientTimeouts(fd: clientFD, readSeconds: 15, writeSeconds: 30)
            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    // MARK: - HTTP 请求解析与分发

    private struct HTTPRequest {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }
        guard let request = readRequest(fd: fd) else {
            return
        }

        let comps = URLComponents(string: "http://127.0.0.1\(request.target)")
        let path = comps?.path ?? request.target
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        if path == "/health" && request.method == "GET" {
            let (status, payload) = host.healthPayload()
            sendJSON(fd: fd, status: status, object: payload)
            return
        }

        if path == "/progress" && request.method == "GET" {
            sendJSON(fd: fd, status: 200, object: host.progressPayload())
            return
        }

        if !isAuthorized(headers: request.headers, query: query) {
            sendJSON(fd: fd, status: 401, object: ["error": "unauthorized"])
            return
        }

        if path == "/warm" && request.method == "GET" {
            let started = host.warmAsync()
            sendJSON(fd: fd, status: 200, object: ["ok": true, "warming": started])
            return
        }

        if path == "/metrics" && request.method == "GET" {
            sendJSON(fd: fd, status: 200, object: host.metricsPayload())
            return
        }

        if path == "/metrics/reset" && request.method == "POST" {
            host.resetMetrics()
            sendJSON(fd: fd, status: 200, object: ["ok": true])
            return
        }

        if path == "/trim" && request.method == "POST" {
            host.trimIfStarted()
            sendJSON(fd: fd, status: 200, object: ["ok": true])
            return
        }

        if path == "/cancel" && (request.method == "POST" || request.method == "GET") {
            let rid = (query["request"] ?? query["rid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rid.isEmpty else {
                sendJSON(fd: fd, status: 400, object: ["error": "缺少 request"])
                return
            }
            host.cancelRequest(rid)
            sendJSON(fd: fd, status: 200, object: ["ok": true])
            return
        }

        if path.hasPrefix("/upstream") && request.method == "GET" {
            proxyUpstream(clientFD: fd, path: path, query: query, headers: request.headers)
            return
        }

        if path == "/t4" && request.method == "GET" {
            let publicBase = baseURLString ?? "http://127.0.0.1:\(port)"
            let (status, body) = host.handleT4(
                query: query,
                publicBase: publicBase,
                token: authToken,
                isClientCancelled: { Self.isClientDisconnected(fd: fd) }
            )
            if status == 499 {
                return
            }
            sendRawJSON(fd: fd, status: status, body: body)
            return
        }

        if path == "/run" && request.method == "POST" {
            guard !request.body.isEmpty, request.body.count <= Self.maxBodyBytes,
                  (try? JSONSerialization.jsonObject(with: request.body)) is [String: Any] else {
                sendJSON(fd: fd, status: 400, object: ["error": "请求体为空、过大或非 JSON 对象"])
                return
            }
            let publicBase = baseURLString ?? "http://127.0.0.1:\(port)"
            let (status, body) = host.handleRun(
                body: request.body,
                query: query,
                publicBase: publicBase,
                token: authToken,
                isClientCancelled: { Self.isClientDisconnected(fd: fd) }
            )
            if status == 499 { return }
            sendRawJSON(fd: fd, status: status, body: body)
            return
        }

        if path == "/batch" && request.method == "POST" {
            guard !request.body.isEmpty, request.body.count <= Self.maxBodyBytes,
                  let bodyObj = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
                sendJSON(fd: fd, status: 400, object: ["error": "请求体为空、过大或非 JSON"])
                return
            }
            let wd = (bodyObj["wd"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wd.isEmpty else {
                sendJSON(fd: fd, status: 400, object: ["error": "缺少 wd"])
                return
            }
            guard let rawSources = bodyObj["sources"] as? [[String: Any]] else {
                sendJSON(fd: fd, status: 400, object: ["error": "sources 必须是数组"])
                return
            }
            let sources: [[String: String]] = rawSources.prefix(32).map { item in
                var mapped: [String: String] = [:]
                for (k, v) in item {
                    if !(v is NSNull) { mapped[k] = "\(v)" }
                }
                return mapped
            }
            guard !sources.isEmpty else {
                sendJSON(fd: fd, status: 400, object: ["error": "sources 为空"])
                return
            }
            let publicBase = baseURLString ?? "http://127.0.0.1:\(port)"
            let results = host.handleBatch(wd: wd, sources: sources, baseQuery: query, publicBase: publicBase, token: authToken)
            sendJSON(fd: fd, status: 200, object: ["results": results])
            return
        }

        sendJSON(fd: fd, status: 404, object: ["error": "not found"])
    }

    private func scheduleAutoRebind(targetPort: UInt16, attempt: Int) {
        let delays: [TimeInterval] = [0.25, 0.5, 1.0, 1.5, 2.0]
        guard attempt >= 1 && attempt <= delays.count else { return }
        let delay = delays[attempt - 1]
        recoveryQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stopped = self.manuallyStopped
            let alreadyRunning = self.running && self.listenFD >= 0 && self._port > 0
            self.stateLock.unlock()
            if stopped || alreadyRunning { return }
            if self.ensureRunning(preferredPort: targetPort) {
                self.host.appendDiagnosticLog("♻️ 本机 HTTP 监听套接字自动重建成功（第 \(attempt) 次）")
                return
            }
            self.scheduleAutoRebind(targetPort: targetPort, attempt: attempt + 1)
        }
    }

    /// 非阻塞检测客户端 HTTP 套接字是否已主动断开（EOF / RST / HUP）。
    private static func isClientDisconnected(fd: Int32) -> Bool {
        guard fd >= 0 else { return true }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
        let pr = Darwin.poll(&pfd, 1, 0)
        if pr < 0 {
            return errno != EINTR
        }
        if pr == 0 {
            return false
        }
        if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
            return true
        }
        if (pfd.revents & Int16(POLLIN)) != 0 {
            var b: UInt8 = 0
            let n = Darwin.recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT)
            if n == 0 {
                return true
            }
            if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                return true
            }
        }
        return false
    }

    private func isAuthorized(headers: [String: String], query: [String: String]) -> Bool {
        if headers["authorization"] == "Bearer \(authToken)" {
            return true
        }
        if query["token"] == authToken {
            return true
        }
        return false
    }

    private func readRequest(fd: Int32) -> HTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

        var headerEndRange: Range<Data.Index>?
        while headerEndRange == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            if let found = buffer.range(of: separator) {
                headerEndRange = found
            } else if buffer.count > Self.maxHeaderBytes {
                return nil
            }
        }

        guard let endRange = headerEndRange,
              let headerText = String(data: buffer[..<endRange.lowerBound], encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength < 0 || contentLength > Self.maxBodyBytes {
            return nil
        }

        var body = Data(buffer[endRange.upperBound...])
        while body.count < contentLength {
            let remaining = min(chunk.count, contentLength - body.count)
            let n = Darwin.recv(fd, &chunk, remaining, 0)
            if n <= 0 { break }
            body.append(contentsOf: chunk[0..<n])
        }
        if body.count > contentLength {
            body = Data(body.prefix(contentLength))
        }
        return HTTPRequest(method: method, target: target, headers: headers, body: body)
    }

    // MARK: - /upstream 流式代理到本机 127.0.0.1:9978

    private func proxyUpstream(clientFD: Int32, path: String, query: [String: String], headers: [String: String]) {
        var upstreamPath = String(path.dropFirst("/upstream".count))
        if !upstreamPath.hasPrefix("/") { upstreamPath = "/" + upstreamPath }
        var filteredQuery = query
        filteredQuery.removeValue(forKey: "token")
        if !filteredQuery.isEmpty {
            let encoded = filteredQuery.map { k, v in
                let ek = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k
                let ev = v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v
                return "\(ek)=\(ev)"
            }.joined(separator: "&")
            upstreamPath += "?\(encoded)"
        }

        guard let url = URL(string: "http://127.0.0.1:9978\(upstreamPath)") else {
            sendJSON(fd: clientFD, status: 400, object: ["error": "无效的 upstream 地址"])
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 180
        for key in ["range", "user-agent", "referer", "cookie", "accept", "accept-encoding"] {
            if let value = headers[key], !value.isEmpty {
                req.setValue(value, forHTTPHeaderField: key)
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        var capturedError: Error?
        var headerSent = false

        let session = URLSession(configuration: .ephemeral, delegate: StreamingProxyDelegate(
            onResponse: { response in
                headerSent = true
                var respLines = ["HTTP/1.1 \(response.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: response.statusCode))"]
                var hasLength = false
                for (k, v) in response.allHeaderFields {
                    let key = "\(k)"
                    let lower = key.lowercased()
                    if ["transfer-encoding", "connection", "keep-alive"].contains(lower) { continue }
                    if lower == "content-length" { hasLength = true }
                    respLines.append("\(key): \(v)")
                }
                if !hasLength {
                    respLines.append("Transfer-Encoding: chunked")
                }
                respLines.append("Connection: close")
                let headerBlock = respLines.joined(separator: "\r\n") + "\r\n\r\n"
                _ = Self.writeAll(fd: clientFD, data: Data(headerBlock.utf8))
                return hasLength
            },
            onData: { data, hasLength in
                if hasLength {
                    return Self.writeAll(fd: clientFD, data: data)
                } else {
                    let prefix = "\(String(data.count, radix: 16).uppercased())\r\n"
                    guard Self.writeAll(fd: clientFD, data: Data(prefix.utf8)),
                          Self.writeAll(fd: clientFD, data: data),
                          Self.writeAll(fd: clientFD, data: Data("\r\n".utf8)) else {
                        return false
                    }
                    return true
                }
            },
            onComplete: { hasLength, error in
                capturedError = error
                if headerSent && !hasLength && error == nil {
                    _ = Self.writeAll(fd: clientFD, data: Data("0\r\n\r\n".utf8))
                }
                semaphore.signal()
            }
        ), delegateQueue: nil)

        let task = session.dataTask(with: req)
        task.resume()
        semaphore.wait()
        session.finishTasksAndInvalidate()

        if !headerSent, let capturedError {
            sendJSON(fd: clientFD, status: 502, object: ["error": capturedError.localizedDescription])
        }
    }

    // MARK: - 响应写入

    private func sendJSON(fd: Int32, status: Int, object: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        sendRawJSON(fd: fd, status: status, body: data)
    }

    private func sendRawJSON(fd: Int32, status: Int, body: Data) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        let header = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: application/json; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        _ = Self.writeAll(fd: fd, data: Data(header.utf8))
        _ = Self.writeAll(fd: fd, data: body)
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            let total = raw.count
            while sent < total {
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func generateToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

private final class StreamingProxyDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let onResponse: (HTTPURLResponse) -> Bool
    private let onData: (Data, Bool) -> Bool
    private let onComplete: (Bool, Error?) -> Void
    private var hasLength = false
    private var aborted = false

    init(
        onResponse: @escaping (HTTPURLResponse) -> Bool,
        onData: @escaping (Data, Bool) -> Bool,
        onComplete: @escaping (Bool, Error?) -> Void
    ) {
        self.onResponse = onResponse
        self.onData = onData
        self.onComplete = onComplete
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        hasLength = onResponse(http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !aborted else { return }
        if !onData(data, hasLength) {
            aborted = true
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onComplete(hasLength, error)
    }
}
