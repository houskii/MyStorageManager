import SwiftUI
import MSMCore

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

    /// 待校准、缺少可比快照或分析不可用时返回 nil，避免在顶部展示误导性摘要。
    private var analysisMessage: String? {
        guard let tree, period.to != nil, period.from != nil else { return nil }
        if tree.warning?.hasPrefix("待校准") == true { return nil }
        if let advice = model.advice, advice.from == period.from?.id, advice.session.id == period.to?.id {
            if advice.warnings.contains("pending_calibration") { return nil }
            return advice.summary
        }
        guard let net = period.net else { return nil }
        var text = "\(period.title)全盘已用空间净变化 \(DiskPeriod.signed(net))"
        if let item = tree.children[tree.root]?.max(by: { $0.deltaSortKey < $1.deltaSortKey }),
           item.deltaSortKey > 0 {
            text += "，\(item.name) 增长 \(Format.bytes(item.deltaSortKey))"
        }
        return text
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive").font(.system(size: 20)).foregroundStyle(.secondary)
                    .frame(width: 39, height: 39).background(.blue.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(tree.map { $0.root == "/" ? "Macintosh HD" : PathUtil.display($0.root) } ?? "磁盘空间")
                            .font(.system(size: 21, weight: .bold)).truncationMode(.middle)
                        if let root = tree?.root, model.isLocked(root) {
                            Image(systemName: "lock.fill").foregroundStyle(WorkspaceStyle.accent)
                                .help(ProtectedPaths.permanentLock(root) ? "永久保护此目录，子项可单独管理" : "已保护")
                        }
                    }
                    HStack(spacing: 8) {
                        Text("可用 ") + Text(Format.bytes(volume.free)).bold().foregroundColor(DiskStyle.accent)
                            + Text(" / " + Format.bytes(volume.total))
                        if let s = period.to {
                            Text("·  " + Format.dateTime(s.finishedAt) + (period.historical ? " 快照" : " 已更新"))
                        }
                    }.font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                Button { model.scan(path: tree?.root) } label: {
                    Label(model.isScanning ? "扫描中" : "智能扫描", systemImage: "viewfinder")
                }.disabled(model.isScanning || model.isCleaning || model.deletingSnapshots)
                Button {
                    if model.config.enabledRuleCount == 0 && model.manualCleanupQueue.isEmpty { model.navigate(page: .profiles) }
                    else { model.openCleanup(scope: tree?.root) }
                } label: {
                    if model.config.enabledRuleCount == 0 && model.manualCleanupQueue.isEmpty {
                        Label("选择开发类型", systemImage: "slider.horizontal.3")
                    } else if !model.manualCleanupQueue.isEmpty {
                        Label("待清理（\(model.manualCleanupQueue.count)）", systemImage: "paintbrush")
                    } else {
                        Label("清理候选", systemImage: "paintbrush")
                    }
                }.buttonStyle(.borderedProminent)
            }.controlSize(.large)
            if let tree { capacity(tree) }
            if showLocalAnalysisBanner, let msg = analysisMessage {
                HStack(spacing: 8) {
                    Button { model.navigate(page: .agent) } label: {
                        HStack(spacing: 10) {
                            Label("本地分析", systemImage: "sparkles").bold()
                            Text(msg).foregroundStyle(Color.primary).truncationMode(.tail)
                            Spacer(minLength: 4)
                            Text("查看分析").bold()
                            Image(systemName: "arrow.right")
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button { showLocalAnalysisBanner = false } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("关闭本地分析横幅（可在设置 → 常规中重新开启）")
                    .accessibilityLabel("关闭本地分析横幅")
                }
                .font(.callout).foregroundStyle(DiskStyle.accent)
                .padding(.leading, 14).padding(.trailing, 8).frame(height: 44)
                .background(LinearGradient(colors: [DiskStyle.accent.opacity(0.12), .blue.opacity(0.06)],
                                           startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(DiskStyle.accent.opacity(0.2)))
            }
        }
        .lineLimit(1).padding(.top, 17).padding(.horizontal, width < 800 ? 14 : 23)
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
        segments.append(Segment(id: 5, title: "其他", bytes: other, color: .blue.opacity(0.55)))
        segments.append(Segment(id: 6, title: "可用", bytes: volume.free, color: .secondary.opacity(0.2)))
        return VStack(spacing: 7) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(segments) { item in
                        RoundedRectangle(cornerRadius: 2).fill(item.color)
                            .frame(width: max(0, geo.size.width - CGFloat(segments.count - 1) * 2) * Double(item.bytes) / Double(base))
                            .help(item.title + "  " + Format.bytes(item.bytes))
                    }
                }.clipShape(Capsule())
            }.frame(height: 11)
            HStack(spacing: 7) {
                ForEach(segments) { item in
                    if item.id != 0 { Spacer(minLength: 0) }
                    Button {
                        if let path = item.path { model.reveal(inDisk: path) }
                        else { model.navigate(page: .storage) }
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(item.color).frame(width: 8, height: 8)
                            Text(item.title).truncationMode(.middle)
                            Text(Format.bytes(item.bytes)).foregroundStyle(.secondary).fixedSize()
                        }.font(.system(size: 11))
                    }.buttonStyle(.plain).help(item.path ?? item.title)
                }
            }
        }
    }
}

struct DiskToolbar: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: SnapshotDiffState
    let period: DiskPeriod
    let sessions: [ScanSession]
    let width: CGFloat

    let hasTree: Bool
    let expandedAll: Bool
    let toggleAll: () -> Void
    let reset: () -> Void
    @State private var showFilters = true

    var body: some View {
        VStack(spacing: 0) {
            actions
            if showFilters { filters }
        }
        .font(.callout).lineLimit(1).padding(.horizontal, 18)
    }

    private var actions: some View {
        HStack(spacing: width < 970 ? 8 : 12) {
            if width > 1020 { Label("目录树", systemImage: "list.bullet.indent").fontWeight(.semibold) }
            Button(action: toggleAll) {
                Label(expandedAll ? "全部收起" : "全部展开", systemImage: expandedAll ? "chevron.up.2" : "chevron.down.2")
            }
            .help(expandedAll ? "收起所有子目录并恢复默认显示" : "展开已收录的全部匹配项目，包括 0 B 项")
            .buttonStyle(.bordered).foregroundStyle(DiskStyle.accent).fontWeight(.medium)
            .disabled(!hasTree).fixedSize()
            Divider().frame(height: 18)
            Toggle("仅看变化", isOn: $state.changesOnly).toggleStyle(.switch).controlSize(.small)
                .disabled(period.from == nil && !state.changesOnly)
                .help("显示占用发生变化的项目和它们的上级目录")
            Spacer(minLength: 0)
            Button {
                state.comparing.toggle()
                if !state.comparing { state.fromID = nil; state.toID = nil }
            } label: {
                Label(state.comparing ? "退出对比" : "快照对比", systemImage: "arrow.left.arrow.right")
            }.buttonStyle(.plain).disabled(sessions.count < 2 && !state.comparing)
            Menu {
                ForEach(BaselineChoice.allCases) { option in
                    Button(option.title) {
                        model.setBaseline(option)
                        state.fromID = nil
                        state.toID = nil
                    }.disabled(model.baselineCandidates[option] == nil || period.to?.root != model.primaryRoot)
                }
                Divider()
                Menu("对比终点") {
                    ForEach(sessions.dropLast()) { end in
                        Button(label(end)) {
                            state.comparing = true
                            state.toID = end.id
                            state.fromID = sessions.first { $0.finishedAt < end.finishedAt }?.id
                        }
                    }
                }
                Menu("对比起点") {
                    ForEach(sessions.filter { $0.finishedAt < (period.to?.finishedAt ?? .distantPast) }) { start in
                        Button(label(start)) {
                            state.comparing = true
                            state.fromID = start.id
                            state.toID = period.to?.id
                        }
                    }
                }
            } label: {
                Text(period.title).frame(width: 85, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: 91, height: 28)
            .overlay {
                HStack(spacing: 6) {
                    Text(period.title)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(Color.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WorkspaceStyle.paper)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(.secondary.opacity(0.35)))
                .allowsHitTesting(false).accessibilityHidden(true)
            }
            .disabled(sessions.count < 2)
            .accessibilityLabel("快照基准").accessibilityValue(period.title)
            .help("较上次或近 1、3、7、14、30 天。缺少基准的范围不可选。")
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索目录", text: $state.query).textFieldStyle(.plain)
                if !state.query.isEmpty {
                    Button { state.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 8).frame(width: width > 980 ? 172 : 120, height: 28)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(DiskStyle.stroke))
                .help("搜索快照及已展开目录中的名称或路径")
            Button { showFilters.toggle() } label: {
                Label(model.diskFilter.isActive ? "已筛选" : "筛选", systemImage: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(showFilters || model.diskFilter.isActive ? DiskStyle.accent : Color.primary)
            }
            .help(showFilters ? "隐藏筛选栏" : "显示筛选栏")
            Button { state.showInspector.toggle() } label: {
                Image(systemName: "sidebar.right").foregroundStyle(state.showInspector ? DiskStyle.accent : Color.secondary)
            }.help("详情栏")
        }
        .frame(height: 50)
    }

    private var filters: some View {
        @Bindable var model = model
        return HStack(spacing: 12) {
            DiskSizeSlider(value: $model.diskFilter.size)
            Divider().frame(height: 18)
            filterMenu(model.diskFilter.delta.barTitle, selection: $model.diskFilter.delta, options: DiskDeltaFilter.allCases,
                       title: \.menuTitle, active: model.diskFilter.delta != .all)
                .disabled(period.from == nil && model.diskFilter.delta == .all)
            filterMenu(model.diskFilter.share.barTitle, selection: $model.diskFilter.share, options: DiskShareFilter.allCases,
                       title: \.menuTitle, active: model.diskFilter.share != .all)
            filterMenu(model.diskFilter.conclusion.barTitle, selection: $model.diskFilter.conclusion, options: DiskConclusionFilter.allCases,
                       title: \.menuTitle, active: model.diskFilter.conclusion != .all)
            Spacer(minLength: 0)
            Button("重置", action: reset)
                .buttonStyle(.borderless)
                .disabled(!model.diskFilter.isActive && state.query.isEmpty && !state.changesOnly)
        }
        .padding(.horizontal, 12).frame(height: 40)
        .background(DiskStyle.accent.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .padding(.bottom, 10)
    }

    private func filterMenu<Option: Hashable>(_ label: String, selection: Binding<Option>, options: [Option],
                                               title: KeyPath<Option, String>, active: Bool) -> some View {
        Menu {
            Picker(label, selection: selection) {
                ForEach(options, id: \.self) { Text($0[keyPath: title]).tag($0) }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Text(label)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(active ? DiskStyle.accent : Color.primary)
            .padding(.horizontal, 9).frame(height: 26)
            .background(active ? DiskStyle.accent.opacity(0.1) : WorkspaceStyle.paper, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(DiskStyle.stroke))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(label)
    }

    private func label(_ s: ScanSession) -> String { "#\(s.id)  " + Format.dateTime(s.finishedAt) }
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
            Text("大小").fixedSize()
            Slider(value: position, in: 0...Double(DiskSizeFilter.steps.count - 1)) { editing in
                if editing {
                    preview = Double(value.index)
                } else if let preview {
                    value = DiskSizeFilter(index: Int(preview.rounded()))
                    self.preview = nil
                }
            }
            .controlSize(.small).frame(minWidth: 85, idealWidth: 160, maxWidth: 240)
            .accessibilityLabel("最小占用").accessibilityValue(current.title)
            Text(current.title).monospacedDigit().frame(width: 80, alignment: .leading)
                .foregroundStyle(current == .all ? Color.secondary : DiskStyle.accent)
        }
        .help("按当前占用筛选，向左拖到底取消大小限制")
    }
}
