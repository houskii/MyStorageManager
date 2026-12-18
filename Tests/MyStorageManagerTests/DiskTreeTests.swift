import Foundation
import MSMCore
@testable import MyStorageManager
import Testing

struct DiskTreeTests {
    private func row(_ name: String, _ bytes: Int64) -> DiskRow {
        DiskRow(path: "/demo/" + name, name: PathUtil.lastComponent(name), bytes: bytes,
                files: 0, dirs: 0, newest: 0, isDirectory: true, flags: [])
    }

    private func list(_ tree: DiskTree, _ state: SnapshotDiffState, size: Int = 0) -> DiskListing {
        tree.lines(expansion: state.expansion, only: state.changesOnly, query: state.query,
                   filter: DiskFilter(size: .init(index: size)),
                   sort: .init(.bytes, order: .reverse), verdicts: [:])
    }

    @Test func rankAndStrictShareWithIndependentZeroGroup() throws {
        var tree = DiskTree(root: "/demo", total: 10_000)
        let state = SnapshotDiffState()
        let small = [row("onePercent", 100), row("less", 99), row("empty", 0)]
        tree.children[tree.root] = [row("large", 9801)] + small
        let first = list(tree, state)
        #expect(first.rows.map(\.row.name) == ["large"])
        #expect(first.rows.first?.remainders.map(\.count) == [2, 1])
        tree.children[tree.root] = (1...21).map { row("dir\($0)", 400) } + small
        #expect(list(tree, state).rows.count == 20)
        #expect(list(tree, state).rows.last?.remainders.map(\.count) == [3, 1])
        state.expansion.revealed.insert(tree.root)
        #expect(list(tree, state).rows.count == 23)
        state.expansion.zeros.insert(tree.root)
        #expect(list(tree, state).rows.count == 24)
    }

    @Test func zeroDoesNotConsumeRankWhenSortingByName() {
        var tree = DiskTree(root: "/demo", total: 10_000)
        tree.children[tree.root] = [row("a", 0)] + (1...21).map { row("b\($0)", 400) }
        let visible = tree.lines(expansion: DiskExpansion(), only: false, query: "", filter: DiskFilter(),
                                 sort: .init(.name), verdicts: [:])
        #expect(visible.rows.count == 20)
        #expect(visible.rows.last?.remainders.map(\.count) == [1, 1])
    }

    @Test func emptyAndAllHiddenHaveClickableRemainders() throws {
        var tree = DiskTree(root: "/demo", total: 0)
        let state = SnapshotDiffState()
        tree.children[tree.root] = [row("empty", 0)]
        #expect(list(tree, state).rootRemainders.first?.zero == true)
        state.expansion.zeros.insert(tree.root)
        #expect(list(tree, state).rows.count == 1)
        tree.total = 100
        tree.children[tree.root] = [row("folder", 100)]
        tree.children["/demo/folder"] = [row("folder/empty", 0)]
        state.expansion.opened.insert("/demo/folder")
        #expect(list(tree, state).rows.first?.remainders.first?.parent == "/demo/folder")
        state.expansion.zeros.insert("/demo/folder")
        #expect(list(tree, state).rows.count == 2)
    }

    @Test func sliderPreservesOpenBranchesAndManualReopenIsOneLevel() throws {
        var tree = DiskTree(root: "/demo", total: 10_000_000)
        let state = SnapshotDiffState()
        tree.children[tree.root] = [row("a", 6_000_000), row("b", 4_000_000)]
        tree.children["/demo/a"] = [row("a/c", 6_000_000)]
        tree.children["/demo/a/c"] = [row("a/c/d", 6_000_000)]
        tree.children["/demo/b"] = [row("b/e", 4_000_000)]
        state.expansion.opened.insert("/demo/a")
        for index in [1, 2, 5, 9, 0] {
            let visible = list(tree, state, size: index)
            let names = visible.rows.map(\.row.name)
            #expect(names == (index == 9 ? [] : index == 5 ? ["a","c"] : ["a","c","b"]))
        }
        state.expansion = DiskExpansion(mode: .all)
        #expect(list(tree, state).rows.count == 5)
        state.expansion.toggle(try #require(list(tree, state).rows.first))
        state.expansion.toggle(try #require(list(tree, state, size: 2).rows.first))
        #expect(list(tree, state).rows.map(\.row.name) == ["a","c","b","e"])
        state.expansion = DiskExpansion()
        #expect(list(tree, state, size: 2).rows.count == 2)
    }

    @Test func addedShareCountsOnlyPositiveAdditions() {
        var tree = DiskTree(root: "/demo", total: 100)
        var upBig = row("upBig", 60); upBig.delta = 10_000_000_000
        var upSmall = row("upSmall", 20); upSmall.delta = 2_500_000_000
        var down = row("down", 20); down.delta = -15_000_000_000
        tree.children[tree.root] = [upBig, upSmall, down]
        // 只汇总增长项：10 GB + 2.5 GB = 12.5 GB，减少项不计入分母也不算新增占比。
        #expect(tree.rootAddedBytes == 12_500_000_000)
        #expect(DiskPeriod.addedShareText(DiskPeriod.addedShare(upBig.delta, totalAdded: tree.rootAddedBytes)) == "80.0%")
        #expect(DiskPeriod.addedShareText(DiskPeriod.addedShare(upSmall.delta, totalAdded: tree.rootAddedBytes)) == "20.0%")
        #expect(DiskPeriod.addedShare(down.delta, totalAdded: tree.rootAddedBytes) == nil)
        #expect(DiskPeriod.addedShareText(DiskPeriod.addedShare(down.delta, totalAdded: tree.rootAddedBytes)) == "—")
        #expect(DiskPeriod.addedShareText(DiskPeriod.addedShare(5_000_000, totalAdded: tree.rootAddedBytes)) == "<0.1%")
        #expect(DiskPeriod.addedShareText(DiskPeriod.addedShare(15_000_000_000, totalAdded: tree.rootAddedBytes)) == ">100%")
        #expect(DiskPeriod.addedShareText(DiskPeriod.addedShare(1_000_000, totalAdded: 0)) == "—")
    }

    @Test func multiSelectSupportsToggleAndShiftRange() {
        let ids = ["/a", "/b", "/c", "/d", "/e"]
        // 单击选中 /b 并设为锚点
        let s1 = DiskSelectionLogic.apply(clicked: "/b", in: ids, current: [], anchor: nil, modifiers: .init())
        #expect(s1 == .init(selection: ["/b"], anchor: "/b"))
        // Shift+点击 /d 连续选中 /b.../d，锚点保持 /b
        let s2 = DiskSelectionLogic.apply(clicked: "/d", in: ids, current: s1.selection, anchor: s1.anchor, modifiers: .init(shift: true))
        #expect(s2 == .init(selection: ["/b", "/c", "/d"], anchor: "/b"))
        // Ctrl/Cmd+点击 /c 取消选中 /c，锚点更新为 /c
        let s3 = DiskSelectionLogic.apply(clicked: "/c", in: ids, current: s2.selection, anchor: s2.anchor, modifiers: .init(toggle: true))
        #expect(s3 == .init(selection: ["/b", "/d"], anchor: "/c"))
        // Ctrl/Cmd+点击 /a 追加选中 /a
        let s4 = DiskSelectionLogic.apply(clicked: "/a", in: ids, current: s3.selection, anchor: s3.anchor, modifiers: .init(toggle: true))
        #expect(s4 == .init(selection: ["/a", "/b", "/d"], anchor: "/a"))
        // Shift+Ctrl/Cmd+点击 /e：保留已有选择并追加 /a.../e 并集
        let s5 = DiskSelectionLogic.apply(clicked: "/e", in: ids, current: ["/d"], anchor: "/c", modifiers: .init(toggle: true, shift: true))
        #expect(s5 == .init(selection: ["/c", "/d", "/e"], anchor: "/c"))
    }

    @Test @MainActor func manualCleanupQueueDeduplicatesAncestorsAndBuildsPlan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("msm-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = AppModel(paths: AppPaths(root: dir.path))
        let child = DiskRow(path: "/tmp/a/b", name: "b", bytes: 200, files: 1, dirs: 0, newest: 0, isDirectory: false, flags: [])
        let parent = DiskRow(path: "/tmp/a", name: "a", bytes: 500, files: 3, dirs: 1, newest: 0, isDirectory: true, flags: [])
        let sibling = DiskRow(path: "/tmp/c", name: "c", bytes: 300, files: 2, dirs: 1, newest: 0, isDirectory: true, flags: [])

        model.addToCleanupQueue([child, sibling])
        #expect(model.manualCleanupQueue.map(\.path) == ["/tmp/a/b", "/tmp/c"])
        #expect(model.manualCleanupTotalBytes == 500)

        // 加入父目录 /tmp/a 自动覆盖其子项 /tmp/a/b
        model.addToCleanupQueue([parent])
        #expect(model.manualCleanupQueue.map(\.path) == ["/tmp/c", "/tmp/a"])
        #expect(model.isQueuedForCleanup("/tmp/a/b"))
        #expect(model.manualCleanupTotalBytes == 800)

        // 再加入已被覆盖的子项不重复添加
        model.addToCleanupQueue([child])
        #expect(model.manualCleanupQueue.count == 2)

        let plan = model.manualCleanupPlan()
        #expect(plan.items.count == 2)
        #expect(plan.estimatedBytes == 800)

        model.removeFromCleanupQueue(["/tmp/c"])
        #expect(model.manualCleanupQueue.map(\.path) == ["/tmp/a"])
        model.clearCleanupQueue()
        #expect(model.manualCleanupQueue.isEmpty)
    }
}
