//
//  TvboxJITWorkerMain.swift
//  TvboxRuntimePlugin (HotSpot 21 JIT Worker)
//
//  SPDX-License-Identifier: GPL-3.0-only
//  独立无界面 LiveProcess 子进程入口：启动 OpenJDK 21 HotSpot 真 JIT 与 127.0.0.1 HTTP 服务。
//

import Foundation

@_silgen_name("TVAppleRuntimeConfigureJIT")
private func nativeConfigureJIT(_ jitEnabled: Int32, _ hasTXM: Int32)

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
    let preferredPort = UInt16((config["port"] as? NSNumber)?.intValue ?? 9981)

    guard !resourcePath.isEmpty, !storageRoot.isEmpty, !cacheDir.isEmpty else {
        return 11
    }

    TVAppleRuntimeSetStoragePaths(storageRoot, cacheDir)
    nativeConfigureJIT(jitEnabled, hasTXM)

    guard jitEnabled != 0 else {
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
    let started = TvboxEmbeddedHost.shared.ensureJVMStartedSync()
    guard started else {
        TVAppleRuntimeAppendLog("❌ HotSpot 21 Worker 启动 JVM 失败：\(TvboxEmbeddedHost.shared.lastError)")
        return 13
    }

    guard TvboxLoopbackHTTPServer.shared.start(preferredPort: preferredPort) else {
        TVAppleRuntimeAppendLog("❌ HotSpot 21 Worker 启动 HTTP 服务失败")
        return 14
    }

    TVAppleRuntimeAppendLog("🎉 HotSpot 21 JIT Worker 已就绪：\(TvboxLoopbackHTTPServer.shared.baseURLString ?? "") (pid=\(getpid()))")

    // 长期保活直至宿主终止本扩展进程。
    while true {
        Thread.sleep(forTimeInterval: 60.0)
    }
}
