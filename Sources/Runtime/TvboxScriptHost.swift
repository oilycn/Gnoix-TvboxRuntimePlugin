//
//  TvboxScriptHost.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  复用上游 QuickJS + ScriptRuntime + ScriptAssets 运行 TVBox JS（drpy 等）源。
//

import Foundation

final class TvboxScriptHost: @unchecked Sendable {
    static let shared = TvboxScriptHost()

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Data, Error>?
        func set(_ result: Result<Data, Error>) { lock.lock(); value = result; lock.unlock() }
        func get() -> Result<Data, Error>? { lock.lock(); defer { lock.unlock() }; return value }
    }

    var resourcePath: String { TvboxEmbeddedHost.shared.resourcePath }

    var isAvailable: Bool {
        let root = resourcePath + "/ScriptAssets"
        let fm = FileManager.default
        return fm.fileExists(atPath: root + "/tvbox/prelude.js")
            && fm.fileExists(atPath: root + "/js/lib/cheerio.min.js")
    }

    func perform(
        api: String,
        key: String,
        ext: String,
        params: [String: String],
        origin: String,
        timeout: TimeInterval,
        shouldCancel: (() -> Bool)?
    ) -> (data: Data?, error: String?, cancelled: Bool, timedOut: Bool) {
        guard isAvailable else {
            return (nil, "本机未安装 QuickJS 脚本资源（ScriptAssets）", false, false)
        }
        guard let scriptURL = WebAddress.resolve(api),
              let scheme = scriptURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return (nil, "QuickJS 仅支持 http/https JS 脚本地址：\(api)", false, false)
        }
        let originURL = WebAddress.resolve(origin.isEmpty ? api : origin) ?? scriptURL
        let site = Site(key: key.isEmpty ? "js" : key, api: api, ext: ext)
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        let task = Task.detached(priority: .userInitiated) {
            do {
                let result = try await ScriptRuntime.shared.request(
                    site: site,
                    scriptURL: scriptURL,
                    params: params,
                    http: HTTPClient(),
                    origin: originURL
                )
                let data = try JSONEncoder().encode(result)
                box.set(.success(data))
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }

        let deadline = Date().addingTimeInterval(timeout + 10)
        var cancelled = false
        var timedOut = false
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                timedOut = true
                task.cancel()
                break
            }
            if semaphore.wait(timeout: .now() + min(0.25, remaining)) == .success { break }
            if shouldCancel?() == true {
                cancelled = true
                task.cancel()
                break
            }
        }
        if cancelled { return (nil, nil, true, false) }
        if timedOut { return (nil, "QuickJS 请求超时（\(Int(timeout))s）", false, true) }
        switch box.get() {
        case .success(let data): return (data, nil, false, false)
        case .failure(let error): return (nil, error.localizedDescription, false, false)
        case .none: return (nil, "QuickJS 未返回结果", false, false)
        }
    }
}
