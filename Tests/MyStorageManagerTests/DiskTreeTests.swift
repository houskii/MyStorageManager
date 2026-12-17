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

    @Test func netShareFollowsItemSignClampsOver100AndHidesOffsettingNet() {
        let negativeNet: Int64 = -1_375_000_000
        let gross: Int64 = 21_400_000_000 // |net| / gross ≈ 6.4% >= 5%
        // 全盘净减少时，增长项应为正号，超过 100% 时截断。
        let largeGrow = DiskPeriod.contribution(10_000_000_000, net: negativeNet, grossChange: gross)
        #expect((largeGrow ?? 0) > 7)
        #expect(DiskPeriod.netShare(largeGrow) == "+>100%")
        let smallGrow = DiskPeriod.contribution(612_000_000, net: negativeNet, grossChange: gross)
        #expect(DiskPeriod.netShare(smallGrow) == "+44.5%")
        let tinyGrow = DiskPeriod.contribution(500_000, net: negativeNet, grossChange: gross)
        #expect(DiskPeriod.netShare(tinyGrow) == "+<0.1%")
        // 减少项始终为负号，超过 100% 截断为 −>100%。
        let largeDrop = DiskPeriod.contribution(-11_400_000_000, net: negativeNet, grossChange: gross)
        #expect((largeDrop ?? 0) < -8)
        #expect(DiskPeriod.netShare(largeDrop) == "−>100%")
        let modestDrop = DiskPeriod.contribution(-2_000_000_000, net: 10_000_000_000, grossChange: 14_000_000_000)
        #expect(DiskPeriod.netShare(modestDrop) == "−20.0%")
        // 净变化低于 10 MB 或不足总波动 5% 时视为几乎抵消，隐藏净占比。
        #expect(DiskPeriod.contribution(500_000_000, net: 5_000_000, grossChange: 10_000_000) == nil)
        #expect(DiskPeriod.netShare(DiskPeriod.contribution(10_000_000_000, net: -200_000_000, grossChange: 20_000_000_000)) == "—")
        #expect(DiskPeriod.netShare(DiskPeriod.contribution(1_000_000_000, net: 0)) == "—")

        var tree = DiskTree(root: "/demo", total: 100)
        var up = row("up", 60)
        up.delta = 10_000_000_000
        var down = row("down", 40)
        down.delta = -11_400_000_000
        tree.children[tree.root] = [up, down]
        #expect(tree.rootGrossChange == 21_400_000_000)
    }
}
