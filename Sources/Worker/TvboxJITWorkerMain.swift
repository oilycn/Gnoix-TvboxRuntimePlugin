//
//  TvboxJITWorkerMain.swift
//  TvboxRuntimePlugin (HotSpot 21 JIT Worker)
//
//  SPDX-License-Identifier: GPL-3.0-only
//  独立无界面 LiveProcess 子进程入口：启动 OpenJDK 21 HotSpot 真 JIT 与 127.0.0.1 HTTP 服务。
//

import Darwin
import Foundation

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
    TvboxLoopbackHTTPServer.shared.configureWorker(
        authToken: authToken.isEmpty ? nil : authToken,
        writesHostUserDefaults: false
    )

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

    // 长期保活直至宿主终止本扩展进程。
    while true {
        Thread.sleep(forTimeInterval: 60.0)
    }
}
