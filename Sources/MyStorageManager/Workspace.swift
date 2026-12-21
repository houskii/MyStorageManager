import AppKit
import MSMCore
import SwiftUI

enum SpatialMetrics {
    static let windowInset: CGFloat = 10
    static let panelRadius: CGFloat = 15
    static let cardRadius: CGFloat = 14
    static let innerRadius: CGFloat = 10
    static let itemRadius: CGFloat = 9
    static let spring = Animation.spring(response: 0.30, dampingFraction: 0.86)
    static let snappySpring = Animation.spring(response: 0.22, dampingFraction: 0.88)
}

enum WorkspaceStyle {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.24, green: 0.64, blue: 1.0, alpha: 1)
            : NSColor(srgbRed: 0.0, green: 0.46, blue: 0.96, alpha: 1)
    })
    static let indigo = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.66, green: 0.62, blue: 1.0, alpha: 1)
            : NSColor(srgbRed: 0.35, green: 0.34, blue: 0.84, alpha: 1)
    })
    static let paper = Color(nsColor: .textBackgroundColor)
    static let canvas = Color(nsColor: .windowBackgroundColor)

    /// 轻量午夜蓝紫烟熏玻璃层：让底层午夜极光氛围自然透出（0.48~0.72 透光率，绝不死灰，且零叠加实时模糊卡顿）。
    static func smokedGlassFill(for scheme: ColorScheme, opacity: Double) -> Color {
        scheme == .dark
            ? Color(red: 0.055, green: 0.074, blue: 0.128).opacity(opacity)
            : Color.white.opacity(opacity)
    }

    static func specularRim(for scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [Color.white.opacity(0.18), Color.white.opacity(0.06), Color.white.opacity(0.03)],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            return LinearGradient(
                colors: [Color.white.opacity(0.92), Color.black.opacity(0.08)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

/// 窗口根部唯一一层真实 macOS 桌面后折射玻璃视图（硬件加速，不与其他 Material 嵌套）。
struct BehindWindowGlass: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? NSVisualEffectView else { return }
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
    }
}

/// 将宿主 NSWindow 配置为透明全幅玻璃窗体，并确保红黄绿灯稳妥落在悬浮侧栏内部（绝不压边）。
struct LiquidWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window else { return }
            configure(window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            guard let window = nsView?.window else { return }
            configure(window)
        }
    }

    private func configure(_ window: NSWindow) {
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.toolbarStyle = .unified
        // 红黄绿灯下沉至侧栏顶内侧（距离窗口顶边约 18pt，侧栏顶边为 8pt，留出 10pt 干净内边距）
        if let closeBtn = window.standardWindowButton(.closeButton),
           let minBtn = window.standardWindowButton(.miniaturizeButton),
           let zoomBtn = window.standardWindowButton(.zoomButton) {
            for (idx, btn) in [closeBtn, minBtn, zoomBtn].enumerated() {
                btn.setFrameOrigin(NSPoint(x: 20 + CGFloat(idx) * 20, y: 2))
            }
        }
    }
}

struct GlassSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat
    var elevated: Bool
    var tintOpacity: Double

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let darkOpacity = elevated ? 0.84 : max(0.46, min(0.66, 0.46 + tintOpacity * 2.2))
        let lightOpacity = elevated ? 0.90 : 0.72
        content
            .background(
                shape.fill(WorkspaceStyle.smokedGlassFill(for: scheme, opacity: scheme == .dark ? darkOpacity : lightOpacity))
            )
            .overlay(shape.strokeBorder(WorkspaceStyle.specularRim(for: scheme), lineWidth: 0.75))
            .shadow(
                color: Color.black.opacity(elevated ? (scheme == .dark ? 0.44 : 0.14) : (scheme == .dark ? 0.18 : 0.05)),
                radius: elevated ? 20 : 8,
                y: elevated ? 8 : 3
            )
    }
}

extension View {
    func glassSurface(
        cornerRadius: CGFloat = SpatialMetrics.cardRadius,
        material: Material = .regularMaterial,
        elevated: Bool = false,
        tintOpacity: Double = 0.03
    ) -> some View {
        modifier(GlassSurfaceModifier(cornerRadius: cornerRadius, elevated: elevated, tintOpacity: tintOpacity))
    }

    func glassCapsule(material: Material = .regularMaterial, elevated: Bool = true) -> some View {
        modifier(GlassCapsuleModifier(elevated: elevated))
    }
}

struct GlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var elevated: Bool

    func body(content: Content) -> some View {
        content
            .background(
                Capsule().fill(
                    scheme == .dark
                        ? Color(red: 0.09, green: 0.10, blue: 0.14).opacity(0.92)
                        : Color.white.opacity(0.92)
                )
            )
            .overlay(Capsule().strokeBorder(WorkspaceStyle.specularRim(for: scheme), lineWidth: 0.75))
            .shadow(
                color: Color.black.opacity(elevated ? (scheme == .dark ? 0.45 : 0.14) : 0.10),
                radius: elevated ? 16 : 6,
                y: elevated ? 6 : 2
            )
    }
}

/// 纯矢量 SF Symbol 渐变圆角徽章（macOS 原生风格）。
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
    }
}

/// 与底部 Dock 一致的环形存储矢量徽章（毛玻璃底板 + 位图静态缓存，0 帧渲染开销）。
struct BrandGlassIcon: View {
    @Environment(\.colorScheme) private var scheme
    var size: CGFloat = 28

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        ZStack {
            shape.fill(
                LinearGradient(
                    colors: [
                        Color.white.opacity(scheme == .dark ? 0.16 : 0.75),
                        Color.white.opacity(scheme == .dark ? 0.06 : 0.40)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            Image(nsImage: BrandIconRenderer.cached(pointSize: size * 0.84, includeGlassPlate: false))
                .resizable()
                .interpolation(.high)
                .frame(width: size * 0.84, height: size * 0.84)
        }
        .frame(width: size, height: size)
        .overlay(shape.strokeBorder(WorkspaceStyle.specularRim(for: scheme), lineWidth: 0.6))
    }
}

/// 高分矢量图标绘制器（带静态缓存，避免 SwiftUI 视图刷新时重复光栅化导致掉帧）。
@MainActor
enum BrandIconRenderer {
    private static var cache: [String: NSImage] = [:]

    static func cached(pointSize: CGFloat = 18, includeGlassPlate: Bool = true) -> NSImage {
        let key = "\(Int((pointSize * 2).rounded()))-\(includeGlassPlate)"
        if let hit = cache[key] { return hit }
        let rendered = menuBarImage(pointSize: pointSize, includeGlassPlate: includeGlassPlate)
        cache[key] = rendered
        return rendered
    }

    static func menuBarImage(pointSize: CGFloat = 18, includeGlassPlate: Bool = true) -> NSImage {
        let scale: CGFloat = 2
        let px = max(16, Int((pointSize * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else {
            return NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil) ?? NSImage()
        }
        rep.size = NSSize(width: pointSize, height: pointSize)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSGraphicsContext.current?.shouldAntialias = true

        let s = pointSize / 1024.0
        func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
            NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
        }
        func appKitAngle(_ deg: CGFloat) -> CGFloat { 90 - deg }
        func ringSeg(center: NSPoint, inner: CGFloat, outer: CGFloat, from start: CGFloat, to end: CGFloat) -> NSBezierPath {
            let p = NSBezierPath()
            p.appendArc(withCenter: center, radius: outer, startAngle: appKitAngle(start), endAngle: appKitAngle(end), clockwise: true)
            p.appendArc(withCenter: center, radius: inner, startAngle: appKitAngle(end), endAngle: appKitAngle(start), clockwise: false)
            p.close()
            return p
        }

        if includeGlassPlate {
            let plateRect = NSRect(x: 56 * s, y: 56 * s, width: 912 * s, height: 912 * s)
            let plate = NSBezierPath(roundedRect: plateRect, xRadius: 230 * s, yRadius: 230 * s)
            NSGraphicsContext.saveGraphicsState()
            plate.addClip()
            NSGradient(
                colors: [NSColor.white.withAlphaComponent(0.28), NSColor.white.withAlphaComponent(0.10)],
                atLocations: [0, 1], colorSpace: .sRGB
            )?.draw(in: plateRect, angle: -90)
            NSGraphicsContext.restoreGraphicsState()
            NSColor.white.withAlphaComponent(0.38).setStroke()
            plate.lineWidth = max(0.6, 26 * s)
            plate.stroke()
        }

        let center = NSPoint(x: 512 * s, y: 500 * s)
        let outer = (includeGlassPlate ? 310 : 356) * s
        let inner = (includeGlassPlate ? 168 : 194) * s
        let gap: CGFloat = 3.5

        let segments: [(CGFloat, CGFloat, NSColor)] = [
            (0, 138, rgb(64, 152, 255)),
            (138, 226, rgb(48, 210, 200)),
            (226, 284, rgb(88, 218, 124)),
            (284, 318, rgb(172, 136, 255))
        ]
        for (start, end, color) in segments {
            color.setFill()
            ringSeg(center: center, inner: inner, outer: outer, from: start + gap, to: end - gap).fill()
        }

        let pulledStart: CGFloat = 318
        let pulledEnd: CGFloat = 360
        let bisector = (90 - (pulledStart + pulledEnd) / 2) * .pi / 180
        let offset = (includeGlassPlate ? 42 : 48) * s
        let pulledCenter = NSPoint(x: center.x + cos(bisector) * offset, y: center.y + sin(bisector) * offset)
        rgb(255, 178, 56).setFill()
        ringSeg(center: pulledCenter, inner: inner, outer: outer + 14 * s, from: pulledStart + gap, to: pulledEnd - gap).fill()

        let hubR = (includeGlassPlate ? 58 : 66) * s
        rgb(240, 246, 255, 0.92).setFill()
        NSBezierPath(ovalIn: NSRect(x: center.x - hubR, y: center.y - hubR, width: hubR * 2, height: hubR * 2)).fill()

        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: pointSize, height: pointSize))
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }
}

/// 统一苹果液态玻璃胶囊按钮样式（深邃高对比苹果蓝主按钮 + 清爽通透次按钮 + 琥珀清理按钮）。
enum GlassButtonTone {
    case subtle, accent, amber, destructive
}

struct GlassButtonStyle: ButtonStyle {
    var tone: GlassButtonTone = .subtle
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        GlassButtonBody(configuration: configuration, tone: tone, compact: compact)
    }

    private struct GlassButtonBody: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false
        let configuration: Configuration
        let tone: GlassButtonTone
        let compact: Bool

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 11.5 : 12.5, weight: tone == .subtle ? .medium : .semibold))
                .foregroundStyle(foreground)
                .padding(.horizontal, compact ? 11 : 14)
                .frame(height: compact ? 27 : 32)
                .background(fill, in: Capsule())
                .overlay(Capsule().strokeBorder(border, lineWidth: 0.6))
                .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
                .opacity(isEnabled ? 1 : 0.42)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .onHover { hovered = $0 }
        }

        private var foreground: Color {
            switch tone {
            case .subtle: return .primary
            case .accent: return .white
            case .amber: return Color(red: 0.12, green: 0.08, blue: 0.02)
            case .destructive: return Color(red: 1.0, green: 0.36, blue: 0.34)
            }
        }

        private var fill: AnyShapeStyle {
            switch tone {
            case .subtle:
                let base = scheme == .dark ? Color.white.opacity(hovered ? 0.15 : 0.09) : Color.black.opacity(hovered ? 0.09 : 0.055)
                return AnyShapeStyle(base)
            case .accent:
                return AnyShapeStyle(LinearGradient(
                    colors: [
                        Color(red: 0.06, green: 0.52, blue: 1.0).opacity(hovered ? 1.0 : 0.94),
                        Color(red: 0.0, green: 0.40, blue: 0.88).opacity(hovered ? 1.0 : 0.94)
                    ],
                    startPoint: .top, endPoint: .bottom
                ))
            case .amber:
                return AnyShapeStyle(LinearGradient(
                    colors: [Color(red: 1.0, green: 0.72, blue: 0.20), Color(red: 0.96, green: 0.56, blue: 0.05)],
                    startPoint: .top, endPoint: .bottom
                ))
            case .destructive:
                return AnyShapeStyle(Color.red.opacity(hovered ? 0.22 : 0.14))
            }
        }

        private var border: Color {
            switch tone {
            case .subtle: return Color.white.opacity(scheme == .dark ? (hovered ? 0.24 : 0.14) : 0.65)
            case .accent: return Color.white.opacity(0.28)
            case .amber: return Color.white.opacity(0.42)
            case .destructive: return Color.red.opacity(0.32)
            }
        }
    }
}

/// 自定义苹果液态玻璃滑动分段控制器（支持逐项禁用态与悬浮提示，带 matchedGeometryEffect 物理滑块）。
struct GlassSegmentedControl<Option: Hashable>: View {
    struct Item: Identifiable {
        let value: Option
        let title: String
        var enabled: Bool = true
        var helpText: String?
        var id: Option { value }
    }

    @Environment(\.colorScheme) private var scheme
    @Binding var selection: Option
    var items: [Item]
    var disabled: Bool = false
    @Namespace private var thumbSpace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let isSelected = selection == item.value
                let canTap = !disabled && item.enabled
                Button {
                    guard canTap else { return }
                    withAnimation(SpatialMetrics.snappySpring) {
                        selection = item.value
                    }
                } label: {
                    Text(item.title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.primary : (canTap ? Color.secondary : Color.secondary.opacity(0.32)))
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .contentShape(Capsule())
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(scheme == .dark ? Color.white.opacity(0.20) : Color.white)
                                    .overlay(
                                        Capsule().strokeBorder(
                                            Color.white.opacity(scheme == .dark ? 0.26 : 0.85),
                                            lineWidth: 0.5
                                        )
                                    )
                                    .matchedGeometryEffect(id: "glassSegThumb", in: thumbSpace)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(item.helpText ?? item.title)
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(scheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.07))
                .overlay(Capsule().strokeBorder(Color.white.opacity(scheme == .dark ? 0.08 : 0.4), lineWidth: 0.5))
        )
        .opacity(disabled ? 0.45 : 1)
    }
}

/// 自定义液态玻璃迷你开关（清晰单行标签 + 弹性圆钮 + 翡翠绿激活态）。
struct GlassSwitchToggle: View {
    var title: String
    @Binding var isOn: Bool
    var disabled: Bool = false

    var body: some View {
        Button {
            guard !disabled else { return }
            withAnimation(SpatialMetrics.snappySpring) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(isOn ? Color.green : Color.primary.opacity(0.18))
                        .frame(width: 28, height: 16)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 12, height: 12)
                        .padding(2)
                }
                Text(title)
                    .font(.system(size: 12, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn ? Color.primary : Color.secondary)
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.42 : 1)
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
            AppleIconBadge(symbol: page.symbol, colors: [WorkspaceStyle.accent, WorkspaceStyle.indigo], size: 30)
            Text(page.title)
                .font(.system(size: 18, weight: .bold))
                .tracking(-0.3)
            Spacer()
            actions.controlSize(.regular)
        }
        .padding(.horizontal, 22)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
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
        .glassSurface(cornerRadius: SpatialMetrics.cardRadius)
    }
}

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
                            .foregroundStyle(.secondary.opacity(0.8))
                    }
                }
                .padding(.horizontal, 8)
            }
            VStack(spacing: 0) {
                content
            }
            .glassSurface(cornerRadius: SpatialMetrics.cardRadius)
        }
    }
}

struct WorkspaceSidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @Namespace private var navSpace
    private let accent = WorkspaceStyle.accent

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 为原生红黄绿灯预留独立顶行空间（与 v0.3.x 水平对齐，绝不压在边框上）
            HStack {
                Spacer()
                Text("v\(version)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .frame(height: 26)
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 10)

            HStack(spacing: 9) {
                BrandGlassIcon(size: 28)
                Text("MyStorage")
                    .font(.system(size: 14.5, weight: .bold))
                    .tracking(-0.3)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 5) {
                    group("空间拓扑")
                    entry(.disk, detail: Format.bytes(model.volume.free))
                    entry(.git, count: model.inventory?.groups.count ?? 0)
                    entry(.history, count: model.report?.regrowth.count ?? 0, tintOrange: true)

                    group("治理队列")
                    entry(.cleanup, count: model.manualCleanupQueue.count, tintOrange: true)
                    entry(.profiles, detail: model.config.developerProfiles.isEmpty ? "未配置" : "")
                    entry(.watch, count: model.watched.count)

                    group("引擎工具")
                    entry(.storage, count: model.sessions.count)
                    entry(.cli)
                }
            }

            Spacer(minLength: 8)

            patrolMiniCard
                .padding(.bottom, 8)

            entry(.settings, detail: model.keepRunningInMenuBar ? "常驻" : "")
        }
        .padding(.horizontal, 9)
        .padding(.bottom, 9)
        .frame(width: 214)
        .glassSurface(cornerRadius: SpatialMetrics.panelRadius, tintOpacity: 0.05)
    }

    private var patrolMiniCard: some View {
        let isAgentActive = model.page == .agent || model.page == .patrol
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                model.navigate(page: .agent)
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

            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)

            HStack(spacing: 6) {
                Circle()
                    .fill(model.config.patrol.dailyHour != nil ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(model.config.patrol.scheduleLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    model.navigate(page: .patrol)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(accent)
                        .frame(width: 22, height: 22)
                        .background(accent.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .help("自定义静默巡检")
            }
        }
        .padding(11)
        .background(
            LinearGradient(
                colors: [WorkspaceStyle.indigo.opacity(isAgentActive ? 0.22 : 0.12), accent.opacity(0.06)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(WorkspaceStyle.indigo.opacity(isAgentActive ? 0.55 : 0.25), lineWidth: 0.75)
        )
    }

    private func group(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary.opacity(0.75))
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    private func entry(_ page: Page, count: Int = 0, detail: String = "", tintOrange: Bool = false) -> some View {
        let active = model.page == page || (model.page == .diff && page == .disk)
        return Button {
            withAnimation(SpatialMetrics.snappySpring) {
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
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (tintOrange ? Color.orange.opacity(0.18) : Color.primary.opacity(0.09)),
                            in: Capsule()
                        )
                } else if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(active ? accent : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (active ? accent.opacity(0.16) : Color.primary.opacity(0.08)),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 35)
            .contentShape(Rectangle())
            .background {
                if active {
                    RoundedRectangle(cornerRadius: SpatialMetrics.itemRadius, style: .continuous)
                        .fill(accent.opacity(scheme == .dark ? 0.22 : 0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: SpatialMetrics.itemRadius, style: .continuous)
                                .strokeBorder(Color.white.opacity(scheme == .dark ? 0.18 : 0.55), lineWidth: 0.5)
                        )
                        .matchedGeometryEffect(id: "activeSidebarItem", in: navSpace)
                }
            }
        }
        .buttonStyle(.plain)
    }
}
