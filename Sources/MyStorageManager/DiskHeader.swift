import MSMCore
import SwiftUI

/// 磁盘页极简顶栏：左侧卷名 + 实时可用空间 + 快照基准，右侧轻量玻璃操作胶囊。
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
                        Text("可用 \(Format.bytes(model.volume.free))")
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

            Spacer(minLength: 12)

            if !model.degradedNotices.isEmpty {
                HStack(spacing: 6) {
                    ForEach(model.degradedNotices) { notice in
                        DegradedNoticePill(notice: notice)
                    }
                }
            }

            HStack(spacing: 8) {
                if model.isScanning {
                    Button {
                        model.cancelScan()
                    } label: {
                        Label(
                            model.isCancellingScan ? "正在停止…" : (model.scanIsCalibration ? "暂停校准" : "取消扫描"),
                            systemImage: "stop.circle"
                        )
                    }
                    .buttonStyle(GlassButtonStyle(tone: .destructive, compact: true))
                    .disabled(model.isCancellingScan)
                } else {
                    let needsCalibration = model.pendingCalibrationReason != nil
                    HStack(spacing: 2) {
                        Button {
                            model.scan(path: tree?.root)
                        } label: {
                            Label(
                                needsCalibration ? "开始校准" : "增量刷新",
                                systemImage: needsCalibration ? "wrench.and.screwdriver" : "arrow.triangle.2.circlepath"
                            )
                        }
                        .buttonStyle(GlassButtonStyle(tone: needsCalibration ? .amber : .subtle, compact: true))
                        .disabled(model.isCleaning || model.deletingSnapshots)
                        .help(needsCalibration ? "按顶层目录分批校准缓存，支持随时暂停续跑" : "只重读上次扫描以来变动过的目录")

                        Menu {
                            Button("增量刷新（仅变动目录）") {
                                model.scan(path: tree?.root, full: false)
                            }
                            Button("全量重扫（重建整盘缓存，耗时较长）") {
                                model.scan(path: tree?.root, full: true)
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 28)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(model.isCleaning || model.deletingSnapshots)
                        .help("选择扫描方式")
                    }
                }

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
        .padding(.bottom, 10)
        .padding(.horizontal, width < 820 ? 14 : 20)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
        }
    }
}

/// 磁盘页直接展开的一键高频工具条（替代原来藏进小弹窗的设计）：
/// - 全部展开/收起、仅看变化、仅可清理、快照对比、可用周期分段器（不可用项明确置灰并提示原因）、搜索框全部一键直达；
/// - 最小占用/变化/占上级/建议可展开为紧贴其下的单行筛选条，不遮挡目录树行内容。
struct DiskControlRibbon: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: SnapshotDiffState
    let period: DiskPeriod
    let sessions: [ScanSession]
    let hasTree: Bool
    let expandedAll: Bool
    let toggleAll: () -> Void
    let reset: () -> Void

    @State private var showFilterStrip = false

    private var cleanableOnly: Binding<Bool> {
        Binding(
            get: { model.diskFilter.conclusion == .cleanable },
            set: { model.diskFilter.conclusion = $0 ? .cleanable : .all }
        )
    }

    private var visibleBaselines: [BaselineChoice] {
        // 优先展示「较上次」以及当前真实有历史快照支撑的周期，若近 7 天暂无更早快照则自动展示近 1 天/近 3 天并置灰提示近 7 天。
        var list: [BaselineChoice] = [.previous]
        if model.baselineCandidates[.day1] != nil { list.append(.day1) }
        if model.baselineCandidates[.day3] != nil { list.append(.day3) }
        list.append(.day7)
        if model.baselineCandidates[.day30] != nil { list.append(.day30) }
        return list
    }

    private var baselineBinding: Binding<BaselineChoice> {
        Binding(
            get: { model.baselineChoice },
            set: { next in
                model.setBaseline(next)
                state.fromID = nil
                state.toID = nil
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            // 第一行：全部高频操作直接展开，一键直达
            HStack(spacing: 9) {
                Button(action: toggleAll) {
                    Label(expandedAll ? "全部收起" : "全部展开", systemImage: expandedAll ? "chevron.up.2" : "chevron.down.2")
                }
                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                .disabled(!hasTree)

                GlassSwitchToggle(
                    title: "仅看变化",
                    isOn: $state.changesOnly,
                    disabled: period.from == nil && !state.changesOnly
                )

                GlassSwitchToggle(
                    title: "仅可清理",
                    isOn: cleanableOnly
                )

                Rectangle().fill(Color.primary.opacity(0.10)).frame(width: 1, height: 16)

                // 互斥周期分段器：真实可用的周期直接可点，暂无更早快照的周期清晰置灰并附 tooltip 说明原因
                GlassSegmentedControl(
                    selection: baselineBinding,
                    items: visibleBaselines.map { option in
                        let available = model.baselineCandidates[option] != nil && period.to?.root == model.primaryRoot
                        let tip = available
                            ? "切换到「\(option.title)」基准对比"
                            : "当前最早快照不足 \(option.days ?? 1) 天，暂无法按「\(option.title)」对比"
                        return .init(value: option, title: option.title, enabled: available, helpText: tip)
                    },
                    disabled: sessions.count < 2
                )

                Button {
                    state.comparing.toggle()
                    if !state.comparing { state.fromID = nil; state.toID = nil }
                } label: {
                    Label(state.comparing ? "退出对比" : "快照对比", systemImage: "arrow.left.arrow.right")
                }
                .buttonStyle(GlassButtonStyle(tone: state.comparing ? .accent : .subtle, compact: true))
                .disabled(sessions.count < 2 && !state.comparing)

                Spacer(minLength: 4)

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
                .frame(width: 152, height: 27)
                .background(Color.primary.opacity(0.07), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5))

                Button {
                    withAnimation(SpatialMetrics.snappySpring) { showFilterStrip.toggle() }
                } label: {
                    Label(model.diskFilter.isActive ? "已筛选" : "筛选", systemImage: "line.3.horizontal.decrease.circle")
                }
                .buttonStyle(GlassButtonStyle(tone: (showFilterStrip || model.diskFilter.isActive) ? .accent : .subtle, compact: true))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)

            // 可选展开的第二行：大小滑杆 + 变化 / 占上级 / 建议 + 自定义起止快照
            if showFilterStrip || state.comparing || model.diskFilter.isActive {
                filterStrip
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 0.5)
        }
    }

    private var filterStrip: some View {
        @Bindable var model = model
        return HStack(spacing: 12) {
            DiskSizeSlider(value: $model.diskFilter.size)
            Rectangle().fill(Color.primary.opacity(0.10)).frame(width: 1, height: 16)
            Picker("变化", selection: $model.diskFilter.delta) {
                ForEach(DiskDeltaFilter.allCases) { Text($0.menuTitle).tag($0) }
            }
            .labelsHidden().controlSize(.small).fixedSize()
            .disabled(period.from == nil && model.diskFilter.delta == .all)

            Picker("占上级", selection: $model.diskFilter.share) {
                ForEach(DiskShareFilter.allCases) { Text($0.menuTitle).tag($0) }
            }
            .labelsHidden().controlSize(.small).fixedSize()

            Picker("建议", selection: $model.diskFilter.conclusion) {
                ForEach(DiskConclusionFilter.allCases) { Text($0.menuTitle).tag($0) }
            }
            .labelsHidden().controlSize(.small).fixedSize()

            if state.comparing && sessions.count >= 2 {
                Rectangle().fill(Color.primary.opacity(0.10)).frame(width: 1, height: 16)
                Menu("自定义起止快照") {
                    Menu("对比起点") {
                        ForEach(sessions.filter { $0.finishedAt < (period.to?.finishedAt ?? .distantPast) }) { start in
                            Button("#\(start.id)  " + Format.dateTime(start.finishedAt)) {
                                state.comparing = true
                                state.fromID = start.id
                                state.toID = period.to?.id
                            }
                        }
                    }
                    Menu("对比终点") {
                        ForEach(sessions.dropLast()) { end in
                            Button("#\(end.id)  " + Format.dateTime(end.finishedAt)) {
                                state.comparing = true
                                state.toID = end.id
                                state.fromID = sessions.first { $0.finishedAt < end.finishedAt }?.id
                            }
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
            }

            Spacer(minLength: 0)

            Button("重置", action: reset)
                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                .disabled(!model.diskFilter.isActive && state.query.isEmpty && !state.changesOnly)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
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
            Text("大小").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize()
            Slider(value: position, in: 0...Double(DiskSizeFilter.steps.count - 1)) { editing in
                if editing {
                    preview = Double(value.index)
                } else if let preview {
                    value = DiskSizeFilter(index: Int(preview.rounded()))
                    self.preview = nil
                }
            }
            .controlSize(.small)
            .frame(minWidth: 90, idealWidth: 150, maxWidth: 200)
            Text(current.title)
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .frame(width: 72, alignment: .leading)
                .foregroundStyle(current == .all ? Color.secondary : WorkspaceStyle.accent)
        }
    }
}
