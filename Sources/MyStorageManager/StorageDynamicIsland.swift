import MSMCore
import SwiftUI

/// 窗内按需浮现的底部悬浮状态胶囊：
/// - 平时完全隐身（0 占位），仅在扫描、AI 分析、安全清理、结果/错误提示或存在待清理队列时从底部轻盈浮现；
/// - 锚定在工作区底部居中，绝不遮挡顶部标题栏与筛选条；
/// - 强制内部 `.colorScheme(.dark)` 以确保浅色系统外观下进度菊花与文字同样清晰锐利；
/// - 长文本错误自动在胶囊内多行换行，绝不溢出边界。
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

    private var isErrorNotice: Bool {
        guard mode == .done, model.completedCleanup == nil, let toast = model.toast else { return false }
        return toast.contains("失败") || toast.contains("待校准") || toast.contains("错误") || toast.contains("无法")
    }

    private var isLongNotice: Bool {
        mode == .done && headline.count > 26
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
                .environment(\.colorScheme, .dark)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(SpatialMetrics.spring, value: mode)
        .animation(SpatialMetrics.spring, value: model.manualCleanupQueue.count)
    }

    private var activityPill: some View {
        let shape = RoundedRectangle(cornerRadius: isLongNotice ? 16 : 999, style: .continuous)
        return HStack(alignment: isLongNotice ? .top : .center, spacing: 10) {
            leadingIcon
                .padding(.top, isLongNotice ? 2 : 0)

            Text(headline)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(isLongNotice ? 3 : 1)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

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
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.18), in: Capsule())
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isLongNotice ? 10 : 8)
        .frame(minHeight: 36)
        .background(Color(red: 0.08, green: 0.09, blue: 0.14).opacity(0.95), in: shape)
        .overlay(shape.strokeBorder(rimColor, lineWidth: 0.9))
        .shadow(color: Color.black.opacity(0.32), radius: 16, y: 6)
        .frame(maxWidth: 540)
    }

    @ViewBuilder
    private var leadingIcon: some View {
        switch mode {
        case .scanning, .aiRunning, .cleaning:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 15, height: 15)
        case .done:
            if model.completedCleanup != nil {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.green)
            } else if isErrorNotice {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.orange)
            } else {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.cyan)
            }
        default:
            EmptyView()
        }
    }

    private var headline: String {
        switch mode {
        case .scanning:
            let target = PathUtil.display(model.scanPath)
            let phase = (model.scanProgress?.phase ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if phase.isEmpty || phase == "扫描" {
                return "正在扫描 \(target)"
            }
            return "扫描 \(target) · \(phase)"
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
            if p.directories > 0 { return "\(p.directories.formatted()) 目录" }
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
        case .done where isErrorNotice: return Color.orange.opacity(0.65)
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
            .frame(height: 36)
            .background(Color(red: 0.08, green: 0.09, blue: 0.14).opacity(0.95), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.55), lineWidth: 0.9))
            .shadow(color: Color.black.opacity(0.32), radius: 14, y: 5)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("点击打开待清理清单")
    }
}
