import MSMCore
import SwiftUI

/// 磁盘页极简顶栏：左侧展示卷名、实时可用空间与快照基准，右侧提供轻量玻璃「智能扫描」与「清理候选」按钮，不再堆叠多余横幅与伪灵动岛。
struct DiskHeader: View {
    @Environment(AppModel.self) private var model
    let tree: DiskTree?
    let period: DiskPeriod
    let width: CGFloat

    private var usedRatio: Double {
        guard model.volume.total > 0 else { return 0 }
        return min(1, max(0, Double(model.volume.used) / Double(model.volume.total)))
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                BrandGlassIcon(size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(tree.map { $0.root == "/" ? "Macintosh HD" : PathUtil.display($0.root) } ?? "磁盘空间")
                            .font(.system(size: 16, weight: .bold))
                            .tracking(-0.3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let root = tree?.root, model.isLocked(root) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(WorkspaceStyle.accent)
                                .help(ProtectedPaths.permanentLock(root) ? "永久保护此目录，子项可单独管理" : "已保护")
                        }
                    }
                    HStack(spacing: 6) {
                        Text("实时可用 \(Format.bytes(model.volume.free))")
                            .fontWeight(.semibold)
                            .foregroundStyle(usedRatio > 0.90 ? Color.orange : WorkspaceStyle.accent)
                        Text("/ \(Format.bytes(model.volume.total))")
                        if let s = period.to {
                            Text("· 快照 #\(s.id)（\(Format.relative(s.finishedAt))）· \(period.title)")
                        }
                    }
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }

            Spacer(minLength: 16)

            HStack(spacing: 8) {
                Button {
                    model.scan(path: tree?.root)
                } label: {
                    Label(model.isScanning ? "扫描中…" : "智能扫描", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                .disabled(model.isScanning || model.isCleaning || model.deletingSnapshots)

                Button {
                    if model.config.enabledRuleCount == 0 && model.manualCleanupQueue.isEmpty {
                        model.navigate(page: .profiles)
                    } else {
                        model.openCleanup(scope: tree?.root)
                    }
                } label: {
                    if !model.manualCleanupQueue.isEmpty {
                        Label("待清理 (\(model.manualCleanupQueue.count))", systemImage: "paintbrush.fill")
                    } else {
                        Label("清理候选", systemImage: "paintbrush")
                    }
                }
                .buttonStyle(GlassButtonStyle(tone: model.manualCleanupQueue.isEmpty ? .accent : .amber, compact: true))
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 12)
        .padding(.horizontal, width < 820 ? 14 : 20)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
        }
    }
}

/// 底部居中悬浮的液态玻璃控制胶囊：自定义玻璃 Switch + 自定义 matchedGeometry 滑动 Segmented 胶囊（告别方形 AppKit Picker）。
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
        HStack(spacing: 11) {
            // 搜索框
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
            .padding(.horizontal, 11)
            .frame(width: 138, height: 30)
            .background(Color.black.opacity(0.20), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))

            Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 18)

            // 独立布尔开关（自定义液态玻璃 Switch，单行不折行）
            GlassSwitchToggle(
                title: "仅看变化",
                isOn: $state.changesOnly,
                disabled: period.from == nil && !state.changesOnly
            )

            GlassSwitchToggle(
                title: "仅可清理",
                isOn: cleanableOnly
            )

            Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 18)

            // 互斥单选胶囊分段控制器（物理弹簧滑块，无硬直角蓝色块）
            GlassSegmentedControl(
                selection: quickBaseline,
                items: [
                    .init(value: .previous, title: "较上次"),
                    .init(value: .day7, title: "近 7 天"),
                    .init(value: .day30, title: "近 30 天")
                ],
                disabled: sessions.count < 2
            )

            // 高级筛选弹出浮层
            Button {
                showAdvancedFilters.toggle()
            } label: {
                Image(systemName: model.diskFilter.isActive || state.comparing ? "line.3.horizontal.decrease.circle.fill" : "slider.horizontal.3")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(model.diskFilter.isActive || state.comparing ? WorkspaceStyle.accent : .primary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.08), in: Circle())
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
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("重置筛选")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .glassCapsule(material: .regularMaterial, elevated: true)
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
