//
//  TvboxJITWorkerMain.swift
//  TvboxRuntimePlugin (HotSpot 21 JIT Worker)
//
//  SPDX-License-Identifier: GPL-3.0-only
//  独立无界面 LiveProcess 子进程入口：启动 OpenJDK 21 HotSpot 真 JIT 与 127.0.0.1 HTTP 服务。
//

import Darwin
import Foundation
import notify

@_silgen_name("TVAppleRuntimeConfigureJIT")
private func nativeConfigureJIT(_ jitEnabled: Int32, _ hasTXM: Int32)

private func appendWorkerStatus(_ path: String?, _ stage: String) {
    guard let path, !path.isEmpty else { return }
    let line = String(format: "[%.3f] %@\n", Date().timeIntervalSince1970, stage)
    guard let data = line.data(using: .utf8) else { return }
    let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    if fd >= 0 {
        _ = data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                return write(fd, base, raw.count)
            }
            return 0
        }
        close(fd)
    }
}

private func writeReadyFile(_ path: String?, port: UInt16) {
    guard let path, !path.isEmpty else { return }
    let payload: [String: Any] = [
        "port": Int(port),
        "pid": Int(getpid()),
        "mode": "on-device-jit"
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
    try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

@_cdecl("GnoixHeadlessWorkerMain")
public func tvboxJITWorkerMain(
    _ configJSONPtr: UnsafePointer<CChar>?,
    _ jitEnabled: Int32,
    _ hasTXM: Int32
) -> Int32 {
    guard let configJSONPtr,
          let jsonData = String(cString: configJSONPtr).data(using: .utf8),
          let config = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
        return 10
    }

    let resourcePath = (config["resourcePath"] as? String) ?? ""
    let storageRoot = (config["storageRoot"] as? String) ?? ""
    let cacheDir = (config["cacheDir"] as? String) ?? ""
    let authToken = (config["authToken"] as? String) ?? ""
    let readyFilePath = config["readyFilePath"] as? String
    let statusFilePath = config["statusFilePath"] as? String
    let preferredPort = UInt16((config["port"] as? NSNumber)?.intValue ?? 9981)
    let autoPrewarm = (config["autoPrewarm"] as? Bool) ?? true
    let maxConcurrency = (config["maxConcurrency"] as? NSNumber)?.intValue ?? 0

    appendWorkerStatus(statusFilePath, "worker_entered:jit=\(jitEnabled),txm=\(hasTXM)")

    guard !resourcePath.isEmpty, !storageRoot.isEmpty, !cacheDir.isEmpty else {
        appendWorkerStatus(statusFilePath, "worker_invalid_paths")
        return 11
    }

    TVAppleRuntimeSetStoragePaths(storageRoot, cacheDir)
    nativeConfigureJIT(jitEnabled, hasTXM)

    guard jitEnabled != 0 else {
        appendWorkerStatus(statusFilePath, "worker_no_jit")
        TVAppleRuntimeAppendLog("⚠️ Worker 收到 jitEnabled=0，安全退出以便宿主回退 Zero")
        return 12
    }

    TvboxEmbeddedHost.shared.configure(
        resourcePath: resourcePath,
        storageRoot: URL(fileURLWithPath: storageRoot, isDirectory: true)
    )
    TvboxEmbeddedHost.shared.configureWorkerPrewarm(enabled: autoPrewarm)
    if maxConcurrency > 0 {
        TvboxEmbeddedHost.shared.configureWorkerConcurrency(maxConcurrency)
    }
    appendWorkerStatus(statusFilePath, "worker_concurrency:\(TvboxEmbeddedHost.shared.maxConcurrency)")
    TvboxLoopbackHTTPServer.shared.configureWorker(
        authToken: authToken.isEmpty ? nil : authToken,
        writesHostUserDefaults: false
    )
    TvboxLoopbackHTTPServer.shared.setOnReboundHandler { newPort in
        writeReadyFile(readyFilePath, port: newPort)
    }

    // 先在 8MB 大栈线程完成 HotSpot 21 启动与 TXM Detach，再对外暴露 /health，
    // 确保宿主一旦探测到 200 OK 即说明真 JIT 已 100% 就绪。
    appendWorkerStatus(statusFilePath, "jvm_starting")
    let started = TvboxEmbeddedHost.shared.ensureJVMStartedSync()
    guard started else {
        let err = TvboxEmbeddedHost.shared.lastError
        appendWorkerStatus(statusFilePath, "jvm_failed:\(err)")
        TVAppleRuntimeAppendLog("❌ HotSpot 21 Worker 启动 JVM 失败：\(err)")
        return 13
    }
    appendWorkerStatus(statusFilePath, "jvm_ready")

    appendWorkerStatus(statusFilePath, "http_starting:preferred=\(preferredPort)")
    guard TvboxLoopbackHTTPServer.shared.start(preferredPort: preferredPort) else {
        appendWorkerStatus(statusFilePath, "http_failed")
        TVAppleRuntimeAppendLog("❌ HotSpot 21 Worker 启动 HTTP 服务失败")
        return 14
    }

    let actualPort = TvboxLoopbackHTTPServer.shared.port
    writeReadyFile(readyFilePath, port: actualPort)
    appendWorkerStatus(statusFilePath, "http_ready:port=\(actualPort)")
    TVAppleRuntimeAppendLog("🎉 HotSpot 21 JIT Worker 已就绪：\(TvboxLoopbackHTTPServer.shared.baseURLString ?? "") (pid=\(getpid()))")

    // 注册宿主唤醒通知：熄屏/切回前台时若监听套接字已被系统回收，立即重建并回写 readyFile。
    var wakeToken: Int32 = 0
    let wakeQueue = DispatchQueue(label: "tvbox.worker.wake", qos: .userInitiated)
    _ = notify_register_dispatch("cn.oily.gnoix.tvbox.worker.wake", &wakeToken, wakeQueue) { _ in
        if TvboxLoopbackHTTPServer.shared.ensureRunning(preferredPort: preferredPort) {
            let livePort = TvboxLoopbackHTTPServer.shared.port
            if livePort > 0 {
                writeReadyFile(readyFilePath, port: livePort)
            }
        }
    }

    // Worker 就绪后在后台静默预热最近使用的 1 个本地已缓存源运行时，减少用户首次打开影幕的等待。
    TvboxEmbeddedHost.shared.prewarmRecentRuntimeAsync(
        delay: 0.8,
        publicBase: "http://127.0.0.1:\(actualPort)",
        token: authToken
    )

    // 长期保活直至宿主终止本扩展进程；定期巡检监听套接字是否仍存活。
    while true {
        Thread.sleep(forTimeInterval: 5.0)
        if !TvboxLoopbackHTTPServer.shared.isRunning {
            if TvboxLoopbackHTTPServer.shared.ensureRunning(preferredPort: preferredPort) {
                let livePort = TvboxLoopbackHTTPServer.shared.port
                if livePort > 0 {
                    writeReadyFile(readyFilePath, port: livePort)
                }
            }
        }
    }
}
