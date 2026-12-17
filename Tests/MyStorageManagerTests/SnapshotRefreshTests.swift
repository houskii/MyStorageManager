import Foundation
import MSMCore
@testable import MyStorageManager
import Testing

struct SnapshotRefreshTests {
    @MainActor @Test func deletingBaselineThenClearingRefreshesHome() async throws {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let root = tmp.appendingPathComponent("scan")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = AppPaths(root: tmp.appendingPathComponent("data").path)
        try Data(repeating: 7, count: 2_000_000).write(to: root.appendingPathComponent("file"))
        let engine = try Engine(paths: paths)
        let first = try #require(try engine.scanner.scan(path: root.path).session)
        let last = try #require(try engine.scanner.scan(path: root.path, forceFull: true).session)
        let model = AppModel(paths: paths)
        model.setBaseline(.previous)
        #expect(model.baselineSession == first)
        model.diffState.comparing = true
        model.diffState.changesOnly = true
        model.diffState.fromID = first.id
        model.diffState.toID = last.id
        model.diskFilter.delta = .increased
        func remove(_ request: SnapshotRemoval) async throws {
            model.removeSnapshots(request)
            for _ in 0..<200 where model.deletingSnapshots { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!model.deletingSnapshots && model.removalError == nil)
        }
        try await remove(.one(first))
        #expect(model.latestSession == last && model.baselineSession == nil)
        #expect(!model.diffState.comparing && !model.diffState.changesOnly)
        #expect(model.diffState.fromID == nil && model.diffState.toID == nil)
        #expect(model.diskFilter.delta == .all)
        try await remove(.all(model.sessions))
        #expect(model.sessions.isEmpty && model.latestSession == nil)
        #expect(model.advice == nil && model.report == nil)
        #expect(model.snapshotRevision == 2 && !model.roots.isEmpty)
        let tree = try DiskTree.read(root: root.path, period: .init(historical: false, title: ""),
                                    store: engine.sessions, cache: engine.cache, opening: [], initial: false)
        #expect(tree.children[root.path]?.first?.name == "file")
        #expect(tree.children[root.path]?.first?.delta == nil)
    }
}
