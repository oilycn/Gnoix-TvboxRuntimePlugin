//
//  TvboxRuntimeSettingsView.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  影核状态与运维页面（中文 UI）。
//

import SwiftUI
import UIKit

public struct TvboxRuntimeSettingsView: View {
    private enum LogTab: Int, CaseIterable, Identifiable {
        case runtime = 0
        case java = 1
        case combined = 2

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .runtime: return "运行日志"
            case .java: return "Java 输出"
            case .combined: return "全部汇总"
            }
        }
    }

    @State private var snapshot: TvboxRuntimeSnapshot = TvboxEmbeddedHost.shared.snapshot()
    @State private var statusBanner: String?
    @State private var showLogSheet = false
    @State private var selectedLogTab: LogTab = .combined
    @State private var runtimeLogText = ""
    @State private var javaLogText = ""
    @State private var exportedLogURL: URL?
    @State private var didCopyLog = false
    @State private var showClearConfirm = false
    @State private var autoPrewarmEnabled: Bool = TvboxEmbeddedHost.shared.autoPrewarmEnabled
    @State private var preferJITWorker: Bool = TvboxWorkerCoordinator.shared.preferJITWorker
    @State private var maxConcurrency: Int = TvboxWorkerCoordinator.shared.maxConcurrencySetting
    @State private var activeMode: TvboxActiveEngineMode = TvboxWorkerCoordinator.shared.activeMode
    @State private var activeWorkerPID: Int32 = TvboxWorkerCoordinator.shared.activeWorkerPID
    @State private var fallbackReason: String = TvboxWorkerCoordinator.shared.fallbackReason
    @State private var remoteHealth: [String: Any]?
    @State private var remoteMetrics: [TvboxSourceMetric] = []

    public init() {}

    public var body: some View {
        List {
            overviewSection
            metricsSection
            actionsSection
            footerSection
        }
        .navigationTitle("影核")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let url = exportedLogURL {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("分享诊断日志")
                }
                Button {
                    refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新")
            }
        }
        .onAppear {
            refresh()
        }
        .sheet(isPresented: $showLogSheet) {
            NavigationStack {
                VStack(spacing: 0) {
                    Picker("日志类型", selection: $selectedLogTab) {
                        ForEach(LogTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)

                    ScrollView {
                        Text(displayedLogText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                            .textSelection(.enabled)
                    }
                }
                .navigationTitle("影核日志")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button {
                            UIPasteboard.general.string = displayedLogText
                            didCopyLog = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                didCopyLog = false
                            }
                        } label: {
                            Image(systemName: didCopyLog ? "checkmark" : "doc.on.doc")
                                .foregroundColor(didCopyLog ? .green : .primary)
                        }
                        .accessibilityLabel("复制日志")

                        if let url = exportedLogURL {
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .accessibilityLabel("分享日志")
                        }

                        Button(role: .destructive) {
                            TvboxEmbeddedHost.shared.clearLogs()
                            reloadLogs()
                            statusBanner = "已清理运行日志"
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("清空日志")
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            reloadLogs()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("刷新日志")

                        Button {
                            showLogSheet = false
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("关闭")
                    }
                }
            }
        }
        .confirmationDialog(
            "清理 JAR 与 DEX 转换缓存？",
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            Button("确认清理", role: .destructive) {
                TvboxEmbeddedHost.shared.clearCache()
                statusBanner = "已清理 JAR 与转换缓存"
                refresh()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清理后下次访问对应源需要重新下载并转换类文件，耗时可能增加。")
        }
    }

    private var displayedLogText: String {
        switch selectedLogTab {
        case .runtime:
            return runtimeLogText
        case .java:
            return javaLogText
        case .combined:
            return "=== 原生与请求日志 ===\n\(runtimeLogText)\n\n=== Java 输出日志 ===\n\(javaLogText)"
        }
    }

    private var overviewSection: some View {
        Section {
            if let statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(statusBanner)
                        .font(.footnote)
                }
            }

            statusRow(
                title: "运行状态",
                value: runtimeStatusText,
                color: runtimeStatusColor
            )
            statusRow(
                title: "执行引擎",
                value: activeEngineDisplayText,
                color: activeMode == .hotspotJIT ? .green : (activeMode == .starting ? .secondary : .orange)
            )
            if activeMode == .hotspotJIT && activeWorkerPID > 0 {
                statusRow(title: "Worker 进程", value: "PID \(activeWorkerPID)（进程隔离）", color: .secondary)
            }
            if !fallbackReason.isEmpty && activeMode == .zeroFallback {
                statusRow(title: "降级原因", value: fallbackReason, color: .secondary)
            }
            statusRow(
                title: "AppCDS 缓存",
                value: cdsDisplayText,
                color: isCurrentCDSActive ? .green : .secondary
            )
            statusRow(
                title: "本机地址",
                value: TvboxWorkerCoordinator.shared.currentBaseURLString ?? "未启动",
                color: TvboxWorkerCoordinator.shared.currentBaseURLString == nil ? .orange : .primary
            )
            statusRow(
                title: "JVM 状态",
                value: displayedJVMStatusText,
                color: displayedJVMStatusColor
            )
            statusRow(title: "堆内存上限", value: "\(displayedHeapLimitMB) MB")
            statusRow(title: "并发上限", value: "\(displayedConcurrency)")
            statusRow(title: "并发设置", value: "\(maxConcurrency)")
            statusRow(
                title: "Python 引擎",
                value: displayedPythonStatusText,
                color: displayedPythonAvailable ? .green : .secondary
            )
            statusRow(
                title: "Node 引擎",
                value: displayedNodeStatusText,
                color: displayedNodeAvailable ? .green : .secondary
            )
            statusRow(
                title: "JS 引擎",
                value: displayedJSAvailable ? "已就绪（QuickJS）" : "未包含",
                color: displayedJSAvailable ? .green : .secondary
            )
            statusRow(title: "插件版本", value: TvboxEmbeddedHost.serviceVersion)
            statusRow(title: "运行时版本", value: snapshot.runtimeVersion)
            statusRow(
                title: "请求统计",
                value: displayedQueueText
            )
            statusRow(
                title: "缓存占用",
                value: ByteCountFormatter.string(fromByteCount: snapshot.cacheBytes, countStyle: .file)
            )

            if !snapshot.lastError.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("最近错误")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.red)
                    Text(snapshot.lastError)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("概览")
        }
    }

    private var metricsSection: some View {
        Section {
            if displayedMetrics.isEmpty {
                Text("暂无按源统计数据")
                    .foregroundColor(.secondary)
                    .font(.footnote)
            } else {
                ForEach(displayedMetrics) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.key)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text("均耗时 \(String(format: "%.2fs", item.avgLatency))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        HStack(spacing: 12) {
                            Text("成功 \(item.success)")
                                .foregroundColor(.green)
                            Text("失败 \(item.failure)")
                                .foregroundColor(item.failure > 0 ? .red : .secondary)
                        }
                        .font(.caption)
                        if !item.lastError.isEmpty {
                            Text(item.lastError)
                                .font(.caption2)
                                .foregroundColor(.orange)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("按源统计（\(displayedMetrics.count)）")
        }
    }

    private var actionsSection: some View {
        Section {
            Stepper(value: $maxConcurrency, in: 1...12) {
                Text("搜索并发上限：\(maxConcurrency)")
            }
            .onChange(of: maxConcurrency) { _, newValue in
                TvboxWorkerCoordinator.shared.maxConcurrencySetting = newValue
                statusBanner = "正在以并发 \(newValue) 重启影核引擎…"
                TvboxWorkerCoordinator.shared.restartAsync()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { refresh() }
            }

            Toggle("多任务进程真 JIT 加速 (HotSpot 21)", isOn: $preferJITWorker)
                .onChange(of: preferJITWorker) { _, newValue in
                    TvboxWorkerCoordinator.shared.preferJITWorker = newValue
                    statusBanner = newValue ? "正在切换至独立进程 HotSpot 21 真 JIT…" : "正在切换至宿主内 Zero 免 JIT…"
                    TvboxWorkerCoordinator.shared.restartAsync()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { refresh() }
                }

            Button {
                statusBanner = "正在重启影核引擎…"
                TvboxWorkerCoordinator.shared.restartAsync()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { refresh() }
            } label: {
                Label("切换 / 重启本机引擎", systemImage: "arrow.triangle.2.circlepath")
            }

            Toggle("启动时后台预热 JVM", isOn: $autoPrewarmEnabled)
                .onChange(of: autoPrewarmEnabled) { _, newValue in
                    TvboxEmbeddedHost.shared.autoPrewarmEnabled = newValue
                    if newValue {
                        if !TvboxEmbeddedHost.shared.jvmStarted && !TvboxEmbeddedHost.shared.jvmFailed {
                            TvboxEmbeddedHost.shared.prewarmJVMAsync(delay: 0.2)
                            statusBanner = "已开启后台预热，正在提前启动 JVM"
                        } else {
                            statusBanner = "已开启启动时后台预热 JVM"
                        }
                    } else {
                        statusBanner = "已关闭启动时后台预热，改为按需懒加载"
                    }
                    refresh()
                }

            Button {
                if activeMode == .hotspotJIT {
                    statusBanner = "正在通知 JIT 子进程释放空闲内存…"
                    TvboxWorkerCoordinator.shared.triggerRemoteTrim { ok in
                        DispatchQueue.main.async {
                            statusBanner = ok ? "已投递内存回收指令（trim）" : "投递内存回收指令失败"
                            refresh()
                        }
                    }
                } else {
                    TvboxEmbeddedHost.shared.trimIfStarted()
                    statusBanner = snapshot.jvmStarted ? "已投递内存回收指令（trim）" : "JVM 尚未启动，无需回收"
                    refresh()
                }
            } label: {
                Label("释放空闲内存", systemImage: "memorychip")
            }

            Button {
                if activeMode == .hotspotJIT {
                    statusBanner = "正在通知 JIT 子进程预热…"
                    TvboxWorkerCoordinator.shared.triggerRemoteWarm { started in
                        DispatchQueue.main.async {
                            statusBanner = started ? "已在 JIT 子进程后台触发预热" : "正在预热中，请稍候"
                            refresh()
                        }
                    }
                } else {
                    let started = TvboxEmbeddedHost.shared.warmAsync()
                    statusBanner = started ? "已在后台触发预热" : "正在预热中，请稍候"
                    refresh()
                }
            } label: {
                Label("预热最近使用的源", systemImage: "flame")
            }

            Button {
                TvboxEmbeddedHost.shared.resetMetrics()
                if activeMode == .hotspotJIT {
                    remoteMetrics = []
                    TvboxWorkerCoordinator.shared.resetRemoteMetrics {
                        DispatchQueue.main.async { refresh() }
                    }
                }
                statusBanner = "已清空按源统计，所有源恢复冷启动超时"
                refresh()
            } label: {
                Label("清空源统计", systemImage: "chart.bar.xaxis")
            }

            Button {
                reloadLogs()
                showLogSheet = true
            } label: {
                Label("查看与分享日志", systemImage: "doc.text.magnifyingglass")
            }

            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Label("清理 JAR 与转换缓存", systemImage: "trash")
            }
        } header: {
            Text("运维操作")
        }
    }

    private var footerSection: some View {
        Section {
            Text("影核按 GPL-3.0 独立开源，仅绑定本机回环地址 127.0.0.1，不会触发局域网权限弹窗。支持独立 LiveProcess 子进程 HotSpot 21 真 JIT / 宿主内 OpenJDK Zero 双 JVM 引擎（运行 JAR / DEX 源），，并内嵌 CPython 3.14 + PythonHost 运行 Python 爬虫源、NodeMobile 26 + NodeHost 运行 CatPawOpen 猫源。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var activeEngineDisplayText: String {
        switch activeMode {
        case .hotspotJIT:
            return "OpenJDK 21 HotSpot（真 JIT）"
        case .zeroFallback:
            return "OpenJDK Zero（免 JIT）"
        case .starting:
            return "正在探测启动…"
        }
    }

    private var isCurrentCDSActive: Bool {
        if activeMode == .hotspotJIT, let cds = remoteHealth?["cds"] as? Bool {
            return cds
        }
        return TvboxEmbeddedHost.shared.cdsActive
    }

    private var cdsDisplayText: String {
        let cdsDir = TvboxEmbeddedHost.shared.storageRoot.appendingPathComponent("cds")
        let fm = FileManager.default
        let prefix = activeMode == .hotspotJIT ? "hotspot21-" : "zero-"
        var archiveSizeText: String?
        if let items = try? fm.contentsOfDirectory(atPath: cdsDir.path) {
            for name in items where name.hasPrefix(prefix) && name.hasSuffix(".jsa") {
                let full = cdsDir.appendingPathComponent(name).path
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let size = (attrs[.size] as? NSNumber)?.int64Value,
                   size > 1024 * 1024 {
                    archiveSizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                    break
                }
            }
        }
        if isCurrentCDSActive {
            if let archiveSizeText {
                return "已启用（\(archiveSizeText)）"
            }
            return "已启用（共享类加速）"
        }
        if TvboxWorkerCoordinator.shared.isDumpingCDS {
            return "后台生成中…"
        }
        if let archiveSizeText {
            return "已生成（\(archiveSizeText)，重启引擎生效）"
        }
        return "等待生成"
    }

    private var displayedJVMStatusText: String {
        if activeMode == .hotspotJIT, let h = remoteHealth {
            let started = (h["javaStarted"] as? Bool) ?? false
            return started ? "运行中（JIT 子进程）" : "启动中…"
        }
        return jvmStatusText
    }

    private var displayedJVMStatusColor: Color {
        if activeMode == .hotspotJIT, let h = remoteHealth {
            return ((h["javaStarted"] as? Bool) ?? false) ? .green : .secondary
        }
        return snapshot.jvmFailed ? .red : (snapshot.jvmStarted ? .green : .secondary)
    }

    private var displayedPythonAvailable: Bool {
        if activeMode == .hotspotJIT,
           let python = remoteHealth?["python"] as? [String: Any],
           let available = python["available"] as? Bool {
            return available
        }
        return TvboxEmbeddedHost.shared.hasPythonRuntime
    }

    private var displayedPythonStatusText: String {
        displayedPythonAvailable ? "已就绪（CPython 3.14）" : "未包含"
    }

    private var displayedNodeAvailable: Bool {
        if activeMode == .hotspotJIT,
           let node = remoteHealth?["node"] as? [String: Any],
           let available = node["available"] as? Bool {
            return available
        }
        return TvboxEmbeddedHost.shared.hasNodeRuntime
    }

    private var displayedNodeStatusText: String {
        displayedNodeAvailable ? "已就绪（NodeMobile 26）" : "未包含"
    }

    private var displayedJSAvailable: Bool {
        if activeMode == .hotspotJIT,
           let js = remoteHealth?["js"] as? [String: Any],
           let available = js["available"] as? Bool {
            return available
        }
        return TvboxEmbeddedHost.shared.hasJSRuntime
    }

    private var displayedConcurrency: Int {
        if activeMode == .hotspotJIT, let h = remoteHealth, let n = (h["maxConcurrency"] as? NSNumber)?.intValue, n > 0 {
            return n
        }
        return snapshot.maxConcurrency
    }

    private var displayedHeapLimitMB: UInt64 {
        if activeMode == .hotspotJIT,
           let detail = remoteHealth?["javaDetail"] as? [String: Any],
           let mb = (detail["heapLimitMB"] as? NSNumber)?.uint64Value, mb > 0 {
            return mb
        }
        return snapshot.heapLimitMB
    }

    private var displayedQueueText: String {
        if activeMode == .hotspotJIT, let q = remoteHealth?["queue"] as? [String: Any] {
            let a = (q["active"] as? NSNumber)?.intValue ?? 0
            let w = (q["waiting"] as? NSNumber)?.intValue ?? 0
            let c = (q["completed"] as? NSNumber)?.intValue ?? 0
            let f = (q["failed"] as? NSNumber)?.intValue ?? 0
            return "活跃 \(a) · 等待 \(w) · 成功 \(c) · 失败 \(f)"
        }
        return "活跃 \(snapshot.queue.active) · 等待 \(snapshot.queue.waiting) · 成功 \(snapshot.queue.completed) · 失败 \(snapshot.queue.failed)"
    }

    private var displayedMetrics: [TvboxSourceMetric] {
        activeMode == .hotspotJIT ? remoteMetrics : snapshot.metrics
    }

    private var runtimeStatusText: String {
        if !snapshot.isAvailable { return "缺少 AppleRuntime 资源" }
        if activeMode == .hotspotJIT {
            if let ok = remoteHealth?["ok"] as? Bool, ok {
                return "就绪（真 JIT）"
            }
            return "JIT 子进程运行中"
        }
        if snapshot.jvmFailed { return "不可用（启动失败）" }
        if TvboxWorkerCoordinator.shared.currentBaseURLString == nil { return "HTTP 服务未启动" }
        return snapshot.warming ? "就绪（预热中）" : "就绪"
    }

    private var runtimeStatusColor: Color {
        if !snapshot.isAvailable { return .red }
        if activeMode == .hotspotJIT { return .green }
        if snapshot.jvmFailed { return .red }
        if TvboxWorkerCoordinator.shared.currentBaseURLString == nil { return .orange }
        return .green
    }

    private var jvmStatusText: String {
        if snapshot.jvmFailed { return "启动失败（需重启 App）" }
        if snapshot.jvmStarted { return "运行中" }
        return "未启动（懒加载）"
    }

    private func statusRow(title: String, value: String, color: Color = .primary) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(color)
                .multilineTextAlignment(.trailing)
                .font(.subheadline)
        }
    }

    private func updateExportedLogURL() {
        exportedLogURL = TvboxEmbeddedHost.shared.exportDiagnosticLogURL(
            activeEngineDescription: activeEngineDisplayText,
            workerPID: activeMode == .hotspotJIT ? activeWorkerPID : nil,
            remoteHealth: activeMode == .hotspotJIT ? remoteHealth : nil,
            remoteMetrics: activeMode == .hotspotJIT ? remoteMetrics : nil
        )
    }

    private func reloadLogs() {
        runtimeLogText = TvboxEmbeddedHost.shared.readRecentLog()
        javaLogText = TvboxEmbeddedHost.shared.readRecentJavaLog()
        updateExportedLogURL()
    }

    private func refresh() {
        snapshot = TvboxEmbeddedHost.shared.snapshot()
        activeMode = TvboxWorkerCoordinator.shared.activeMode
        activeWorkerPID = TvboxWorkerCoordinator.shared.activeWorkerPID
        fallbackReason = TvboxWorkerCoordinator.shared.fallbackReason
        updateExportedLogURL()
        if activeMode == .hotspotJIT {
            TvboxWorkerCoordinator.shared.fetchRemoteHealth { health in
                DispatchQueue.main.async {
                    self.remoteHealth = health
                    self.updateExportedLogURL()
                }
            }
            TvboxWorkerCoordinator.shared.fetchRemoteMetrics { list in
                DispatchQueue.main.async {
                    self.remoteMetrics = list
                    self.updateExportedLogURL()
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = TvboxWorkerCoordinator.shared.ensureRunningSync(forceRestart: false)
            DispatchQueue.main.async {
                snapshot = TvboxEmbeddedHost.shared.snapshot()
                activeMode = TvboxWorkerCoordinator.shared.activeMode
                activeWorkerPID = TvboxWorkerCoordinator.shared.activeWorkerPID
                fallbackReason = TvboxWorkerCoordinator.shared.fallbackReason
                updateExportedLogURL()
                if activeMode == .hotspotJIT {
                    TvboxWorkerCoordinator.shared.fetchRemoteHealth { health in
                        DispatchQueue.main.async {
                            self.remoteHealth = health
                            self.updateExportedLogURL()
                        }
                    }
                    TvboxWorkerCoordinator.shared.fetchRemoteMetrics { list in
                        DispatchQueue.main.async {
                            self.remoteMetrics = list
                            self.updateExportedLogURL()
                        }
                    }
                }
            }
        }
    }
}
