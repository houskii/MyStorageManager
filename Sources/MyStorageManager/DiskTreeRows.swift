import SwiftUI
import MSMCore

enum DiskStyle {
    static let accent = WorkspaceStyle.accent
    static let stroke = Color.primary.opacity(0.08)
    static let shades: [Color] = [.blue, .purple, .pink, .indigo, .orange, .secondary]

    /// 按目录语义与稳定哈希分配通透的苹果色系（替代一排单调纯蓝文件夹）。
    static func tone(_ name: String) -> Color {
        switch name.lowercased() {
        case ".gradle", "library", "applications": return Color(red: 0.22, green: 0.74, blue: 0.98) // Sky Blue
        case "code", "personal", "monorepo", "projects": return Color(red: 0.65, green: 0.55, blue: 0.98) // Violet Indigo
        case "developer", "deriveddata", "xcode": return Color(red: 1.0, green: 0.28, blue: 0.46) // Rose Pink
        case ".npm", "caches", "downloads", "node_modules": return Color(red: 1.0, green: 0.64, blue: 0.08) // Amber Orange
        case ".konan", "android", "kmp", "harmony": return Color(red: 0.22, green: 0.84, blue: 0.45) // Emerald Green
        case "documents", "desktop", "pictures", "system": return Color(red: 0.58, green: 0.64, blue: 0.72) // Cool Slate
        default:
            let palette: [Color] = [
                Color(red: 0.22, green: 0.74, blue: 0.98),
                Color(red: 0.65, green: 0.55, blue: 0.98),
                Color(red: 0.22, green: 0.84, blue: 0.45),
                Color(red: 1.0, green: 0.64, blue: 0.08),
                Color(red: 1.0, green: 0.34, blue: 0.52),
                Color(red: 0.30, green: 0.82, blue: 0.80)
            ]
            var hash = 0
            for scalar in name.unicodeScalars { hash = hash &* 31 &+ Int(scalar.value) }
            return palette[abs(hash) % palette.count]
        }
    }

    static func ink(_ delta: Int64) -> Color { delta < 0 ? WorkspaceStyle.accent : Color(red: 1.0, green: 0.64, blue: 0.08) }
}

struct DiskColumns: Equatable {
    let width: CGFloat
    let compare: Bool
    var compact: Bool { width < 750 }
    var size: CGFloat { compare ? (compact ? 108 : 142) : (compact ? 68 : 88) }
    var share: CGFloat { compact ? 64 : 108 }
    var change: CGFloat { compact ? 182 : 214 }
    var verdict: CGFloat { compact ? 70 : 92 }
    var name: CGFloat { max(160, width - size - share - change - verdict - 32) }
    var indent: CGFloat { compact ? 16 : 22 }
}

struct DiskDelta: View {
    let row: DiskRow
    var body: some View {
        if let delta = row.delta, delta != 0 {
            HStack(spacing: 4) {
                Text(DiskPeriod.signed(delta)).fontWeight(.semibold)
                if let pct = Format.changePercent(delta, from: row.percentBase) {
                    Text(pct).font(.system(size: 11, weight: .medium)).opacity(0.85)
                }
            }
            .foregroundStyle(DiskStyle.ink(delta)).lineLimit(1).minimumScaleFactor(0.7)
        } else {
            Text(row.isSkipped ? "已跳过" : "—").foregroundStyle(.secondary.opacity(0.6))
                .help(row.isSkipped ? "缺少读取权限或已排除" : row.delta == nil ? "快照未完整收录，无法比较" : "未变化")
        }
    }
}

private struct DiskRing: View {
    let delta: Int64
    let totalAdded: Int64
    let hasPeriod: Bool
    var body: some View {
        let fraction = DiskPeriod.addedShare(delta, totalAdded: totalAdded)
        HStack(spacing: 5) {
            if let fraction {
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.14), lineWidth: 1.8)
                    Circle().trim(from: 0, to: min(1, fraction))
                        .stroke(DiskStyle.ink(delta), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }.frame(width: 11, height: 11)
            }
            Text(DiskPeriod.addedShareText(fraction))
                .foregroundStyle(.secondary)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1).minimumScaleFactor(0.65)
        }
        .help(DiskPeriod.addedShareHelp(delta: delta, totalAdded: totalAdded, hasPeriod: hasPeriod))
    }
}

struct DiskRowContent: View, Equatable {
    @Environment(\.colorScheme) private var scheme
    let line: DiskLine
    let layout: DiskColumns
    let totalAdded: Int64
    let hasPeriod: Bool
    let only: Bool
    let git: String?
    let watched: Bool
    let locked: Bool
    let queued: Bool
    let selected: Bool
    @State private var hovering = false
    var activate: (Bool) -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.line == b.line && a.layout == b.layout && a.totalAdded == b.totalAdded && a.hasPeriod == b.hasPeriod &&
        a.only == b.only && a.git == b.git && a.watched == b.watched && a.locked == b.locked &&
        a.queued == b.queued && a.selected == b.selected
    }

    private var row: DiskRow { line.row }
    private var color: Color { DiskStyle.tone(row.name) }
    private var depth: Int { min(line.trail.count, max(0, Int((layout.name - 130) / layout.indent))) }

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        HStack(spacing: 0) {
            Button { activate(true) } label: { name }
                .buttonStyle(.plain).help(row.path)
                .accessibilityLabel((line.branch ? (line.open ? "收起 " : "展开 ") : "查看 ") + row.name)
            HStack(spacing: 0) {
                HStack(spacing: 3) {
                    if layout.compare {
                        Text(row.previousBytes.map(Format.bytes) ?? "—").foregroundStyle(.secondary)
                        Text("→").foregroundStyle(.secondary)
                    }
                    Text(row.isSkipped ? "—" : Format.bytes(row.bytes)).fontWeight(.semibold)
                }.lineLimit(1).minimumScaleFactor(0.72).padding(.trailing, 6)
                    .frame(width: layout.size, alignment: .leading)
                share
                HStack(spacing: 4) {
                    DiskDelta(row: row).frame(maxWidth: .infinity, alignment: .leading)
                    if let d = row.delta, d != 0 {
                        DiskRing(delta: d, totalAdded: totalAdded, hasPeriod: hasPeriod)
                            .frame(width: layout.compact ? 60 : 72, alignment: .leading)
                    }
                }.padding(.trailing, 6).frame(width: layout.change)
                suggestion.frame(width: layout.verdict, alignment: .leading)
            }
            .frame(height: 44)
            .contentShape(Rectangle())
            .onTapGesture { activate(false) }
        }
        .font(.system(size: layout.compact ? 12.5 : 13.5)).monospacedDigit()
        .padding(.horizontal, 12)
        .background {
            if selected {
                rowShape.fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.06, green: 0.45, blue: 0.96).opacity(scheme == .dark ? 0.28 : 0.16),
                            Color(red: 0.06, green: 0.45, blue: 0.96).opacity(scheme == .dark ? 0.18 : 0.10)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
            } else if hovering {
                rowShape.fill(Color.primary.opacity(scheme == .dark ? 0.055 : 0.045))
            }
        }
        .overlay {
            if selected {
                rowShape.strokeBorder(
                    Color(red: 0.22, green: 0.68, blue: 1.0).opacity(scheme == .dark ? 0.45 : 0.35),
                    lineWidth: 0.75
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 1)
        .onHover { hovering = $0 }
    }

    private var name: some View {
        HStack(spacing: 9) {
            // 纯净空间缩进 + 极简小三角，彻底移除老式 ├── / └── 线条
            Color.clear.frame(width: CGFloat(depth) * layout.indent, height: 1)

            Group {
                if line.branch {
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 7.5))
                        .foregroundStyle(line.open ? Color.primary.opacity(0.82) : Color.secondary.opacity(0.65))
                        .rotationEffect(.degrees(line.open ? 90 : 0))
                        .animation(SpatialMetrics.snappySpring, value: line.open)
                }
            }
            .frame(width: 14, height: 14)

            // 原型同款 25×25 半透明彩色圆角底托 + 精致纯色矢量文件夹图标
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(color.opacity(scheme == .dark ? 0.18 : 0.13))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(color.opacity(scheme == .dark ? 0.22 : 0.16), lineWidth: 0.5)
                    )
                Image(systemName: row.isDirectory ? "folder.fill" : "doc.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(color)
            }
            .frame(width: 25, height: 25)

            Text(row.name)
                .fontWeight(selected ? .semibold : .medium)
                .foregroundStyle(Color.primary.opacity(selected ? 1.0 : 0.92))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)

            if locked {
                Image(systemName: "lock")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("已保护")
            }
            if watched {
                Image(systemName: "star.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(red: 1.0, green: 0.64, blue: 0.08))
                    .help("已关注")
            }
            if queued {
                Text("待清")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.68, blue: 0.18))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.18), in: Capsule())
                    .help("已加入待清理清单")
            }
            if let git {
                Text(git)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(WorkspaceStyle.indigo.opacity(0.92))
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(WorkspaceStyle.indigo.opacity(0.13), in: Capsule())
                    .help(git)
            }
            Spacer(minLength: 2)
        }
        .frame(width: layout.name, height: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var share: some View {
        HStack(spacing: 7) {
            if !layout.compact {
                GeometryReader { geo in
                    Capsule().fill(Color.primary.opacity(0.10)).overlay(alignment: .leading) {
                        Capsule().fill(only ? DiskStyle.ink(row.deltaSortKey) : Color(red: 0.10, green: 0.56, blue: 1.0))
                            .frame(width: row.ratio > 0 ? max(3, min(1, row.ratio) * geo.size.width) : 0)
                    }
                }.frame(height: 5)
            }
            Text(row.isSkipped || (only && row.deltaSortKey == 0) ? "—" : DiskPeriod.percent(row.ratio))
                .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
        }.padding(.trailing, 10).frame(width: layout.share)
            .help(only ? "占同级已记录同向变化的比例" : "占上级空间")
    }

    @ViewBuilder private var suggestion: some View {
        switch row.kind {
        case .none: Text("—").foregroundStyle(.secondary.opacity(0.55))
        case .aiKeep: Tag(text: "保留", tint: WorkspaceStyle.accent)
        case .aiReview: Tag(text: "复核", tint: .orange)
        case .aiDelete: Tag(text: "建议删", tint: .orange)
        case .rule: Tag(text: "可清理", tint: WorkspaceStyle.indigo)
        case .nested: Tag(text: "含候选", tint: WorkspaceStyle.indigo)
        case .custom: Tag(text: "自定义", tint: .purple)
        }
    }
}
