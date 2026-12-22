import MSMCore
import SwiftUI

/// 全应用统一的 4 级状态与报错分级体系：
/// - L1 `blocking`：无法打开数据库等阻断性错误（整页空态卡片）
/// - L2 `actionable`：需要用户决策或恢复动作的问题，如待校准、定时扫描失败、规则失效（顶栏下上下文横幅，持久化至恢复）
/// - L3 `degraded`：部分降级但不影响主流程，如超大慢目录冷却延后、受限目录未展开（轻量可点微标）
/// - L4 `transient`：瞬态操作反馈，如刷新完成、已复制、已加入队列（底部胶囊 4 秒自动消失）
enum NoticeSeverity: String, Equatable {
    case blocking
    case actionable
    case degraded
    case transient
}

enum NoticeAction: Equatable {
    case startCalibration
    case retryScan
    case openPermissionSettings
    case openStorage
    case openProfiles
    case openCleanup
}

struct AppNotice: Identifiable, Equatable {
    let id: String
    let severity: NoticeSeverity
    let title: String
    let detail: String?
    let actionTitle: String?
    let action: NoticeAction?
    let isPositive: Bool
    let timestamp: Date

    init(
        id: String = UUID().uuidString,
        severity: NoticeSeverity,
        title: String,
        detail: String? = nil,
        actionTitle: String? = nil,
        action: NoticeAction? = nil,
        isPositive: Bool = false,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
        self.actionTitle = actionTitle
        self.action = action
        self.isPositive = isPositive
        self.timestamp = timestamp
    }
}

/// L2 需恢复级上下文横幅：紧贴顶栏/控制条下方展示，不遮挡内容，附直接恢复 CTA 与可选技术明细。
struct NoticeBannerStrip: View {
    @Environment(AppModel.self) private var model
    let notices: [AppNotice]
    @State private var expandedIDs: Set<String> = []

    var body: some View {
        if !notices.isEmpty {
            VStack(spacing: 6) {
                ForEach(notices) { notice in
                    bannerRow(notice)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
    }

    private func bannerRow(_ notice: AppNotice) -> some View {
        let isExpanded = expandedIDs.contains(notice.id)
        let accent: Color = notice.severity == .blocking ? .red : .orange

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: notice.severity == .blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(accent)

                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    if let detail = notice.detail, !detail.isEmpty, isExpanded || detail.count <= 68 {
                        Text(detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                if let detail = notice.detail, detail.count > 68 {
                    Button(isExpanded ? "收起" : "详情") {
                        withAnimation(SpatialMetrics.snappySpring) {
                            if isExpanded { expandedIDs.remove(notice.id) }
                            else { expandedIDs.insert(notice.id) }
                        }
                    }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                }

                if let actionTitle = notice.actionTitle, let action = notice.action {
                    Button(actionTitle) {
                        model.perform(action)
                    }
                    .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
                    .disabled(model.isScanning || model.isCleaning || model.deletingSnapshots)
                }

                // 待校准横幅属于真实数据库状态，校准完成自动消失；其他 L2 横幅允许用户暂时收起。
                if !notice.id.hasPrefix("calibration:") {
                    Button {
                        withAnimation(SpatialMetrics.snappySpring) {
                            model.dismissBanner(id: notice.id)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("暂时收起提示")
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.32), lineWidth: 0.7)
        )
    }
}

/// L3 降级提醒微标：用于展示慢目录延后或未授权跳过目录数，不阻断操作，点击可展开说明与直达操作。
struct DegradedNoticePill: View {
    @Environment(AppModel.self) private var model
    let notice: AppNotice
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "info.circle")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(notice.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.orange.opacity(0.11), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.6))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text(notice.title)
                        .font(.system(size: 13, weight: .semibold))
                }
                if let detail = notice.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let actionTitle = notice.actionTitle, let action = notice.action {
                    HStack {
                        Spacer()
                        Button(actionTitle) {
                            showPopover = false
                            model.perform(action)
                        }
                        .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                    }
                }
            }
            .padding(14)
            .frame(width: 300, alignment: .leading)
        }
    }
}
