import AppKit
import MSMCore
import ServiceManagement
import SwiftUI

/// macOS 顶部状态栏 Icon：采用与底部 Dock 一致的环形占比图标（毛玻璃透明底板）+ 实时可用空间数字。
struct MenuBarLabelView: View {
    @Environment(AppModel.self) private var model

    private static let cachedIcon: NSImage = BrandIconRenderer.cached(pointSize: 18, includeGlassPlate: true)

    private var showFreeText: Bool {
        UserDefaults.standard.object(forKey: "showMenuBarFreeSpace") as? Bool ?? true
    }

    private var statusText: String? {
        if model.isCleaning { return "清理中" }
        if model.isScanning {
            if let p = model.scanProgress, p.steps > 0 {
                let pct = Int(Double(min(p.step, p.steps)) / Double(p.steps) * 100)
                return "\(pct)%"
            }
            return "扫描中"
        }
        if !model.aiRunning.isEmpty { return "AI \(model.aiRunning.count)" }
        guard showFreeText else { return nil }
        return Format.bytes(model.volume.free)
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(nsImage: Self.cachedIcon)
                .renderingMode(.original)
            if let statusText {
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
            }
        }
    }
}

/// 状态栏下拉液态玻璃控制中枢：与原型完全一致的通透分层、毛玻璃 Dock 同款图标、快照与实时空间差额提示、以及全套液态玻璃胶囊按钮。
struct MenuBarHubView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow
    @State private var topFolders: [TopItem] = []

    private struct TopItem: Identifiable {
        let id: String
        let name: String
        let path: String
        let bytes: Int64
        let color: Color
    }

    private var busy: Bool {
        model.isScanning || model.isCleaning || model.deletingSnapshots
    }

    private var usedRatio: Double {
        guard model.volume.total > 0 else { return 0 }
        return min(1, max(0, Double(model.volume.used) / Double(model.volume.total)))
    }

    /// 实时可用空间相对最新快照可用空间的漂移（例如快照是 9 小时前 93.7 GB，现在实时 56.6 GB → -37.1 GB）。
    private var liveDriftFromSnapshot: Int64? {
        guard let latest = model.latestSession else { return nil }
        let delta = model.volume.free - latest.volumeFree
        return abs(delta) >= 500_000_000 ? delta : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection
            liveActivityBanner
            capacityCard
            if let summary = model.advice?.summary, !summary.isEmpty {
                adviceCard(summary)
            }
            cleanupQueueCard
            footerActions
        }
        .padding(14)
        .frame(width: 384)
        .background {
            ZStack {
                BehindWindowGlass(material: .underWindowBackground, blendingMode: .behindWindow, state: .active)
                WorkspaceStyle.smokedGlassFill(for: scheme, opacity: scheme == .dark ? 0.78 : 0.72)
            }
        }
        .task(id: "\(model.snapshotRevision)-\(model.latestSession?.id ?? 0)") {
            await loadTopFolders()
        }
        .onAppear {
            model.refreshVolumeInfo()
        }
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            BrandGlassIcon(size: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.primaryRoot == "/" ? "Macintosh HD" : PathUtil.display(model.primaryRoot ?? "/"))
                        .font(.system(size: 13.5, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Circle()
                        .fill(model.keepRunningInMenuBar ? Color.green : Color.secondary)
                        .frame(width: 6, height: 6)
                        .shadow(color: model.keepRunningInMenuBar ? Color.green.opacity(0.8) : .clear, radius: 4)
                }
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(Format.bytes(model.volume.free))
                    .font(.system(size: 15.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(usedRatio > 0.90 ? Color.orange : Color.cyan)
                Text("可用 / \(Format.bytes(model.volume.total))")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var subtitleText: String {
        if model.isScanning { return model.scanProgress?.phase ?? "正在增量扫描…" }
        if model.isCleaning { return model.cleanupProgress?.phase ?? "正在安全清理…" }
        if let latest = model.latestSession {
            return "后台驻留 · 快照 #\(latest.id)（\(Format.relative(latest.finishedAt))）"
        }
        return model.config.patrol.scheduleLabel
    }

    @ViewBuilder
    private var liveActivityBanner: some View {
        if model.isScanning || model.isCleaning || !model.aiRunning.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(activityHeadline)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    if let progress = model.scanProgress, model.isScanning, progress.elapsed >= 1 {
                        Text(Format.duration(progress.elapsed))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if model.isScanning {
                        Button(model.isCancellingScan ? "停止中" : (model.scanIsCalibration ? "暂停" : "取消")) {
                            model.cancelScan()
                        }
                        .buttonStyle(GlassButtonStyle(tone: .destructive, compact: true))
                        .disabled(model.isCancellingScan)
                    }
                }
                if let current = model.scanProgress?.current, model.isScanning {
                    Text(PathUtil.display(current))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(11)
            .background(WorkspaceStyle.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(WorkspaceStyle.accent.opacity(0.32), lineWidth: 0.6)
            )
        } else if let banner = model.activeBanners.first {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(banner.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(2)
                    if let detail = banner.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                if let actionTitle = banner.actionTitle, let action = banner.action {
                    Button(actionTitle) {
                        model.perform(action)
                    }
                    .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
                    .disabled(busy)
                }
            }
            .padding(10)
            .background(Color.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.6)
            )
        } else if let result = model.completedCleanup {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("已安全移除 \(Format.bytes(result.run.removedBytes))")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                Spacer()
                Button("知道了") { model.dismissStatus() }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
            }
            .padding(10)
            .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
    }

    private var activityHeadline: String {
        if model.isCleaning {
            if let p = model.cleanupProgress {
                return "正在清理 \(min(p.index + 1, max(p.total, 1)))/\(max(p.total, 1)) · \(Format.bytes(p.bytesDone))"
            }
            return "正在执行安全清理…"
        }
        if model.isScanning { return "刷新 \(PathUtil.display(model.scanPath))" }
        return "常驻 AI 正在分析 \(model.aiRunning.count) 项…"
    }

    private var capacityCard: some View {
        let total = max(Int64(1), model.volume.total)
        let topSum = topFolders.reduce(Int64(0)) { $0 + $1.bytes }
        let other = max(Int64(0), model.volume.used - topSum)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("整盘空间分布")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("已用 \(Int(usedRatio * 100))% · \(Format.bytes(model.volume.used))")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(usedRatio > 0.9 ? Color.orange : Color.secondary)
            }

            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(topFolders) { item in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(item.color)
                            .frame(width: max(3, geo.size.width * CGFloat(item.bytes) / CGFloat(total)))
                    }
                    if other > 0 {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.cyan.opacity(0.30))
                            .frame(width: max(2, geo.size.width * CGFloat(other) / CGFloat(total)))
                    }
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.primary.opacity(0.10))
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)

            if let drift = liveDriftFromSnapshot, let latest = model.latestSession {
                HStack(spacing: 5) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    Text("较快照 #\(latest.id)（当时可用 \(Format.bytes(latest.volumeFree))）实时变化 \(Format.delta(drift))")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.top, 1)
            }

            if !topFolders.isEmpty {
                VStack(spacing: 3) {
                    ForEach(topFolders.prefix(4)) { item in
                        Button {
                            openMainAndReveal(path: item.path)
                        } label: {
                            HStack(spacing: 7) {
                                Circle().fill(item.color).frame(width: 7, height: 7)
                                Text(item.name)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(Format.bytes(item.bytes))
                                    .font(.system(size: 12, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(scheme == .dark ? 0.06 : 0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(WorkspaceStyle.specularRim(for: scheme), lineWidth: 0.6)
        )
    }

    private func adviceCard(_ summary: String) -> some View {
        Button {
            openMainWorkspace(page: .agent)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WorkspaceStyle.indigo)
                    Text("本地增长归因（基于最新快照）")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(WorkspaceStyle.indigo)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Text(summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.84))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                LinearGradient(
                    colors: [WorkspaceStyle.indigo.opacity(0.14), WorkspaceStyle.accent.opacity(0.06)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(WorkspaceStyle.indigo.opacity(0.28), lineWidth: 0.6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var cleanupQueueCard: some View {
        let queuedCount = model.manualCleanupQueue.count
        let queuedBytes = model.manualCleanupTotalBytes
        let ruleBytes = model.ruleFolders.reduce(Int64(0)) { $0 + model.defaultBytes(of: $1) }

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(queuedCount > 0 ? "待清理清单 · \(queuedCount) 项" : (ruleBytes > 0 ? "规则可清理估算" : "清理规则状态"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(queuedCount > 0 ? Color.orange : Color.secondary)
                if queuedCount > 0 {
                    Text(Format.bytes(queuedBytes))
                        .font(.system(size: 16.5, weight: .bold))
                        .monospacedDigit()
                } else if ruleBytes > 0 {
                    Text(Format.bytes(ruleBytes))
                        .font(.system(size: 16.5, weight: .bold))
                        .monospacedDigit()
                } else {
                    Text(model.config.enabledRuleCount == 0 ? "按开发类型启用规则" : "当前无命中可清理项")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
            Spacer(minLength: 4)
            Button {
                model.scan()
            } label: {
                let needsCalibration = model.pendingCalibrationReason != nil
                Label(
                    needsCalibration ? "开始校准" : "增量刷新",
                    systemImage: needsCalibration ? "wrench.and.screwdriver" : "bolt.fill"
                )
            }
            .buttonStyle(GlassButtonStyle(tone: model.pendingCalibrationReason != nil ? .amber : .subtle, compact: true))
            .disabled(busy)

            Button {
                if queuedCount == 0 && model.config.enabledRuleCount == 0 {
                    openMainWorkspace(page: .profiles)
                } else {
                    openMainWorkspace(page: .cleanup)
                }
            } label: {
                Text(queuedCount > 0 ? "去清理" : (model.config.enabledRuleCount == 0 ? "去配置" : "候选"))
            }
            .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
        }
        .padding(12)
        .background(Color.primary.opacity(scheme == .dark ? 0.06 : 0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(WorkspaceStyle.specularRim(for: scheme), lineWidth: 0.6)
        )
    }

    private var footerActions: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                Button {
                    openMainWorkspace(page: model.page)
                } label: {
                    Label("打开主工作台", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(GlassButtonStyle(tone: .accent))

                Button {
                    openMainWorkspace(page: .settings)
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(GlassButtonStyle(tone: .subtle))
                .help("设置与后台服务")
            }

            HStack {
                Label(
                    model.keepRunningInMenuBar ? "点红灯后保持后台驻留" : "关闭窗口即退出",
                    systemImage: model.keepRunningInMenuBar ? "checkmark.circle.fill" : "pause.circle"
                )
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                Spacer()
                Button("退出 ⌘Q") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(GlassButtonStyle(tone: .destructive, compact: true))
            }
        }
    }

    private func openMainWorkspace(page: Page) {
        NSApp.setActivationPolicy(.regular)
        if page == .cleanup {
            model.openCleanup(scope: model.primaryRoot ?? "/")
        } else {
            model.navigate(page: page)
        }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openMainAndReveal(path: String) {
        NSApp.setActivationPolicy(.regular)
        model.reveal(inDisk: path)
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadTopFolders() async {
        guard let reader = model.reader else { return }
        let root = model.primaryRoot ?? "/"
        let colors: [Color] = [.blue, .indigo, .pink, .orange, .teal]
        let items: [TopItem] = await Task.detached(priority: .utility) {
            guard let rootID = try? reader.nodeID(for: root) else { return [] }
            let children = ((try? reader.children(of: rootID)) ?? [])
                .filter { !$0.nodeFlags.contains(.skipped) && $0.totalBytes > 0 }
                .sorted { $0.totalBytes > $1.totalBytes }
                .prefix(5)
            return children.enumerated().map { idx, node in
                let fullPath = PathUtil.join(root, node.name)
                return TopItem(id: fullPath, name: node.name, path: fullPath, bytes: node.totalBytes, color: colors[idx % colors.count])
            }
        }.value
        if !Task.isCancelled {
            topFolders = items
        }
    }
}

/// 登录时自动启动（macOS 13+ 原生 ServiceManagement，无需额外 Helper）。
enum LaunchAtLoginManager {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) -> String? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
