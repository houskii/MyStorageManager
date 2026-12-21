import MSMCore
import SwiftUI

struct ProfilesView: View {
    @Environment(AppModel.self) private var model
    @State private var profiles = Set<DeveloperProfile>()
    @State private var changes: [String: Bool] = [:]
    @State private var sizes: [String: Int64] = [:]

    private var visible: [DeveloperProfile] { DeveloperProfile.allCases.filter(profiles.contains) }
    private var busy: Bool { model.isScanning || model.isEvaluating || model.isCleaning }
    private var count: Int {
        model.config.enabledRuleCount + changes.values.reduce(0) { $0 + ($1 ? 1 : -1) }
    }
    private var otherEnabled: [CleanupRule] {
        let shown = Set(visible.flatMap(\.rules).map(\.id))
        return BuiltinRules.all.filter { !shown.contains($0.id) && model.config.ruleOverrides[$0.id]?.enabled == true }
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.profiles) {
                Text("启用 \(count) 条 · 不会自动清理").font(.callout).foregroundStyle(.secondary)
                Button("保存规则", action: save)
                    .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                    .disabled(busy || model.reader == nil)
            }
            GeometryReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("选择开发类型查看建议，可多选。只有逐项勾选并保存的规则才会加入候选。")
                            .foregroundStyle(.secondary)
                        let columns = proxy.size.width >= 880 ? 5 : 3
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 12) {
                            ForEach(DeveloperProfile.allCases) { profile in tile(profile) }
                        }
                        if profiles.isEmpty && otherEnabled.isEmpty {
                            WorkspaceCard("尚未选择类型") {
                                Text("可以只查看磁盘和增长情况，随时回来添加规则。").foregroundStyle(.secondary)
                            }
                        }
                        if !profiles.isEmpty && model.roots.isEmpty {
                            Label("尚无扫描记录。请先在磁盘空间页完成扫描，再选择实际存在的目录。", systemImage: "info.circle")
                                .foregroundStyle(.secondary)
                        }
                        let groups = proxy.size.width >= 840 ? 2 : 1
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: groups), spacing: 16) {
                            ForEach(visible) { profile in
                                WorkspaceCard("\(profile.title) · 可选规则") {
                                    if profile == .ai {
                                        Text("仅复核过期临时文件和缓存。排除会话、记忆、凭据、配置和正在使用的文件。")
                                            .font(.callout).foregroundStyle(.secondary)
                                    }
                                    rows(profile.rules)
                                    if profile == .other {
                                        Divider()
                                        Button("在磁盘空间中逐项查看下载目录") {
                                            model.navigate(page: .disk, path: "~/Downloads")
                                        }
                                        .disabled((try? model.reader?.node(path: "~/Downloads")) == nil)
                                    }
                                }
                            }
                            if !otherEnabled.isEmpty {
                                WorkspaceCard("已启用的其他规则") {
                                    Text("切换开发类型不会关闭已保存的规则。取消勾选后保存即可关闭。")
                                        .font(.callout).foregroundStyle(.secondary)
                                    rows(otherEnabled)
                                }
                            }
                        }
                    }.padding(26)
                }
            }
        }
        .onAppear {
            profiles = Set(model.config.developerProfiles)
            changes = [:]
            refreshSizes()
        }
        .onChange(of: model.roots) { refreshSizes() }
        .onChange(of: model.evaluatedAt) { refreshSizes() }
    }

    private func tile(_ profile: DeveloperProfile) -> some View {
        let selected = profiles.contains(profile)
        let accent = WorkspaceStyle.accent
        return Button {
            if selected {
                profiles.remove(profile)
                // 撤销尚未保存的新增项，不改动用户已有的开关。
                for rule in profile.rules where changes[rule.id] == true { changes[rule.id] = nil }
            } else {
                profiles.insert(profile)
                refreshSizes()
            }
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Image(systemName: profile.symbol).foregroundStyle(profile.color)
                        .frame(width: 31, height: 31)
                        .background(profile.color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    Text(profile.title).font(.headline)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(accent)
                    }
                }
                Text(profile.caption).foregroundStyle(.secondary).font(.caption).lineLimit(1).minimumScaleFactor(0.85)
            }
            .padding(14).frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
            .glassSurface(cornerRadius: SpatialMetrics.cardRadius, material: .regularMaterial)
            .overlay(RoundedRectangle(cornerRadius: SpatialMetrics.cardRadius, style: .continuous).strokeBorder(accent.opacity(selected ? 0.72 : 0), lineWidth: 1.2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func rows(_ rules: [CleanupRule]) -> some View {
        ForEach(rules) { rule in
            if rule.id != rules.first?.id { Divider() }
            let saved = model.config.ruleOverrides[rule.id]?.enabled == true
            let bytes = sizes[rule.id]
            HStack(spacing: 10) {
                if saved || bytes != nil {
                    Toggle(rule.title, isOn: Binding(
                        get: { changes[rule.id] ?? saved },
                        set: { changes[rule.id] = ($0 == saved ? nil : $0) }
                    )).labelsHidden().toggleStyle(.checkbox)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(rule.profilePath ?? rule.title).fontWeight(.semibold).textSelection(.enabled)
                    Text(bytes != nil || saved ? rule.summary : "本次扫描未匹配到可用目录，不会添加")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if let bytes {
                    Text(Format.bytes(bytes)).foregroundStyle(WorkspaceStyle.accent).fontWeight(.semibold)
                        .monospacedDigit().help("扫描时的目录占用，实际候选大小以清理预览为准")
                } else {
                    Text(saved ? "已配置" : "未匹配").font(.caption).foregroundStyle(.secondary)
                        .padding(5).background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    private func refreshSizes() {
        guard let cache = model.reader else { return }
        let config = model.config
        var found: [String: Int64] = [:]
        for rule in visible.flatMap(\.rules) { found[rule.id] = config.detectedBytes(for: rule, cache: cache) }
        sizes = found
        changes = changes.filter { !$0.value || found[$0.key] != nil }
    }

    private func save() {
        guard let cache = model.reader, !busy else { return }
        var skipped: [String] = []
        model.toast = nil
        model.updateConfig { config in
            skipped = config.applyProfiles(profiles, changes: changes, cache: cache)
        }
        guard model.toast == nil else { return }
        model.toast = skipped.isEmpty ? "已保存 \(model.config.enabledRuleCount) 条规则 · 本次清理选择仍为空"
            : "\(skipped.count) 个目录已不可用，未加入规则"
        changes = [:]
        model.evaluateRules()
        model.openCleanup(scope: model.primaryRoot ?? "/")
    }
}

private extension DeveloperProfile {
    var symbol: String {
        switch self {
        case .client: "laptopcomputer"
        case .python: "chevron.left.forwardslash.chevron.right"
        case .node: "shippingbox"
        case .ai: "cpu"
        case .other: "folder"
        }
    }
    var color: Color {
        switch self {
        case .client: .indigo
        case .python: .blue
        case .node: .purple
        case .ai: .pink
        case .other: .orange
        }
    }
    var caption: String {
        switch self {
        case .client: "Gradle · Xcode · 构建产物"
        case .python: "pip · uv · 虚拟环境"
        case .node: "项目依赖 · npm"
        case .ai: ".codex · .claude"
        case .other: "应用缓存 · 下载目录"
        }
    }
}
