import MSMCore
import SwiftUI

/// 路径行的后退 / 前进按钮：能点时用强调色，不能点时只剩很淡的描边，一眼能分清。
struct NavArrowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration)
    }

    private struct StyleBody: View {
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false
        var configuration: ButtonStyleConfiguration

        var body: some View {
            configuration.label
                .font(.system(size: 14, weight: .bold))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .foregroundStyle(isEnabled ? Color.accentColor : Color.primary.opacity(0.22))
                .background(background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(border))
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.12), value: hovered)
        }

        private var background: Color {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return Color.accentColor.opacity(0.3) }
            return Color.accentColor.opacity(hovered ? 0.2 : 0.12)
        }

        private var border: Color {
            isEnabled ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08)
        }
    }
}

struct EmptyState: View {
    var symbol: String
    var title: String
    var message: String
    var action: (title: String, run: () -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text(title).font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            if let action {
                Button(action.title, action: action.run)
                    .buttonStyle(GlassButtonStyle(tone: .accent))
                    .padding(.top, 4)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PageHeader<Trailing: View>: View {
    var title: String
    var subtitle: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            trailing
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }
}

struct DiskBar: View {
    var volume: VolumeInfo

    var body: some View {
        GeometryReader { proxy in
            let ratio = volume.total > 0 ? Double(volume.used) / Double(volume.total) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(ratio > 0.95 ? Color.red : (ratio > 0.85 ? Color.orange : Color.accentColor))
                    .frame(width: proxy.size.width * ratio)
            }
        }
        .frame(height: 6)
    }
}

/// 占比条：前景是该项占父目录的比例。
struct ShareBar: View {
    var part: Int64
    var whole: Int64
    var tint: Color = .accentColor

    var body: some View {
        GeometryReader { proxy in
            let ratio = whole > 0 ? min(1, Double(part) / Double(whole)) : 0
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(.quaternary)
                RoundedRectangle(cornerRadius: 2).fill(tint.opacity(0.85)).frame(width: max(1, proxy.size.width * ratio))
            }
        }
        .frame(height: 6)
    }
}

/// 一条横向分段条，展示当前目录 Top N 子项的占比。
struct SegmentBar: View {
    struct Segment: Identifiable {
        var id: String
        var label: String
        var bytes: Int64
    }

    var segments: [Segment]
    var total: Int64

    static let palette: [Color] = [.blue, .teal, .green, .orange, .pink, .purple, .indigo, .mint]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                HStack(spacing: 1) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                        Rectangle()
                            .fill(Self.palette[index % Self.palette.count])
                            .frame(width: max(2, proxy.size.width * CGFloat(Double(segment.bytes) / Double(max(total, 1)))))
                            .help("\(segment.label) \(Format.bytes(segment.bytes))")
                    }
                    Rectangle().fill(.quaternary)
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 20)
            FlowLegend(items: segments.enumerated().map { index, segment in
                (Self.palette[index % Self.palette.count], "\(segment.label) \(Format.percent(segment.bytes, of: total))")
            })
        }
    }
}

struct FlowLegend: View {
    var items: [(Color, String)]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 5) {
                    Circle().fill(item.0).frame(width: 7, height: 7)
                    Text(item.1).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

struct StatTile: View {
    var title: String
    var value: String
    var detail: String?
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold).monospacedDigit()).foregroundStyle(tint)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct Tag: View {
    var text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

struct VerdictTag: View {
    var verdict: AIVerdict
    var large = false

    var body: some View {
        Text(verdict.title)
            .font(large ? .title3.weight(.semibold) : .caption.weight(.medium))
            .padding(.horizontal, large ? 9 : 6)
            .padding(.vertical, large ? 4 : 2)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private var tint: Color {
        switch verdict {
        case .forbid: .red
        case .keep: .green
        case .review: .orange
        case .delete: .blue
        }
    }
}

struct PlanBox: Identifiable {
    var plan: CleanupPlan
    var id: String { plan.items.map(\.id).joined(separator: "|") }
}

extension RuleRisk {
    var tint: Color {
        switch self {
        case .safe: .green
        case .review: .orange
        case .risky: .red
        }
    }
}

extension WorktreeState {
    var tint: Color {
        switch self {
        case .clean: .green
        case .untrackedOnly: .orange
        case .dirty: .red
        case .missing: .secondary
        case .unknown: .secondary
        }
    }
}

struct DeltaText: View {
    var value: Int64

    var body: some View {
        Text(Format.delta(value))
            .monospacedDigit()
            .foregroundStyle(value > 0 ? Color.red : (value < 0 ? Color.green : Color.secondary))
    }
}

struct SectionTitle: View {
    var text: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.headline)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            Spacer()
        }
    }
}

/// 自动换行的横向排列：一行放不下就换到下一行。
struct WrapLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

extension Color {
    /// 卡片、状态区、列表行的底色：文字色加低透明度，浅色和深色外观下都比窗口背景深一档。
    /// 不要用 controlBackgroundColor：它在浅色外观下是纯白，和窗口背景分不开。
    static let cardSurface = Color.primary.opacity(0.05)
}
