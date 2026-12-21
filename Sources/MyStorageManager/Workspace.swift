import MSMCore
import SwiftUI

enum SpatialMetrics {
    static let windowInset: CGFloat = 8
    static let panelRadius: CGFloat = 16
    static let cardRadius: CGFloat = 16
    static let innerRadius: CGFloat = 10
    static let itemRadius: CGFloat = 8
    static let islandCompactHeight: CGFloat = 36
    static let islandExpandedRadius: CGFloat = 24
    static let spring = Animation.spring(response: 0.38, dampingFraction: 0.82)
    static let snappySpring = Animation.spring(response: 0.30, dampingFraction: 0.84)
}

enum WorkspaceStyle {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.42, green: 0.62, blue: 1.0, alpha: 1)
            : NSColor(srgbRed: 0.04, green: 0.46, blue: 0.96, alpha: 1)
    })
    static let indigo = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.65, green: 0.62, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.34, green: 0.29, blue: 0.92, alpha: 1)
    })
    static let paper = Color(nsColor: .textBackgroundColor)
    static let canvas = Color(nsColor: .windowBackgroundColor)

    static let specularRim = LinearGradient(
        colors: [Color.white.opacity(0.32), Color.white.opacity(0.08), Color.white.opacity(0.03)],
        startPoint: .top,
        endPoint: .bottom
    )
}

extension View {
    /// 苹果液态玻璃 / 毛玻璃材质表面 + 连续曲率同心圆角 + 0.5pt 顶部镜面高光边。
    func glassSurface(
        cornerRadius: CGFloat = SpatialMetrics.cardRadius,
        material: Material = .regularMaterial,
        elevated: Bool = false
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(material, in: shape)
            .overlay(shape.strokeBorder(WorkspaceStyle.specularRim, lineWidth: 0.5))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
            .shadow(
                color: Color.black.opacity(elevated ? 0.22 : 0.08),
                radius: elevated ? 22 : 8,
                y: elevated ? 10 : 3
            )
    }

    func glassCapsule(material: Material = .regularMaterial, elevated: Bool = true) -> some View {
        self
            .background(material, in: Capsule())
            .overlay(Capsule().strokeBorder(WorkspaceStyle.specularRim, lineWidth: 0.5))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            .shadow(
                color: Color.black.opacity(elevated ? 0.20 : 0.08),
                radius: elevated ? 18 : 6,
                y: elevated ? 8 : 2
            )
    }
}

/// 纯矢量 SF Symbol 渐变圆角徽章（无任何 Emoji，遵循 macOS 系统设置风格）。
struct AppleIconBadge: View {
    var symbol: String
    var colors: [Color]
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.5)
            )
            .shadow(color: (colors.first ?? .blue).opacity(0.28), radius: 4, y: 2)
    }
}

struct WorkspaceHeader<Actions: View>: View {
    var page: Page
    var actions: Actions

    init(_ page: Page, @ViewBuilder _ actions: () -> Actions) {
        self.page = page
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 12) {
            AppleIconBadge(symbol: page.symbol, colors: [WorkspaceStyle.accent, WorkspaceStyle.indigo], size: 32)
            Text(page.title)
                .font(.system(size: 20, weight: .bold))
                .tracking(-0.3)
            Spacer()
            actions.controlSize(.regular)
        }
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 0.5)
        }
    }
}

struct WorkspaceCard<Content: View>: View {
    var title: String
    var content: Content

    init(_ title: String, @ViewBuilder _ content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassSurface(cornerRadius: SpatialMetrics.cardRadius, material: .regularMaterial)
    }
}

/// macOS Inset Grouped 风格分组区块：统一标题 + 连续曲率玻璃容器，内部行用细分割线区隔，避免盒中套盒。
struct AppleGroupedSection<Content: View>: View {
    var title: String
    var trailing: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !title.isEmpty {
                HStack {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let trailing {
                        Text(trailing)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 8)
            }
            VStack(spacing: 0) {
                content
            }
            .glassSurface(cornerRadius: SpatialMetrics.cardRadius, material: .regularMaterial)
        }
    }
}

struct WorkspaceSidebar: View {
    @Environment(AppModel.self) private var model
    @Namespace private var navSpace
    private let accent = WorkspaceStyle.accent

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                AppleIconBadge(symbol: "square.3.layers.3d", colors: [WorkspaceStyle.indigo, .cyan], size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("MyStorage")
                        .font(.system(size: 14, weight: .bold))
                        .tracking(-0.3)
                    Text(version)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.top, 12)
            .padding(.bottom, 14)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    group("空间拓扑")
                    entry(.disk, detail: Format.bytes(model.volume.free))
                    entry(.git, count: model.inventory?.groups.count ?? 0)
                    entry(.history, count: model.report?.regrowth.count ?? 0, tintOrange: true)

                    group("治理与规则")
                    entry(.cleanup, count: model.manualCleanupQueue.count, tintOrange: true)
                    entry(.profiles, detail: model.config.developerProfiles.isEmpty ? "未配置" : "")
                    entry(.watch, count: model.watched.count)

                    group("引擎与工具")
                    entry(.storage, count: model.sessions.count)
                    entry(.cli)
                }
            }

            Spacer(minLength: 8)

            patrolMiniCard
                .padding(.bottom, 8)

            entry(.settings, detail: model.keepRunningInMenuBar ? "常驻" : "")
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .frame(width: 210)
        .glassSurface(cornerRadius: SpatialMetrics.panelRadius, material: .regularMaterial)
    }

    private var patrolMiniCard: some View {
        let isAgentActive = model.page == .agent || model.page == .patrol
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(SpatialMetrics.spring) { model.navigate(page: .agent) }
            } label: {
                HStack(spacing: 9) {
                    AppleIconBadge(symbol: "sparkles", colors: [.purple, WorkspaceStyle.accent], size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("巡检 Agent")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(model.patrolBusy ? "分析中…" : model.config.ai.backendTitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().opacity(0.45)

            HStack(spacing: 5) {
                Circle()
                    .fill(model.config.patrol.dailyHour != nil ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(model.config.patrol.scheduleLabel)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    withAnimation(SpatialMetrics.spring) { model.navigate(page: .patrol) }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(accent)
                        .frame(width: 22, height: 22)
                        .background(accent.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .help("自定义静默巡检")
            }
        }
        .padding(10)
        .background(
            LinearGradient(
                colors: [WorkspaceStyle.indigo.opacity(isAgentActive ? 0.18 : 0.09), accent.opacity(0.05)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(WorkspaceStyle.indigo.opacity(isAgentActive ? 0.55 : 0.2), lineWidth: 0.75)
        )
    }

    private func group(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    private func entry(_ page: Page, count: Int = 0, detail: String = "", tintOrange: Bool = false) -> some View {
        let active = model.page == page || (model.page == .diff && page == .disk)
        return Button {
            withAnimation(SpatialMetrics.spring) {
                if page == .cleanup {
                    model.openCleanup(scope: model.primaryRoot ?? "/")
                } else {
                    model.navigate(page: page)
                }
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: page.symbol)
                    .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                    .frame(width: 18)
                    .foregroundStyle(active ? accent : .secondary)
                Text(page.title)
                    .font(.system(size: 13, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.76))
                Spacer(minLength: 0)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(tintOrange ? Color.orange : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            (tintOrange ? Color.orange.opacity(0.16) : Color.primary.opacity(0.07)),
                            in: Capsule()
                        )
                } else if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .contentShape(Rectangle())
            .background {
                if active {
                    RoundedRectangle(cornerRadius: SpatialMetrics.itemRadius, style: .continuous)
                        .fill(accent.opacity(0.15))
                        .overlay(
                            RoundedRectangle(cornerRadius: SpatialMetrics.itemRadius, style: .continuous)
                                .strokeBorder(accent.opacity(0.28), lineWidth: 0.5)
                        )
                        .matchedGeometryEffect(id: "activeSidebarItem", in: navSpace)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
