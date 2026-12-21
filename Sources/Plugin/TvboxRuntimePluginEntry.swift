//
//  TvboxRuntimePluginEntry.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  Gnoix 运行时插件入口：注册模块（默认隐藏底栏 Tab，向下兼容 Build 174 及后续宿主）、
//  启动 127.0.0.1 兼容桥接服务，并在设置页注册运维入口。
//

import Foundation
import GnoixPluginKit
import SwiftUI
import UIKit

@MainActor
private final class TvboxRuntimeModule: GnoixModule {
    static let descriptor = GnoixModuleDescriptor(
        id: GnoixTvboxRuntimePluginEntry.capabilityID,
        title: "TVBox 运行时",
        iconSystemName: "cpu",
        order: 990,
        version: "1.0.3"
    )

    static let capabilities: Set<GnoixCapability> = []

    func makeRootView(context: GnoixModuleContext) -> AnyView {
        AnyView(
            NavigationStack {
                TvboxRuntimeSettingsView()
            }
        )
    }

    func makeSettingsView(context: GnoixModuleContext) -> AnyView? {
        AnyView(TvboxRuntimeSettingsView())
    }

    func moduleDidDeactivate() {
        TvboxEmbeddedHost.shared.trimIfStarted()
    }
}

@objc(GnoixTvboxRuntimePlugin)
public final class GnoixTvboxRuntimePluginEntry: NSObject, GnoixPluginEntryPoint {
    public static let capabilityID = "tvbox-runtime"
    public static let localAPIBaseURLKey = "TvboxRuntime.LocalAPIBaseURL"
    public static let localAPITokenKey = "TvboxRuntime.LocalAPIToken"
    private static let didHideDefaultTabKey = "TvboxRuntime.DidHideDefaultTab"

    private static var observersInstalled = false

    @MainActor
    public static func register() {
        guard #available(iOS 17.0, *) else {
            NSLog("[TvboxRuntime] 当前系统低于 iOS 17.0，跳过注册")
            return
        }

        // 使用所有 API v1 宿主（含 Build 174）均具备的 3 参数 ABI 稳定构造器注册模块。
        ModuleRegistry.shared.register(
            RegisteredModule(
                descriptor: TvboxRuntimeModule.descriptor,
                capabilities: TvboxRuntimeModule.capabilities,
                makeModule: { TvboxRuntimeModule() }
            )
        )

        // 首次安装默认隐藏底栏 Tab，只保留「设置 → TVBox 本地运行时」入口；尊重用户后续手动取消隐藏。
        if !UserDefaults.standard.bool(forKey: didHideDefaultTabKey) {
            UserDefaults.standard.set(true, forKey: didHideDefaultTabKey)
            UserPreferencesManager.shared.setTabHidden(true, for: .module(capabilityID))
        }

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
