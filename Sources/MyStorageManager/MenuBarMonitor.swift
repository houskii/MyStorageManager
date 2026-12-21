import AppKit
import MSMCore
import ServiceManagement
import SwiftUI

/// macOS 顶部状态栏 Icon：实时展示可用空间、扫描 / AI / 清理状态及待清理徽标。
struct MenuBarLabelView: View {
    @Environment(AppModel.self) private var model

    private var showFreeText: Bool {
        UserDefaults.standard.object(forKey: "showMenuBarFreeSpace") as? Bool ?? true
    }

    private var symbolName: String {
        if model.isCleaning { return "trash.circle.fill" }
        if model.isScanning { return "arrow.triangle.2.circlepath.circle.fill" }
        if !model.aiRunning.isEmpty || model.patrolBusy { return "sparkles" }
        if !model.manualCleanupQueue.isEmpty { return "internaldrive.fill" }
        return "internaldrive"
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
        HStack(spacing: 4) {
            Image(systemName: symbolName)
                .symbolRenderingMode(.hierarchical)
            if let statusText {
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
            }
        }
    }
}

/// 状态栏下拉的液态玻璃控制中枢（取代重型窗内弹窗，主窗口关闭后依然随时可用）。
struct MenuBarHubView: View {
    @Environment(AppModel.self) private var model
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
        .frame(width: 376)
        .background(.ultraThinMaterial)
        .task(id: "\(model.snapshotRevision)-\(model.latestSession?.id ?? 0)") {
            await loadTopFolders()
        }
        .onAppear {
            model.refreshVolumeInfo()
        }
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            AppleIconBadge(symbol: "internaldrive.fill", colors: [WorkspaceStyle.accent, WorkspaceStyle.indigo], size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.primaryRoot == "/" ? "Macintosh HD" : PathUtil.display(model.primaryRoot ?? "/"))
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Circle()
                        .fill(model.keepRunningInMenuBar ? Color.green : Color.secondary)
                        .frame(width: 6, height: 6)
                }
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(Format.bytes(model.volume.free))
                    .font(.system(size: 15, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(usedRatio > 0.92 ? Color.orange : WorkspaceStyle.accent)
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
            return "快照 #\(latest.id) · \(Format.relative(latest.finishedAt)) · \(model.config.patrol.scheduleLabel)"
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
                }
                if let current = model.scanProgress?.current, model.isScanning {
                    Text(PathUtil.display(current))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(10)
            .background(WorkspaceStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(WorkspaceStyle.accent.opacity(0.28), lineWidth: 0.5)
            )
        } else if let result = model.completedCleanup {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("已移除 \(Format.bytes(result.run.removedBytes))")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                Spacer()
                Button("知道了") { model.dismissStatus() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            .padding(10)
            .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var activityHeadline: String {
        if model.isCleaning {
            if let p = model.cleanupProgress {
                return "正在清理 \(min(p.index + 1, max(p.total, 1)))/\(max(p.total, 1)) · \(Format.bytes(p.bytesDone))"
            }
            return "正在执行安全清理…"
        }
        if model.isScanning {
            return "刷新 \(PathUtil.display(model.scanPath))"
        }
        return "常驻 AI 正在分析 \(model.aiRunning.count) 项…"
    }

    private var capacityCard: some View {
        let total = max(Int64(1), model.volume.total)
        let topSum = topFolders.reduce(Int64(0)) { $0 + $1.bytes }
        let other = max(Int64(0), model.volume.used - topSum)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("空间分布")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("已用 \(Int(usedRatio * 100))%")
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
                            .fill(Color.secondary.opacity(0.35))
                            .frame(width: max(2, geo.size.width * CGFloat(other) / CGFloat(total)))
                    }
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.primary.opacity(0.08))
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)

            if !topFolders.isEmpty {
                VStack(spacing: 4) {
                    ForEach(topFolders.prefix(4)) { item in
                        Button {
                            openMainAndReveal(path: item.path)
                        } label: {
                            HStack(spacing: 7) {
                                Circle().fill(item.color).frame(width: 7, height: 7)
                                Text(item.name)
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(Format.bytes(item.bytes))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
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
                    Text("本地增长归因")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(WorkspaceStyle.indigo)
                    Spacer()
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Text(summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.86))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspaceStyle.indigo.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(WorkspaceStyle.indigo.opacity(0.24), lineWidth: 0.5)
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
                Text(queuedCount > 0 ? "待清理清单 · \(queuedCount) 项" : "规则可清理估算")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(queuedCount > 0 ? Color.orange : Color.secondary)
                Text(Format.bytes(queuedCount > 0 ? queuedBytes : ruleBytes))
                    .font(.system(size: 16, weight: .bold))
                    .monospacedDigit()
            }
            Spacer()
            Button {
                model.scan()
            } label: {
                Label("增量扫描", systemImage: "bolt.fill")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(busy)

            Button {
                openMainWorkspace(page: .cleanup)
            } label: {
                Text(queuedCount > 0 ? "去清理" : "候选")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private var footerActions: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    openMainWorkspace(page: model.page)
                } label: {
                    Label("打开主工作台", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button {
                    openMainWorkspace(page: .settings)
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("设置与后台服务")
            }

            HStack {
                Label(
                    model.keepRunningInMenuBar ? "关闭窗口后后台驻留" : "关闭窗口即退出",
                    systemImage: model.keepRunningInMenuBar ? "checkmark.circle.fill" : "pause.circle"
                )
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                Spacer()
                Button("完全退出") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.red)
            }
            .padding(.horizontal, 2)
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
                return TopItem(
                    id: fullPath,
                    name: node.name,
                    path: fullPath,
                    bytes: node.totalBytes,
                    color: colors[idx % colors.count]
                )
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
