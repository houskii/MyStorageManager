import SwiftUI
import MSMCore

enum DiskStyle {
    static let accent = WorkspaceStyle.accent
    static let stroke = Color.primary.opacity(0.095)
    static let shades: [Color] = [.blue, .purple, .pink, .indigo, .orange, .secondary]
    static func tone(_ name: String) -> Color {
        switch name {
        case "Library", "code", "Applications": accent
        case "Caches", "Documents": .orange
        case "Developer": .pink
        default: name.hasPrefix(".") ? .secondary : .blue
        }
    }
    static func ink(_ delta: Int64) -> Color { delta < 0 ? WorkspaceStyle.accent : .orange }
}

struct DiskColumns: Equatable {
    let width: CGFloat
    let compare: Bool
    var compact: Bool { width < 750 }
    var size: CGFloat { compare ? (compact ? 108 : 142) : (compact ? 65 : 85) }
    var share: CGFloat { compact ? 60 : 105 }
    var change: CGFloat { compact ? 180 : 210 }
    var verdict: CGFloat { compact ? 66 : 87 }
    var name: CGFloat { max(157, width - size - share - change - verdict - 32) }
    var indent: CGFloat { compact ? 13 : 19 }
}

struct DiskDelta: View {
    let row: DiskRow
    var body: some View {
        if let delta = row.delta, delta != 0 {
            HStack(spacing: 4) {
                Text(DiskPeriod.signed(delta)).fontWeight(.bold)
                if let pct = Format.changePercent(delta, from: row.percentBase) {
                    Text(pct).font(.system(size: 11))
                }
            }
            .foregroundStyle(DiskStyle.ink(delta)).lineLimit(1).minimumScaleFactor(0.7)
        } else {
            Text(row.isSkipped ? "已跳过" : "—").foregroundStyle(.secondary)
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
        HStack(spacing: 4) {
            if let fraction {
                ZStack {
                    Circle().stroke(.secondary.opacity(0.18), lineWidth: 1.8)
                    Circle().trim(from: 0, to: min(1, fraction))
                        .stroke(DiskStyle.ink(delta), lineWidth: 1.8)
                        .rotationEffect(.degrees(-90))
                }.frame(width: 11, height: 11)
            }
            Text(DiskPeriod.addedShareText(fraction)).foregroundStyle(.secondary)
                .font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.65)
        }
        .help(DiskPeriod.addedShareHelp(delta: delta, totalAdded: totalAdded, hasPeriod: hasPeriod))
    }
}

struct DiskRowContent: View, Equatable {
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
    private var depth: Int { min(line.trail.count, max(1, Int((layout.name - 112) / layout.indent))) }

    var body: some View {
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
            }.frame(height: 40).contentShape(Rectangle()).onTapGesture { activate(false) }
        }
        .font(.system(size: layout.compact ? 12 : 13)).monospacedDigit()
        .padding(.horizontal, 12)
        .background(
            selected ? DiskStyle.accent.opacity(0.14) : hovering ? Color.primary.opacity(0.045) :
                line.trail.isEmpty ? Color.primary.opacity(0.02) : Color.clear,
            in: RoundedRectangle(cornerRadius: SpatialMetrics.itemRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: SpatialMetrics.itemRadius, style: .continuous)
                .strokeBorder(selected ? DiskStyle.accent.opacity(0.32) : Color.clear, lineWidth: 0.5)
        )
        .padding(.horizontal, 6)
        .onHover { hovering = $0 }
    }

    private var name: some View {
        HStack(spacing: 6) {
            Canvas { context, size in
                var path = Path()
                for (i, cont) in line.trail.suffix(depth).enumerated() where cont || i == depth - 1 {
                    let x = CGFloat(i) * layout.indent + 7
                    let end = i == depth - 1 && line.last
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: end ? size.height / 2 : size.height))
                    if i == depth - 1 {
                        path.move(to: CGPoint(x: x, y: size.height / 2))
                        path.addLine(to: CGPoint(x: x + layout.indent / 2, y: size.height / 2))
                    }
                }
                context.stroke(path, with: .color(.secondary.opacity(0.14)), lineWidth: 1)
            }.frame(width: CGFloat(depth) * layout.indent + 15)
                .overlay(alignment: .trailing) {
                    if line.branch {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(line.open ? .primary : .secondary)
                            .rotationEffect(.degrees(line.open ? 90 : 0))
                            .animation(SpatialMetrics.snappySpring, value: line.open)
                            .frame(width: 15)
                    }
                }
            Image(systemName: row.isDirectory ? "folder.fill" : "doc.fill")
                .font(.system(size: 17)).foregroundStyle(color.gradient).frame(width: 20)
                .overlay(alignment: .bottomTrailing) {
                    if locked {
                        Image(systemName: "lock.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(.primary)
                            .padding(2).background(WorkspaceStyle.paper, in: Circle()).offset(x: 4, y: 3)
                            .help("已保护")
                    }
                }
            Text(row.name).fontWeight(selected || line.open ? .semibold : .regular)
                .foregroundStyle(selected ? DiskStyle.accent : Color.primary)
                .lineLimit(1).truncationMode(.middle).layoutPriority(1)
            if let git {
                Label(git, systemImage: "arrow.triangle.branch")
                    .font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(WorkspaceStyle.indigo)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(WorkspaceStyle.indigo.opacity(0.16), in: Capsule())
                    .help(git)
            }
            if queued {
                Label("待清理", systemImage: "tray.full")
                    .font(.system(size: 10, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(.orange).padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    .help("已加入待清理清单")
            }
            if watched { Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange) }
            Spacer(minLength: 2)
        }.frame(width: layout.name, height: 40, alignment: .leading).contentShape(Rectangle())
    }

    private var share: some View {
        HStack(spacing: 6) {
            if !layout.compact {
                GeometryReader { geo in
                    Capsule().fill(.secondary.opacity(0.13)).overlay(alignment: .leading) {
                        Capsule().fill(only ? DiskStyle.ink(row.deltaSortKey) : color)
                            .frame(width: row.ratio > 0 ? max(2, min(1, row.ratio) * geo.size.width) : 0)
                    }
                }.frame(height: 6)
            }
            Text(row.isSkipped || (only && row.deltaSortKey == 0) ? "—" : DiskPeriod.percent(row.ratio))
                .font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
        }.padding(.trailing, 10).frame(width: layout.share)
            .help(only ? "占同级已记录同向变化的比例" : "占上级空间")
    }

    @ViewBuilder private var suggestion: some View {
        switch row.kind {
        case .none: Text("—").foregroundStyle(.secondary)
        case .aiKeep: Tag(text: "保留", tint: .blue)
        case .aiReview: Tag(text: "复核", tint: .orange)
        case .aiDelete: Tag(text: "建议删", tint: .orange)
        case .rule: Tag(text: "可清理", tint: .indigo)
        case .nested: Tag(text: "含候选", tint: .indigo)
        case .custom: Tag(text: "自定义", tint: .purple)
        }
    }
}
