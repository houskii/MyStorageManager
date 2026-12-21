import MSMCore
import SwiftUI

/// 顶部中置悬浮「存储灵动岛」：零布局位移承接实时扫描、AI 分析、清理进度、待清理双活分裂及可展开空间摘要。
struct StorageDynamicIsland: View {
    @Environment(AppModel.self) private var model
    @State private var expanded = false

    private enum Mode {
        case idle, scanning, aiRunning, cleaning, done
    }

    private var mode: Mode {
        if model.isCleaning { return .cleaning }
        if model.isScanning { return .scanning }
        if !model.aiRunning.isEmpty || model.patrolBusy { return .aiRunning }
        if model.completedCleanup != nil || model.toast != nil { return .done }
        return .idle
    }

    private var hasQueueSatellite: Bool {
        !expanded && !model.manualCleanupQueue.isEmpty && mode != .done
    }

    private var usedRatio: Double {
        guard model.volume.total > 0 else { return 0 }
        return min(1, max(0, Double(model.volume.used) / Double(model.volume.total)))
    }

    var body: some View {
        HStack(alignment: .top, spacing: hasQueueSatellite ? 8 : 0) {
            mainPill
            if hasQueueSatellite {
                satellitePill
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.65, anchor: .leading).combined(with: .opacity),
                        removal: .scale(scale: 0.65, anchor: .leading).combined(with: .opacity)
                    ))
            }
        }
        .animation(SpatialMetrics.spring, value: expanded)
        .animation(SpatialMetrics.spring, value: mode)
        .animation(SpatialMetrics.spring, value: hasQueueSatellite)
        .animation(SpatialMetrics.spring, value: model.manualCleanupQueue.count)
    }

    private var mainPill: some View {
        let shape = RoundedRectangle(
            cornerRadius: expanded ? SpatialMetrics.islandExpandedRadius : SpatialMetrics.islandCompactHeight / 2,
            style: .continuous
        )
        return VStack(spacing: 0) {
            compactBar
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(SpatialMetrics.spring) {
                        expanded.toggle()
                    }
                }

            if expanded {
                expandedContent
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .frame(width: pillWidth)
        .background(.ultraThickMaterial, in: shape)
        .overlay(shape.strokeBorder(rimGradient, lineWidth: 0.75))
        .shadow(color: shadowColor, radius: expanded ? 28 : 16, y: expanded ? 12 : 6)
    }

    private var pillWidth: CGFloat {
        if expanded { return 520 }
        switch mode {
        case .idle: return 296
        case .scanning, .aiRunning, .cleaning: return 366
        case .done: return 352
        }
    }

    private var rimGradient: LinearGradient {
        switch mode {
        case .done where model.completedCleanup != nil:
            return LinearGradient(colors: [Color.green.opacity(0.6), Color.green.opacity(0.2)], startPoint: .top, endPoint: .bottom)
        case .cleaning:
            return LinearGradient(colors: [Color.orange.opacity(0.6), Color.orange.opacity(0.2)], startPoint: .top, endPoint: .bottom)
        case .scanning, .aiRunning:
            return LinearGradient(colors: [WorkspaceStyle.accent.opacity(0.55), WorkspaceStyle.indigo.opacity(0.2)], startPoint: .top, endPoint: .bottom)
        default:
            return WorkspaceStyle.specularRim
        }
    }

    private var shadowColor: Color {
        switch mode {
        case .done where model.completedCleanup != nil: return Color.green.opacity(0.22)
        case .cleaning: return Color.orange.opacity(0.20)
        default: return Color.black.opacity(0.22)
        }
    }

    private var compactBar: some View {
        HStack(spacing: 9) {
            leadingIndicator
            Text(compactTitle)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            trailingMetric
            if expanded {
                Button {
                    withAnimation(SpatialMetrics.spring) { expanded = false }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .frame(height: SpatialMetrics.islandCompactHeight)
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        switch mode {
        case .idle:
            ZStack {
                Circle().stroke(Color.primary.opacity(0.14), lineWidth: 2.2)
                Circle()
                    .trim(from: 0, to: usedRatio)
                    .stroke(usedRatio > 0.9 ? Color.orange : WorkspaceStyle.accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
        case .scanning, .aiRunning, .cleaning:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 16, height: 16)
        case .done:
            Image(systemName: model.completedCleanup != nil ? "checkmark.circle.fill" : "info.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(model.completedCleanup != nil ? Color.green : WorkspaceStyle.accent)
        }
    }

    private var compactTitle: String {
        switch mode {
        case .idle:
            let root = model.primaryRoot ?? "/"
            return root == "/" ? "Macintosh HD" : PathUtil.display(root)
        case .scanning:
            let phase = model.scanProgress?.phase ?? ""
            return "扫描 \(PathUtil.display(model.scanPath))" + (phase.isEmpty ? "" : " · \(phase)")
        case .aiRunning:
            if model.patrolBusy { return "巡检 Agent 整盘分析中…" }
            return "常驻 AI 分析 \(model.aiRunning.count) 项"
        case .cleaning:
            if let p = model.cleanupProgress {
                return p.phase == "更新缓存"
                    ? "正在回写目录缓存…"
                    : "正在清理 \(min(p.index + 1, max(p.total, 1)))/\(max(p.total, 1))"
            }
            return "正在安全清理…"
        case .done:
            if let result = model.completedCleanup {
                return "释放完成 · 移除 \(Format.bytes(result.run.removedBytes))"
            }
            return model.toast ?? ""
        }
    }

    @ViewBuilder
    private var trailingMetric: some View {
        switch mode {
        case .idle:
            Text("\(Format.bytes(model.volume.free)) 可用")
                .font(.system(size: 11.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(usedRatio > 0.9 ? Color.orange : WorkspaceStyle.accent)
        case .scanning:
            if let p = model.scanProgress {
                if p.steps > 0 {
                    Text("\(min(p.step, p.steps))/\(p.steps)")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(WorkspaceStyle.accent)
                } else if p.directories > 0 {
                    Text("\(p.directories) 目录")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        case .aiRunning:
            Text(model.config.ai.backendTitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .cleaning:
            if let p = model.cleanupProgress {
                Text(Format.bytes(p.bytesDone))
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.orange)
            }
        case .done:
            Button("知道了") {
                withAnimation(SpatialMetrics.spring) { model.dismissStatus() }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
    }

    private var satellitePill: some View {
        Button {
            withAnimation(SpatialMetrics.spring) {
                model.openCleanup(scope: model.primaryRoot ?? "/")
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 7, height: 7)
                Text("待清 \(model.manualCleanupQueue.count) 项 · \(Format.bytes(model.manualCleanupTotalBytes))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
            }
            .padding(.horizontal, 12)
            .frame(height: SpatialMetrics.islandCompactHeight)
            .background(.ultraThickMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.75))
            .shadow(color: Color.orange.opacity(0.18), radius: 12, y: 4)
        }
        .buttonStyle(.plain)
        .help("点击打开待清理清单")
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().opacity(0.4)

            if let p = model.scanProgress, model.isScanning {
                VStack(alignment: .leading, spacing: 5) {
                    if p.steps > 0 {
                        ProgressView(value: Double(min(p.step, p.steps)), total: Double(p.steps))
                            .tint(WorkspaceStyle.accent)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    if let cur = p.current {
                        Text(PathUtil.display(cur))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("本地状态摘要", systemImage: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WorkspaceStyle.indigo)
                    Text(model.advice?.summary ?? (model.latestSession.map { "最近快照 #\($0.id) · \(Format.dateTime($0.finishedAt))" } ?? "点击「智能扫描」建立首次目录缓存"))
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(0.86))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text("待清理清单")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(Format.bytes(model.manualCleanupTotalBytes))
                        .font(.system(size: 16, weight: .bold))
                        .monospacedDigit()
                    Text("\(model.manualCleanupQueue.count) 项已加入")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 132, alignment: .leading)
                .padding(10)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            HStack(spacing: 8) {
                Button {
                    model.scan()
                } label: {
                    Label("增量刷新", systemImage: "bolt.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.isScanning || model.isCleaning)

                Button {
                    withAnimation(SpatialMetrics.spring) {
                        expanded = false
                        model.navigate(page: .agent)
                    }
                } label: {
                    Label("整盘分析", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button {
                    withAnimation(SpatialMetrics.spring) {
                        expanded = false
                        model.openCleanup(scope: model.primaryRoot ?? "/")
                    }
                } label: {
                    Label("清理候选", systemImage: "paintbrush")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }
}
