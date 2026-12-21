import MSMCore
import SwiftUI

/// 磁盘页顶部极简双侧栏：中轴留白给悬浮「存储灵动岛」，左右两侧仅放路径面包屑与高频扫描/清理入口，不再占用 270px 垂直空间。
struct DiskHeader: View {
    @Environment(AppModel.self) private var model
    @AppStorage("showLocalAnalysisBanner") private var showLocalAnalysisBanner = true
    let tree: DiskTree?
    let period: DiskPeriod
    let width: CGFloat

    private var volume: (total: Int64, free: Int64) {
        if let s = period.to { return (s.volumeTotal, s.volumeFree) }
        return (model.volume.total, model.volume.free)
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "internaldrive.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WorkspaceStyle.accent)
                    Text(tree.map { $0.root == "/" ? "Macintosh HD" : PathUtil.display($0.root) } ?? "磁盘空间")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let root = tree?.root, model.isLocked(root) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(WorkspaceStyle.accent)
                            .help(ProtectedPaths.permanentLock(root) ? "永久保护此目录，子项可单独管理" : "已保护")
                    }
                    Text("· \(period.title)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(Color.primary.opacity(0.055), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))

                Spacer(minLength: 310)

                HStack(spacing: 7) {
                    Button { model.scan(path: tree?.root) } label: {
                        Label(model.isScanning ? "扫描中" : "智能扫描", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(model.isScanning || model.isCleaning || model.deletingSnapshots)

                    Button {
                        if model.config.enabledRuleCount == 0 && model.manualCleanupQueue.isEmpty {
                            model.navigate(page: .profiles)
                        } else {
                            model.openCleanup(scope: tree?.root)
                        }
                    } label: {
                        if model.config.enabledRuleCount == 0 && model.manualCleanupQueue.isEmpty {
                            Label("开发类型", systemImage: "slider.horizontal.3")
                        } else if !model.manualCleanupQueue.isEmpty {
                            Label("待清理 (\(model.manualCleanupQueue.count))", systemImage: "paintbrush.fill")
                        } else {
                            Label("清理候选", systemImage: "paintbrush")
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            }

            if let tree {
                capacity(tree)
            }
        }
        .lineLimit(1)
        .padding(.top, 13)
        .padding(.bottom, 10)
        .padding(.horizontal, width < 820 ? 14 : 20)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 0.5)
        }
    }

    private struct Segment: Identifiable {
        var id: Int
        var title: String
        var path: String?
        var bytes: Int64
        var color: Color
    }

    private func capacity(_ tree: DiskTree) -> some View {
        let top = tree.composition.prefix(width < 800 ? 2 : width < 1020 ? 3 : 5)
        let sum = top.reduce(Int64(0)) { $0 + $1.bytes }
        let other = max(0, volume.total - volume.free - sum)
        let base = max(1, sum + other + volume.free)
        var segments = top.enumerated().map { i, row in
            Segment(id: i, title: row.name, path: row.path, bytes: row.bytes, color: DiskStyle.shades[i])
        }
        segments.append(Segment(id: 5, title: "其他", bytes: other, color: .blue.opacity(0.45)))
        segments.append(Segment(id: 6, title: "可用", bytes: volume.free, color: .secondary.opacity(0.18)))

        return VStack(spacing: 6) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(segments) { item in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(item.color)
                            .frame(width: max(0, geo.size.width - CGFloat(segments.count - 1) * 2) * Double(item.bytes) / Double(base))
                            .help(item.title + "  " + Format.bytes(item.bytes))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)

            HStack(spacing: 8) {
                ForEach(segments) { item in
                    if item.id != 0 { Spacer(minLength: 4) }
                    Button {
                        if let path = item.path { model.reveal(inDisk: path) }
                        else { model.navigate(page: .storage) }
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(item.color).frame(width: 7, height: 7)
                            Text(item.title).truncationMode(.middle)
                            Text(Format.bytes(item.bytes)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                        }
                        .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .help(item.path ?? item.title)
                }
            }
        }
    }
}

/// 底部居中悬浮的液态玻璃控制胶囊：严格区分「独立 Toggle 开关」与「互斥 Segmented 周期单选」，高级筛选收纳入玻璃弹出浮层。
struct FloatingDiskDock: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: SnapshotDiffState
    let period: DiskPeriod
    let sessions: [ScanSession]
    let hasTree: Bool
    let expandedAll: Bool
    let toggleAll: () -> Void
    let reset: () -> Void

    @State private var showAdvancedFilters = false

    private var cleanableOnly: Binding<Bool> {
        Binding(
            get: { model.diskFilter.conclusion == .cleanable },
            set: { model.diskFilter.conclusion = $0 ? .cleanable : .all }
        )
    }

    private var quickBaseline: Binding<BaselineChoice> {
        Binding(
            get: {
                switch model.baselineChoice {
                case .previous, .day7, .day30: return model.baselineChoice
                default: return .day7
                }
            },
            set: { next in
                model.setBaseline(next)
                state.fromID = nil
                state.toID = nil
            }
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            // 搜索输入框
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("搜索目录…", text: $state.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !state.query.isEmpty {
                    Button { state.query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(width: 146, height: 28)
            .background(Color.primary.opacity(0.07), in: Capsule())

            Divider().frame(height: 16).opacity(0.45)

            // 独立布尔开关（原生 Toggle Switch，与下方互斥单选清晰区分）
            Toggle("仅看变化", isOn: $state.changesOnly)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 12, weight: .medium))
                .fixedSize()
                .disabled(period.from == nil && !state.changesOnly)

            Toggle("仅可清理", isOn: cleanableOnly)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 12, weight: .medium))
                .fixedSize()

            Divider().frame(height: 16).opacity(0.45)

            // 互斥单选分段控制器（原生 macOS Segmented Picker，自带物理滑动滑块）
            Picker("对比周期", selection: quickBaseline) {
                Text("较上次").tag(BaselineChoice.previous)
                Text("近 7 天").tag(BaselineChoice.day7)
                Text("近 30 天").tag(BaselineChoice.day30)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 178)
            .disabled(sessions.count < 2)

            // 高级筛选与快照工具弹出浮层
            Button {
                showAdvancedFilters.toggle()
            } label: {
                Image(systemName: model.diskFilter.isActive || state.comparing ? "line.3.horizontal.decrease.circle.fill" : "slider.horizontal.3")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.diskFilter.isActive || state.comparing ? WorkspaceStyle.accent : .primary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("大小阈值、增量筛选、展开全部与自定义快照对比")
            .popover(isPresented: $showAdvancedFilters, arrowEdge: .top) {
                advancedPopover
            }

            if model.diskFilter.isActive || !state.query.isEmpty || state.changesOnly {
                Button(action: reset) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("重置筛选")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassCapsule(material: .thickMaterial, elevated: true)
    }

    private var advancedPopover: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("高级筛选与目录树工具")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("重置", action: reset)
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(!model.diskFilter.isActive && state.query.isEmpty && !state.changesOnly)
            }

            DiskSizeSlider(value: $model.diskFilter.size)

            Divider()

            HStack(spacing: 8) {
                Picker("变化", selection: $model.diskFilter.delta) {
                    ForEach(DiskDeltaFilter.allCases) { Text($0.menuTitle).tag($0) }
                }
                .frame(maxWidth: .infinity)
                .disabled(period.from == nil && model.diskFilter.delta == .all)

                Picker("占上级", selection: $model.diskFilter.share) {
                    ForEach(DiskShareFilter.allCases) { Text($0.menuTitle).tag($0) }
                }
                .frame(maxWidth: .infinity)
            }
            .controlSize(.small)

            Picker("建议类型", selection: $model.diskFilter.conclusion) {
                ForEach(DiskConclusionFilter.allCases) { Text($0.menuTitle).tag($0) }
            }
            .controlSize(.small)

            Divider()

            HStack(spacing: 8) {
                Button(action: toggleAll) {
                    Label(expandedAll ? "全部收起" : "全部展开", systemImage: expandedAll ? "chevron.up.2" : "chevron.down.2")
                }
                .controlSize(.small)
                .disabled(!hasTree)

                Button {
                    state.comparing.toggle()
                    if !state.comparing { state.fromID = nil; state.toID = nil }
                } label: {
                    Label(state.comparing ? "退出对比" : "自定义快照对比", systemImage: "arrow.left.arrow.right")
                }
                .controlSize(.small)
                .disabled(sessions.count < 2 && !state.comparing)

                Spacer()

                if sessions.count >= 2 {
                    Menu("基准") {
                        ForEach(BaselineChoice.allCases) { option in
                            Button(option.title) {
                                model.setBaseline(option)
                                state.fromID = nil
                                state.toID = nil
                            }
                            .disabled(model.baselineCandidates[option] == nil || period.to?.root != model.primaryRoot)
                        }
                        Divider()
                        Menu("对比终点") {
                            ForEach(sessions.dropLast()) { end in
                                Button("#\(end.id)  " + Format.dateTime(end.finishedAt)) {
                                    state.comparing = true
                                    state.toID = end.id
                                    state.fromID = sessions.first { $0.finishedAt < end.finishedAt }?.id
                                }
                            }
                        }
                        Menu("对比起点") {
                            ForEach(sessions.filter { $0.finishedAt < (period.to?.finishedAt ?? .distantPast) }) { start in
                                Button("#\(start.id)  " + Format.dateTime(start.finishedAt)) {
                                    state.comparing = true
                                    state.fromID = start.id
                                    state.toID = period.to?.id
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(width: 380)
    }
}

/// 拖动时只更新读数，松开后再过滤整棵树。
private struct DiskSizeSlider: View {
    @Binding var value: DiskSizeFilter
    @State private var preview: Double?

    private var position: Binding<Double> {
        Binding(get: { preview ?? Double(value.index) }, set: { next in
            if preview != nil { preview = next }
            else { value = DiskSizeFilter(index: Int(next.rounded())) }
        })
    }

    var body: some View {
        let current = DiskSizeFilter(index: Int(position.wrappedValue.rounded()))
        HStack(spacing: 8) {
            Text("最小占用").font(.callout).fixedSize()
            Slider(value: position, in: 0...Double(DiskSizeFilter.steps.count - 1)) { editing in
                if editing {
                    preview = Double(value.index)
                } else if let preview {
                    value = DiskSizeFilter(index: Int(preview.rounded()))
                    self.preview = nil
                }
            }
            .controlSize(.small)
            Text(current.title)
                .font(.callout.monospacedDigit())
                .frame(width: 78, alignment: .trailing)
                .foregroundStyle(current == .all ? Color.secondary : WorkspaceStyle.accent)
        }
    }
}
