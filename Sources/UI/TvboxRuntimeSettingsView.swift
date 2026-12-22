//
//  TvboxRuntimeSettingsView.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  TVBox 本地运行时状态与运维页面（中文 UI）。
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
    @State private var showClearConfirm = false
    @State private var autoPrewarmEnabled: Bool = TvboxEmbeddedHost.shared.autoPrewarmEnabled

    public init() {}

    public var body: some View {
        List {
            overviewSection
            metricsSection
            actionsSection
            footerSection
        }
        .navigationTitle("TVBox 本地运行时")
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
                .navigationTitle("运行时日志")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button("复制") {
                            UIPasteboard.general.string = displayedLogText
                        }
                        if let url = exportedLogURL {
                            ShareLink(item: url) {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            reloadLogs()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("刷新日志")
                        Button("关闭") {
                            showLogSheet = false
                        }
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
                title: "本机地址",
                value: TvboxLoopbackHTTPServer.shared.baseURLString ?? "未启动",
                color: TvboxLoopbackHTTPServer.shared.baseURLString == nil ? .orange : .primary
            )
            statusRow(
                title: "JVM 状态",
                value: jvmStatusText,
                color: snapshot.jvmFailed ? .red : (snapshot.jvmStarted ? .green : .secondary)
            )
            statusRow(title: "堆内存上限", value: "\(snapshot.heapLimitMB) MB")
            statusRow(title: "并发上限", value: "\(snapshot.maxConcurrency)")
            statusRow(title: "插件版本", value: TvboxEmbeddedHost.serviceVersion)
            statusRow(title: "运行时版本", value: snapshot.runtimeVersion)
            statusRow(
                title: "请求统计",
                value: "活跃 \(snapshot.queue.active) · 等待 \(snapshot.queue.waiting) · 成功 \(snapshot.queue.completed) · 失败 \(snapshot.queue.failed)"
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
            if snapshot.metrics.isEmpty {
                Text("暂无按源统计数据")
                    .foregroundColor(.secondary)
                    .font(.footnote)
            } else {
                ForEach(snapshot.metrics) { item in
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
            Text("按源统计（\(snapshot.metrics.count)）")
        }
    }

    private var actionsSection: some View {
        Section {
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
                TvboxEmbeddedHost.shared.trimIfStarted()
                statusBanner = snapshot.jvmStarted ? "已投递内存回收指令（trim）" : "JVM 尚未启动，无需回收"
                refresh()
            } label: {
                Label("释放空闲内存", systemImage: "memorychip")
            }

            Button {
                let started = TvboxEmbeddedHost.shared.warmAsync()
                statusBanner = started ? "已在后台触发预热" : "正在预热中，请稍候"
                refresh()
            } label: {
                Label("预热最近使用的源", systemImage: "flame")
            }

            Button {
                TvboxEmbeddedHost.shared.resetMetrics()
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
            Text("本插件按 GPL-3.0 独立开源，仅绑定本机回环地址 127.0.0.1，不会触发局域网权限弹窗。默认在后台静默预热 OpenJDK Zero 与本地已缓存 JAR 的热点类；关闭开关后则仅在首次调用 JAR 源时按需启动。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var runtimeStatusText: String {
        if !snapshot.isAvailable { return "缺少 AppleRuntime 资源" }
        if snapshot.jvmFailed { return "不可用（启动失败）" }
        if TvboxLoopbackHTTPServer.shared.baseURLString == nil { return "HTTP 服务未启动" }
        return snapshot.warming ? "就绪（预热中）" : "就绪"
    }

    private var runtimeStatusColor: Color {
        if !snapshot.isAvailable || snapshot.jvmFailed { return .red }
        if TvboxLoopbackHTTPServer.shared.baseURLString == nil { return .orange }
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

    private func reloadLogs() {
        runtimeLogText = TvboxEmbeddedHost.shared.readRecentLog()
        javaLogText = TvboxEmbeddedHost.shared.readRecentJavaLog()
        exportedLogURL = TvboxEmbeddedHost.shared.exportDiagnosticLogURL()
    }

    private func refresh() {
        snapshot = TvboxEmbeddedHost.shared.snapshot()
        exportedLogURL = TvboxEmbeddedHost.shared.exportDiagnosticLogURL()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = TvboxLoopbackHTTPServer.shared.ensureRunning(preferredPort: 9981)
            DispatchQueue.main.async {
                snapshot = TvboxEmbeddedHost.shared.snapshot()
            }
        }
    }
}
