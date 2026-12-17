import SwiftUI
import MSMCore

struct DiskHeader: View {
    @Environment(AppModel.self) private var model
    let tree: DiskTree?
    let period: DiskPeriod
    let width: CGFloat

    private var volume: (total: Int64, free: Int64) {
        if let s = period.to { return (s.volumeTotal, s.volumeFree) }
        return (model.volume.total, model.volume.free)
    }

    private var message: String {
        if let advice = model.advice, advice.from == period.from?.id, advice.session.id == period.to?.id {
            return advice.summary
        }
        guard let net = period.net else { return tree == nil ? "扫描后可查看空间分布和变化" : "暂无可比快照，已显示当前占用" }
        var text = "\(period.title)全盘已用空间净变化 \(DiskPeriod.signed(net))"
        if let tree, let item = tree.children[tree.root]?.max(by: { $0.deltaSortKey < $1.deltaSortKey }),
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
                    Text(tree.map { $0.root == "/" ? "Macintosh HD" : PathUtil.display($0.root) } ?? "磁盘空间")
                        .font(.system(size: 21, weight: .bold)).truncationMode(.middle)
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
                }.disabled(model.isScanning || model.isCleaning)
                Button {
                    if model.config.enabledRuleCount == 0 { model.navigate(page: .profiles) }
                    else { model.openCleanup(scope: tree?.root) }
                } label: {
                    if model.config.enabledRuleCount == 0 {
                        Label("选择开发类型", systemImage: "slider.horizontal.3")
                    } else {
                        Label("清理候选", systemImage: "paintbrush")
                    }
                }.buttonStyle(.borderedProminent)
            }.controlSize(.large)
            if let tree { capacity(tree) }
            Button { model.navigate(page: .agent) } label: {
                HStack(spacing: 10) {
                    Label("本地分析", systemImage: "sparkles").bold()
                    Text(message).foregroundStyle(Color.primary)
                    Spacer(minLength: 4)
                    Text("查看分析").bold()
                    Image(systemName: "arrow.right")
                }.font(.callout).foregroundStyle(DiskStyle.accent)
                    .padding(.horizontal, 14).frame(height: 44)
                    .background(LinearGradient(colors: [DiskStyle.accent.opacity(0.12), .blue.opacity(0.06)],
                                               startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(DiskStyle.accent.opacity(0.2)))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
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

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 12) {
            if width > 695 { Label("目录树", systemImage: "list.bullet.indent").fontWeight(.semibold) }
            Toggle("仅看变化", isOn: $state.changesOnly).toggleStyle(.switch).controlSize(.small)
                .disabled(period.from == nil && !state.changesOnly)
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
            .accessibilityLabel("快照基准").accessibilityValue(period.title)
            .help("较上次或近 1、3、7、14、30 天。缺少基准的范围不可选。")
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索目录", text: $state.query).textFieldStyle(.plain)
                if !state.query.isEmpty {
                    Button { state.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 8).frame(width: width > 850 ? 158 : 110, height: 28)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(DiskStyle.stroke))
                .help("搜索快照及已展开目录中的名称或路径")
            Menu {
                Picker("大小", selection: $model.diskFilter.size) {
                    ForEach(DiskSizeFilter.allCases) { Text($0.menuTitle).tag($0) }
                }
                Picker("变化", selection: $model.diskFilter.delta) {
                    ForEach(DiskDeltaFilter.allCases) { Text($0.menuTitle).tag($0) }
                }
                Picker("占上级", selection: $model.diskFilter.share) {
                    ForEach(DiskShareFilter.allCases) { Text($0.menuTitle).tag($0) }
                }
                Picker("建议", selection: $model.diskFilter.conclusion) {
                    ForEach(DiskConclusionFilter.allCases) { Text($0.menuTitle).tag($0) }
                }
                Divider()
                Button("清除筛选") { model.diskFilter = DiskFilter(); state.query = ""; state.changesOnly = false }
            } label: {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(model.diskFilter.isActive ? DiskStyle.accent : Color.primary)
            }.menuIndicator(.hidden).fixedSize().help("筛选目录")
            Button { state.showInspector.toggle() } label: {
                Image(systemName: "sidebar.right").foregroundStyle(state.showInspector ? DiskStyle.accent : Color.secondary)
            }.help("详情栏")
        }
        .font(.callout).lineLimit(1).padding(.horizontal, 20).frame(height: 55)
    }

    private func label(_ s: ScanSession) -> String { "#\(s.id)  " + Format.dateTime(s.finishedAt) }
}
