import Foundation
@testable import MSMCore
import Testing

@Suite(.serialized) struct ScanV9Tests {
    @Test func eventReductionUsesBoundariesAndPreservesGaps() {
        let reduced = FSEventsHistory.reduce([
            .init(path: "/r/a/b", flags: 0), .init(path: "/r//a/", flags: 0),
            .init(path: "/r/a", flags: 2), .init(path: "/r/ab", flags: 0),
            .init(path: "", flags: 16)
        ], under: ["/r"])
        #expect(!reduced.requiresFullRescan)
        #expect(reduced.eventCount == 4)
        #expect(Set(reduced.changes.map(\.path)) == ["/r/a", "/r/ab"])
        #expect(reduced.changes.contains { $0.path == "/r/a" && $0.dropped && $0.recursive })
        for flags: UInt32 in [1, 2, 4, 8, 32, 16 | 4] {
            #expect(FSEventsHistory.reduce([.init(path: "/r", flags: flags)], under: ["/r"]).requiresFullRescan)
        }
    }

    @Test func wholeDiskReplayDistinguishesHistoryDoneFromDroppedRoot() {
        let done = FSEventsHistory.RawEvent(path: "/", flags: 0x10)
        let normal = FSEventsHistory.reduce([
            .init(path: "/System/Volumes/Data", flags: 1), .init(path: "/Users/example/", flags: 0), done
        ], under: ["/"])
        #expect(!normal.requiresFullRescan)
        #expect(normal.eventCount == 2)
        let dropped = FSEventsHistory.reduce([
            .init(path: "/Users/example/", flags: 0), .init(path: "/", flags: 0x03), done
        ], under: ["/"])
        #expect(dropped.requiresFullRescan)
        #expect(dropped.changes == [.init(path: "/", recursive: true, dropped: true)])
    }

    @Test func calibrationCompletesSinglePassWithoutReplayAndNextScanCatchesUp() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        try f.write("tree/a/seed", bytes: 32)
        let first = try #require(try e.scanner.scan(path: root).session)
        var reads = 0
        e.scanner.readHistory = { _, watched, _ in
            reads += 1
            return FSEventsHistory.reduce([
                .init(path: watched[0], flags: 0x03), .init(path: watched[0], flags: 0x10)
            ], under: watched)
        }
        #expect(throws: MSMError.self) { try e.scanner.scan(path: root) }
        var late: String?
        let result = try e.scanner.scan(path: root) { item in
            if item.phase == "提交校准结果" {
                late = try? f.write("tree/a/late", bytes: 1_500_000)
            }
        }
        let path = try #require(late)
        let session = try #require(result.session)
        // 单遍水位线校准不再在收尾阶段重放事件或作废重扫，readHistory 保持为 1。
        #expect(reads == 1)
        #expect(result.mode == .full)
        #expect(try e.sessions.fileEntries(of: first.id)[path] == nil)
        #expect(try e.sessions.pendingCalibration(root: root) == nil)
        #expect(try e.sessions.sessions(root: root).count == 2)
        #expect(try e.store.db.scalarInt("SELECT count(*) FROM node WHERE parent IS NULL") == 1)

        // 校准期间写入的新文件在下次增量刷新中自动补齐。
        e.scanner.readHistory = { _, _, _ in
            .init(changes: [.init(path: f.path("tree/a"), recursive: false)], requiresFullRescan: false, eventCount: 1)
        }
        let caughtUp = try e.scanner.scan(path: root)
        let third = try #require(caughtUp.session)
        #expect(caughtUp.mode == .incremental)
        #expect(caughtUp.totalBytes == TreeScanner.measure(root)?.bytes)
        #expect(try e.sessions.fileEntries(of: third.id)[path] != nil)
        #expect(session.id != third.id)
    }

    @Test func cancelledCommitDuringCalibrationRetainsLastSnapshotAndResumes() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        try f.write("tree/a/seed", bytes: 32)
        let first = try #require(try e.scanner.scan(path: root).session)
        let cursor = try e.cache.roots().first
        try e.scanner.markPending(root: root, reason: "事件缺口")
        var cancel = false
        #expect(throws: ScanCancelled.self) {
            try e.scanner.scan(path: root, progress: { if $0.phase == "提交校准结果" { cancel = true } },
                               isCancelled: { cancel })
        }
        #expect(try e.cache.roots().first == cursor)
        #expect(try e.sessions.latest(root: root)?.id == first.id)
        #expect(try e.store.db.scalarInt("SELECT stage FROM scan_pending") != nil)
        let retried = try e.scanner.scan(path: root)
        #expect(retried.mode == .full)
        #expect(retried.totalBytes == TreeScanner.measure(root)?.bytes)
        #expect(try e.sessions.pendingCalibration(root: root) == nil)
    }

    @Test func forcedFullBypassesPendingReplayAndClearsStageAtomically() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        try f.write("tree/a/seed", bytes: 32)
        _ = try e.scanner.scan(path: root)
        let cursor = try e.cache.roots().first
        try e.scanner.markPending(root: root, reason: "事件缺口")
        var cancel = false
        #expect(throws: ScanCancelled.self) {
            try e.scanner.scan(path: root, progress: { if $0.phase == "分批校准" { cancel = true } },
                               isCancelled: { cancel })
        }
        let stage = try #require(try e.store.db.scalarInt("SELECT stage FROM scan_pending"))
        try f.write("tree/a/late", bytes: 1_500_000)
        e.scanner.readHistory = { _, _, _ in
            Issue.record("全量扫描不应依赖事件流")
            return nil
        }
        try e.store.db.execute("CREATE TRIGGER fail BEFORE INSERT ON snapshot_index BEGIN SELECT RAISE(ABORT,'failure'); END")
        #expect(throws: SQLiteError.self) { try e.scanner.scan(path: root, forceFull: true) }
        #expect(try e.cache.roots().first == cursor)
        #expect(try e.cache.node(id: stage) != nil)
        #expect(try e.store.db.scalarInt("SELECT stage FROM scan_pending") == stage)
        try e.store.db.execute("DROP TRIGGER fail")
        let result = try e.scanner.scan(path: root, forceFull: true)
        #expect(result.mode == .full)
        #expect(result.totalBytes == TreeScanner.measure(root)?.bytes)
        #expect(try e.sessions.pendingCalibration(root: root) == nil)
        #expect(try e.cache.node(id: stage) == nil)
        #expect(try e.sessions.sessions(root: root).count == 2)
    }

    @Test func versionsSurviveRebaseAndDeletion() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        let path = try f.write("tree/a/b/c/d/data", bytes: 2_000_000)
        let first = try #require(try e.scanner.scan(path: root).session)
        let old = try #require(try e.sessions.fileEntries(of: first.id)[path])
        #expect(old.depth == 5)
        #expect(old.files == 1)
        let same = try #require(try e.scanner.scan(path: root, forceFull: true).session)
        #expect(try e.store.db.scalarInt("SELECT count(*) FROM snapshot_version WHERE kind = 1") == 1)
        try f.append("tree/a/b/c/d/data", bytes: 2_000_000)
        let larger = try #require(try e.scanner.scan(path: root, forceFull: true).session)
        try FileManager.default.removeItem(atPath: path)
        let gone = try #require(try e.scanner.scan(path: root, forceFull: true).session)
        #expect(try e.sessions.fileEntries(of: gone.id).isEmpty)
        #expect(try e.sessions.fileEntries(of: first.id)[path] == old)
        #expect(try e.sessions.history(of: path).count == 3)
        try e.sessions.delete(sessionID: first.id)
        #expect(try e.sessions.fileEntries(of: same.id)[path] == old)
        try e.sessions.delete(sessionID: larger.id)
        #expect(try e.sessions.fileEntries(of: gone.id).isEmpty)
        try e.sessions.delete(sessionID: gone.id)
        let again = try #require(try e.scanner.scan(path: root, forceFull: true).session)
        #expect(try e.sessions.fileEntries(of: again.id).isEmpty)
        #expect(try e.sessions.fileEntries(of: same.id)[path] == old)
    }

    @Test func completeIndexOnlyInSelectedDirectory() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        let path = try f.write("tree/a/b/tiny", bytes: 40)
        try f.write("tree/ab/tiny", bytes: 20)
        let one = try #require(try e.scanner.scan(path: root).session)
        try e.updateConfig { $0.fullIndexPaths = [f.path("tree/a")] }
        let two = try #require(try e.scanner.scan(path: root).session)
        #expect(try e.sessions.fileEntries(of: one.id).isEmpty)
        #expect(try e.sessions.fileEntries(of: two.id).keys.sorted() == [path])
        #expect(try e.sessions.entries(of: two.id)[f.path("tree/a/b")] != nil)
        #expect(try e.sessions.coverage(of: two.id)?.fullIndexPaths == [f.path("tree/a")])
        let sizes = try e.sessions.storageUsage()
        for name in ["目录与大文件缓存", "快照数据", "共享路径与索引", "清理记录"] {
            #expect((sizes[name] ?? 0) > 0)
        }
        let db = e.store.db
        let main = try #require(try db.scalarInt("SELECT page_size * page_count FROM pragma_page_size, pragma_page_count"))
        #expect(sizes.values.reduce(0, +) == main + (sizes["写入日志"] ?? 0))
    }

    @Test func droppedRootKeepsOldDataUntilCalibrationCommitsAndResumesBatches() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        try f.write("tree/a/file", bytes: 20)
        try f.write("tree/b/file", bytes: 20)
        let original = try e.scanner.scan(path: root)
        let cursor = try e.cache.roots().first
        try f.write("tree/a/changed", bytes: 1_500_000)
        e.scanner.readHistory = { _, _, _ in .init(changes: [], requiresFullRescan: true, eventCount: 1) }
        #expect(throws: MSMError.self) { try e.scanner.scan(path: root) }
        #expect(try e.sessions.pendingCalibration(root: root) != nil)
        #expect(try e.cache.roots().first == cursor)
        #expect(try e.sessions.latest(root: root)?.id == original.session?.id)
        var cancel = false
        #expect(throws: ScanCancelled.self) {
            try e.scanner.scan(path: root, progress: { if $0.phase == "分批校准" && $0.step == 2 { cancel = true } },
                               isCancelled: { cancel })
        }
        #expect(try e.cache.node(path: root)?.totalBytes == original.totalBytes)
        let late = try f.write("tree/a/late", bytes: 1_300_000)
        let resumed = try f.engine()
        var batches = 0
        let result = try resumed.scanner.scan(path: root) { if $0.phase == "分批校准" { batches += 1 } }
        #expect(batches == 1)
        #expect(result.mode == .full)
        #expect(try resumed.sessions.pendingCalibration(root: root) == nil)
        #expect(try resumed.sessions.sessions(root: root).count == 2)

        // 已完成的分批树之后新增的改动在下次增量刷新被补齐。
        resumed.scanner.readHistory = { _, _, _ in
            .init(changes: [.init(path: f.path("tree/a"), recursive: false)], requiresFullRescan: false, eventCount: 1)
        }
        let caughtUp = try resumed.scanner.scan(path: root)
        let session = try #require(caughtUp.session)
        #expect(caughtUp.totalBytes == TreeScanner.measure(root)?.bytes)
        #expect(try resumed.sessions.fileEntries(of: session.id)[late] != nil)
    }

    @Test func failedSnapshotRollsBackCursorAndCache() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        try f.write("tree/a/file", bytes: 20)
        let original = try e.scanner.scan(path: root)
        let cursor = try e.cache.roots().first
        try f.write("tree/a/changed", bytes: 1_500_000)
        e.scanner.readHistory = { _, _, _ in
            .init(changes: [.init(path: f.path("tree/a"), recursive: true, dropped: true),
                            .init(path: f.path("tree/a/file"), recursive: false)], requiresFullRescan: false, eventCount: 2)
        }
        try e.store.db.execute("CREATE TRIGGER fail BEFORE INSERT ON snapshot_index BEGIN SELECT RAISE(ABORT,'failure'); END")
        #expect(throws: SQLiteError.self) { try e.scanner.scan(path: root) }
        #expect(try e.cache.roots().first == cursor)
        #expect(try e.cache.node(path: root)?.totalBytes == original.totalBytes)
        #expect(try e.sessions.sessions(root: root).count == 1)
        try e.store.db.execute("DROP TRIGGER fail")
        let retried = try e.scanner.scan(path: root)
        #expect(retried.changedDirectories == 1)
        #expect(retried.recursiveScans == 1)
        #expect(retried.totalBytes == TreeScanner.measure(root)?.bytes)
    }

    @Test func deferredWorkAdvancesCursorRecordsSnapshotAndBlocksAnotherWriter() throws {
        let f = try Fixture(), e = try f.engine(), other = try f.engine()
        let root = f.path("tree"), child = f.path("tree/a")
        try f.write("tree/a/seed", bytes: 32)
        _ = try e.scanner.scan(path: root)
        try e.cache.markSlowDirectory(child, entries: 60_000, seconds: 3)
        try f.write("tree/a/new", bytes: 1_200_000)
        var locked = false
        e.scanner.readHistory = { _, _, _ in
            do { _ = try other.scanner.scan(path: root) }
            catch { locked = error.localizedDescription.contains("已有扫描") }
            return .init(changes: [.init(path: child, recursive: false)], requiresFullRescan: false, eventCount: 1)
        }
        let delayed = try e.scanner.scan(path: root)
        #expect(locked)
        #expect(delayed.deferred == [child])
        // 慢目录冷却期延后不再阻断快照写入与全局游标推进，而是记入 slow_dir.pending 等待冷却结束后自动补刷。
        #expect(delayed.session != nil)
        #expect(try e.cache.pendingSlowDirectories().map(\.path) == [child])
        e.scanner.readHistory = { _, _, _ in .init(changes: [], requiresFullRescan: false, eventCount: 0) }
        try e.store.db.run("UPDATE slow_dir SET read_at = 0")
        let caughtUp = try e.scanner.scan(path: root)
        #expect(caughtUp.session != nil)
        #expect(caughtUp.totalBytes == TreeScanner.measure(root)?.bytes)
    }

    @Test func calibrationHandlesRemovedChildAndMountPointWithoutLooping() throws {
        let f = try Fixture()
        try f.write("root/keep/a.bin", bytes: 40_000)
        try f.write("root/vanish/b.bin", bytes: 20_000)
        try f.write("root/fake_mount/c.bin", bytes: 10_000)
        let e = try f.engine()
        let root = f.path("root")
        let first = try e.scanner.scan(path: root)
        #expect(first.session != nil)

        // 触发待校准
        e.scanner.readHistory = { _, _, _ in .init(changes: [], requiresFullRescan: true, eventCount: 1) }
        #expect(throws: Error.self) { try e.scanner.scan(path: root) }
        #expect(try e.sessions.pendingCalibration(root: root) != nil)

        // 中途取消后：把一个待校准的一级目录删掉，把另一个在数据库中模拟成已暂存但随后变成文件，继续校准应成功而非死循环。
        var cancelledOnce = false
        e.scanner.readHistory = { _, _, _ in .init(changes: [], requiresFullRescan: false, eventCount: 0) }
        #expect(throws: ScanCancelled.self) {
            try e.scanner.scan(path: root, progress: { p in
                if p.phase == "分批校准" && p.step >= 1 { cancelledOnce = true }
            }, isCancelled: { cancelledOnce })
        }
        try FileManager.default.removeItem(atPath: f.path("root/vanish"))
        try FileManager.default.removeItem(atPath: f.path("root/fake_mount"))
        try f.write("root/fake_mount", bytes: 128)

        let finished = try e.scanner.scan(path: root)
        #expect(finished.session != nil)
        #expect(try e.sessions.pendingCalibration(root: root) == nil)
        #expect(finished.reason.contains("分批全量校准"))
    }

    @Test func incrementalRereadSkipsPermissionDeniedDirectoryAndKeepsSize() throws {
        let f = try Fixture()
        try f.write("root/locked/data.bin", bytes: 100_000)
        try f.write("root/other/file.bin", bytes: 50_000)
        let e = try f.engine()
        let root = f.path("root")
        let locked = f.path("root/locked")
        let other = f.path("root/other")

        let first = try e.scanner.scan(path: root)
        #expect(first.session != nil)
        let originalLockedBytes = try #require(try e.cache.node(path: locked)?.totalBytes)
        #expect(originalLockedBytes > 0)

        // 模拟类似 /Library/Caches/com.apple.iconservices.store 的 EACCES(13) 无权限目录
        #expect(chmod(locked, 0o000) == 0)
        defer { _ = chmod(locked, 0o755) }
        try f.write("root/other/added.bin", bytes: 200_000)

        e.scanner.readHistory = { _, _, _ in
            .init(changes: [
                .init(path: locked, recursive: false),
                .init(path: other, recursive: false)
            ], requiresFullRescan: false, eventCount: 2)
        }
        let second = try e.scanner.scan(path: root)
        #expect(second.session != nil)
        let lockedAfter = try #require(try e.cache.node(path: locked))
        #expect(lockedAfter.nodeFlags.contains(.denied))
        #expect(lockedAfter.totalBytes == originalLockedBytes)
        let otherAfter = try #require(try e.cache.node(path: other))
        #expect(otherAfter.totalBytes >= 250_000)

        // 权限恢复后再次增量重读应自动清除 denied 标记
        #expect(chmod(locked, 0o755) == 0)
        let third = try e.scanner.scan(path: root)
        #expect(third.session != nil)
        #expect(try e.cache.node(path: locked)?.nodeFlags.contains(.denied) == false)
    }
}
