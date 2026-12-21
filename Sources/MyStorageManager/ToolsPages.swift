import MSMCore
import SwiftUI

struct CLIPage: View {
    @Environment(AppModel.self) private var model
    private enum Query: String, CaseIterable, Identifiable {
        case ls, diff, history, habits, advise
        var id: String { rawValue }
        var title: String {
            switch self {
            case .ls: "大文件与目录"
            case .diff: "快照变化"
            case .history: "清理历史"
            case .habits: "清理习惯"
            case .advise: "Agent 提示词"
            }
        }
        var sorts: [String] {
            switch self {
            case .ls: ["size","share","name"]
            case .diff: ["abs","delta","after","name"]
            case .history: ["removed","name"]
            case .habits: ["count","removed","recent"]
            case .advise: []
            }
        }
    }
    @State private var query = Query.ls
    @State private var path = ""
    @State private var sort = ""
    @State private var top = ""
    @State private var share = ""
    @State private var depth = ""
    @State private var kind = ""
    @State private var direction = ""
    @State private var from = ""
    @State private var to = ""
    @State private var all = false
    @State private var asc = false
    @State private var json = false
    @State private var output = ""
    @State private var busy = false
    @State private var lastQuery: [String] = []
    @State private var copied = ""

    static func display(_ args: [String]) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/:+=@")
        return "msm " + args.map { s in
            if !s.isEmpty && s.unicodeScalars.allSatisfy(safe.contains) { return s }
            return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    private var args: [String] {
        var result = [query.rawValue]
        func add(_ flag: String, _ value: String) { if !value.isEmpty { result += [flag,value] } }
        if [.ls, .diff, .advise].contains(query) { result.append(path.isEmpty ? model.primaryRoot ?? "/" : PathUtil.normalize(path)) }
        if query == .ls { add("--at",to) }
        if query == .diff { add("--from",from); add("--to",to); add("--change",direction) }
        if query == .history && !to.isEmpty {
            if to == "all" { result += ["--runs","all"] } else { result.append(to) }
        }
        if [.ls,.diff,.history].contains(query) {
            add("--type",kind)
            if all { result.append("--all") }
            else {
                add("--top",top)
                if query == .ls { add("--min-share",share) }
                if query == .diff { add("--depth",depth) }
            }
        }
        if query == .advise { result.append("--prompt") }
        else {
            add("--sort",sort)
            if asc { result.append("--asc") }
        }
        if json { result.append("--json") }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.cli) {
                Button("复制帮助命令") { copy(["--help"], command: query.rawValue) }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                Button("查询快照") { run() }
                    .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                    .disabled(busy)
            }
            VStack(alignment: .leading, spacing: 14) {
                GlassSegmentedControl(
                    selection: $query,
                    items: Query.allCases.map { .init(value: $0, title: $0.title) }
                )
                .onChange(of: query) { _, _ in
                    sort = ""; top = ""; to = ""; from = ""; all = false; asc = false
                    lastQuery = []; copied = ""; output = ""
                }
                WorkspaceCard("") { controls }
                HStack {
                    Text("生成的命令").font(.headline)
                    Spacer()
                    Text(copied).font(.callout).foregroundStyle(.secondary)
                    Button("复制") { copy(args) }
                        .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                }
                Text(verbatim: Self.display(args)).font(.body.monospaced()).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(Color(red: 0.08, green: 0.09, blue: 0.14).opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                    .textSelection(.enabled)
                HStack {
                    Text("本地结果").font(.headline)
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Text("msm \(query.rawValue) --help").font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                ScrollView {
                    Text(verbatim: lastQuery == args ? String(output.prefix(100_000)) + (output.count > 100_000 ? "\n…界面仅预览前 10 万字符" : "") : "点击「查询快照」读取本地数据，不会触发扫描或调用模型。")
                        .font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .glassSurface(cornerRadius: SpatialMetrics.cardRadius, material: .regularMaterial)
            }.padding(22)
        }.onAppear { if lastQuery.isEmpty { run() } }
    }

    @ViewBuilder private var controls: some View {
        HStack {
            if [.ls,.diff,.advise].contains(query) { TextField(model.primaryRoot ?? "/", text: $path) }
            if query == .diff { TextField("起点 ID 或时间", text: $from) }
            if [.ls,.diff].contains(query) { TextField("最新快照 ID 或时间", text: $to) }
            if query == .history { TextField("最近清理 ID 或 all", text: $to) }
            if query == .diff {
                Picker("方向", selection: $direction) {
                    Text("全部").tag(""); Text("增长").tag("up"); Text("减少").tag("down")
                }.fixedSize()
            }
            if [.ls,.diff,.history].contains(query) {
                Picker("类型", selection: $kind) {
                    Text("全部").tag(""); Text("目录").tag("dir"); Text("文件").tag("file")
                }.fixedSize()
            }
        }.textFieldStyle(.roundedBorder)
        HStack(spacing: 12) {
            if [.ls,.diff,.history].contains(query) {
                Toggle("--all", isOn: $all)
                if !all {
                    Text("Top")
                    TextField(query == .history ? "50" : "10", text: $top).frame(width: 55)
                    if query == .ls {
                        Text("占比 >")
                        TextField("1", text: $share).frame(width: 50)
                        Text("%")
                    }
                    if query == .diff {
                        Text("层级")
                        TextField("2", text: $depth).frame(width: 50)
                    }
                }
            }
            Spacer()
            if let first = query.sorts.first {
                Picker("排序", selection: $sort) {
                    ForEach(query.sorts, id: \.self) { value in Text(value).tag(value == first ? "" : value) }
                }.fixedSize()
                Toggle("升序", isOn: $asc)
            }
            Toggle("JSON", isOn: $json)
        }.textFieldStyle(.roundedBorder)
    }

    private func copy(_ args: [String], command: String? = nil) {
        let value = Self.display((command.map { [$0] } ?? []) + args)
        model.copy(value)
        copied = command == nil ? "已复制命令" : "已复制帮助命令"
    }

    private func run() {
        guard let engine = model.engine, !busy else { return }
        busy = true
        let tokens = args
        Task {
            let text = await Task.detached {
                do {
                    return try tokens.first == "advise" ? DiskAdvice.run(tokens, engine: engine) : SnapshotCLI.run(tokens, engine: engine)
                } catch SnapshotQueryError.missingBaseline(let reason, let output) { return reason + "\n" + output }
                catch { return error.localizedDescription }
            }.value
            lastQuery = tokens
            output = text
            busy = false
        }
    }
}

struct WatchPage: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.watch) {
                Button("前往磁盘") { model.navigate(page: .disk) }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
            }
            Label("星标方便回看占用和定位，巡检会优先查看。关注不会触发清理或加锁。", systemImage: "star")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 12)
            if model.watched.isEmpty {
                ContentUnavailableView("还没有关注的路径", systemImage: "star", description: Text("选中磁盘页的文件或文件夹，点右侧星标。"))
            } else {
                ScrollView {
                    AppleGroupedSection(title: "已关注路径 · \(model.watched.count) 项") {
                        ForEach(Array(model.watched.enumerated()), id: \.element) { idx, path in
                            if idx > 0 { Divider().padding(.leading, 54).opacity(0.45) }
                            HStack(spacing: 11) {
                                AppleIconBadge(symbol: "star.fill", colors: [.orange, .yellow], size: 26)
                                Text(verbatim: PathUtil.display(path))
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                if let node = try? model.reader?.node(path: path), !node.nodeFlags.contains(.skipped) {
                                    Text(Format.bytes(node.totalBytes))
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Button("定位") { model.reveal(inDisk: path) }
                                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                                Button("取消关注") { model.toggleWatch(path) }
                                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                        }
                    }
                    .padding(22)
                }
            }
        }
    }
}
