//
//  TvboxRuntimePluginEntry.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  Gnoix 运行时插件入口：注册能力、启动 127.0.0.1 兼容桥接服务、注册诊断设置页。
//

import Foundation
import GnoixPluginKit
import SwiftUI
import UIKit

@objc(GnoixTvboxRuntimePlugin)
public final class GnoixTvboxRuntimePluginEntry: NSObject, GnoixPluginEntryPoint {
    public static let capabilityID = "tvbox-runtime"
    public static let localAPIBaseURLKey = "TvboxRuntime.LocalAPIBaseURL"
    public static let localAPITokenKey = "TvboxRuntime.LocalAPIToken"

    private static var observersInstalled = false

    @MainActor
    public static func register() {
        guard #available(iOS 17.0, *) else {
            NSLog("[TvboxRuntime] 当前系统低于 iOS 17.0，跳过注册")
            return
        }

        // 注册非 UI 能力插件，宿主以此校验加载成功（不占用底栏 Tab）。
        GnoixPluginCapabilityRegistry.shared.registerCapability(id: capabilityID)

        // 启动本机回环 HTTP 服务（仅绑定 127.0.0.1，不触发本地网络权限弹窗）。
        if TvboxLoopbackHTTPServer.shared.start(preferredPort: 9981),
           let baseURL = TvboxLoopbackHTTPServer.shared.baseURLString {
            UserDefaults.standard.set(baseURL, forKey: localAPIBaseURLKey)
            UserDefaults.standard.set(TvboxLoopbackHTTPServer.shared.authToken, forKey: localAPITokenKey)
        }

        // 在宿主设置页注册诊断与运维入口。
        ModuleSettingsRegistry.shared.register(
            ModuleSettingsEntry(
                id: "tvbox-runtime.settings",
                moduleID: capabilityID,
                title: "TVBox 本地运行时",
                iconSystemName: "cpu",
                tintColor: .indigo,
                badgeCount: nil,
                destination: { AnyView(TvboxRuntimeSettingsView()) }
            )
        )

        installLifecycleObservers()
    }

    private static func installLifecycleObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            TvboxEmbeddedHost.shared.trimIfStarted()
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            TvboxEmbeddedHost.shared.trimIfStarted()
        }
    }
}

/// 供同进程其他插件（如影幕 YingMuPlugin）通过 NSClassFromString 零耦合探测本机运行时。
@objc(GnoixTvboxRuntimeBridge)
public final class GnoixTvboxRuntimeBridge: NSObject {
    @objc public static func localAPIBaseURLString() -> String? {
        TvboxLoopbackHTTPServer.shared.baseURLString
    }

    @objc public static func localAPITokenString() -> String? {
        guard TvboxLoopbackHTTPServer.shared.baseURLString != nil else { return nil }
        return TvboxLoopbackHTTPServer.shared.authToken
    }

    @objc public static func isRuntimeAvailable() -> Bool {
        TvboxEmbeddedHost.shared.isAvailable && !TvboxEmbeddedHost.shared.jvmFailed
    }
}
