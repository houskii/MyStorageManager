import MSMCore
import SwiftUI

/// 窗内按需浮现的异步任务动态胶囊：平时完全隐身（0 占位），仅在扫描、AI 分析、安全清理、结果提示或存在待清理队列时从顶部轻盈滑出，绝不推挤下方布局。
struct StorageDynamicIsland: View {
    @Environment(AppModel.self) private var model

    private enum Mode: Equatable {
        case hidden, scanning, aiRunning, cleaning, done, queueOnly
    }

    private var mode: Mode {
        if model.isCleaning { return .cleaning }
        if model.isScanning { return .scanning }
        if !model.aiRunning.isEmpty || model.patrolBusy { return .aiRunning }
        if model.completedCleanup != nil || model.toast != nil { return .done }
        if !model.manualCleanupQueue.isEmpty { return .queueOnly }
        return .hidden
    }

    private var hasQueueSatellite: Bool {
        !model.manualCleanupQueue.isEmpty && (mode == .scanning || mode == .aiRunning || mode == .cleaning)
    }

    var body: some View {
        Group {
            if mode != .hidden {
                HStack(spacing: 8) {
                    if mode == .queueOnly {
                        satellitePill
                    } else {
                        activityPill
                        if hasQueueSatellite {
                            satellitePill
                        }
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(SpatialMetrics.spring, value: mode)
        .animation(SpatialMetrics.spring, value: model.manualCleanupQueue.count)
    }

    private var activityPill: some View {
        HStack(spacing: 9) {
            leadingIcon
            Text(headline)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
            if let metric = trailingText {
                Text(metric)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(metricColor)
                    .fixedSize()
            }
            if mode == .done {
                Button("知道了") {
                    withAnimation(SpatialMetrics.spring) { model.dismissStatus() }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.16), in: Capsule())
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: 460)
        .background(Color(red: 0.06, green: 0.07, blue: 0.11).opacity(0.94), in: Capsule())
        .overlay(Capsule().strokeBorder(rimColor, lineWidth: 0.8))
        .shadow(color: Color.black.opacity(0.45), radius: 16, y: 6)
    }

    @ViewBuilder
    private var leadingIcon: some View {
        switch mode {
        case .scanning, .aiRunning, .cleaning:
            ProgressView()
                .controlSize(.mini)
                .tint(mode == .cleaning ? .orange : .cyan)
                .frame(width: 15, height: 15)
        case .done:
            Image(systemName: model.completedCleanup != nil ? "checkmark.circle.fill" : "info.circle.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(model.completedCleanup != nil ? Color.green : Color.cyan)
        default:
            EmptyView()
        }
    }

    private var headline: String {
        switch mode {
        case .scanning:
            let phase = model.scanProgress?.phase ?? ""
            return "扫描 \(PathUtil.display(model.scanPath))" + (phase.isEmpty ? "" : " · \(phase)")
        case .aiRunning:
            return model.patrolBusy ? "巡检 Agent 整盘分析中…" : "AI 分析 \(model.aiRunning.count) 项"
        case .cleaning:
            if let p = model.cleanupProgress {
                return p.phase == "更新缓存"
                    ? "正在回写目录缓存…"
                    : "正在清理 \(min(p.index + 1, max(p.total, 1)))/\(max(p.total, 1))"
            }
            return "正在安全清理…"
        case .done:
            if let result = model.completedCleanup {
                return "清理完成 · 移除 \(Format.bytes(result.run.removedBytes))"
            }
            return model.toast ?? ""
        default:
            return ""
        }
    }

    private var trailingText: String? {
        switch mode {
        case .scanning:
            guard let p = model.scanProgress else { return nil }
            if p.steps > 0 { return "\(min(p.step, p.steps))/\(p.steps)" }
            if p.directories > 0 { return "\(p.directories) 目录" }
            return nil
        case .aiRunning:
            return model.config.ai.backendTitle
        case .cleaning:
            return model.cleanupProgress.map { Format.bytes($0.bytesDone) }
        default:
            return nil
        }
    }

    private var metricColor: Color {
        switch mode {
        case .cleaning: return .orange
        case .done: return .green
        default: return .cyan
        }
    }

    private var rimColor: Color {
        switch mode {
        case .cleaning: return Color.orange.opacity(0.6)
        case .done where model.completedCleanup != nil: return Color.green.opacity(0.6)
        default: return Color.white.opacity(0.22)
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
                Text("待清理 \(model.manualCleanupQueue.count) 项 · \(Format.bytes(model.manualCleanupTotalBytes))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.65))
            }
            .padding(.horizontal, 13)
            .frame(height: 34)
            .background(Color(red: 0.08, green: 0.08, blue: 0.11).opacity(0.94), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.55), lineWidth: 0.8))
            .shadow(color: Color.black.opacity(0.42), radius: 14, y: 5)
        }
        .buttonStyle(.plain)
        .help("点击打开待清理清单")
    }
}
