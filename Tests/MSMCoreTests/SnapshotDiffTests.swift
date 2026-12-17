import Foundation
import Testing
@testable import MSMCore

@Suite struct SnapshotDiffTests {
    private func entry(_ path: String, _ bytes: Int64, skipped: Bool = false) -> SnapshotEntry {
        SnapshotEntry(path: path, depth: path.split(separator: "/").count, bytes: bytes, files: 0, skipped: skipped)
    }

    private func map(_ entries: [SnapshotEntry]) -> [String: SnapshotEntry] {
        Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
    }

    @Test func skippedDirectoryIsExcludedFromParentRealChange() throws {
        let before = map([
            entry("/", 1_000), entry("/a", 1_000), entry("/a/keep", 600),
            entry("/a/secret", 400, skipped: true)
        ])
        let after = map([
            entry("/", 900), entry("/a", 900), entry("/a/keep", 600),
            entry("/a/new", 300), entry("/a/secret", 0, skipped: true)
        ])
        let diff = SnapshotDiff(before: before, after: after, root: "/", threshold: 100)

        let parent = try #require(diff.node("/a"))
        #expect(parent.real == 300)
        #expect(parent.hidden == 400)
        #expect(diff.percent(for: parent) == "+50%")
        let skipped = try #require(diff.node("/a/secret"))
        #expect(skipped.real == nil)
        #expect(skipped.status == .skipped)
        #expect(diff.summary().skippedBytes == 400)
        #expect(diff.summary().skippedCount == 1)
    }

    @Test func skippedBeforeAndReadableAfterIsStillNotAChange() throws {
        let before = map([
            entry("/", 1_000), entry("/a", 1_000), entry("/a/secret", 400, skipped: true)
        ])
        let after = map([
            entry("/", 1_000), entry("/a", 1_000), entry("/a/secret", 400)
        ])
        let diff = SnapshotDiff(before: before, after: after, root: "/", threshold: 100)

        let parent = try #require(diff.node("/a"))
        #expect(parent.real == 0)
        #expect(parent.hidden == 400)
        #expect(diff.summary().grewCount == 0)
        #expect(diff.summary().shrankCount == 0)
    }

    @Test func addedAndRemovedUseHundredPercent() throws {
        let added = SnapshotDiff(
            before: map([entry("/", 0)]),
            after: map([entry("/", 500), entry("/new", 500)]),
            root: "/", threshold: 100
        )
        let new = try #require(added.node("/new"))
        #expect(new.status == .added)
        #expect(added.percent(for: new) == "+100%")

        let removed = SnapshotDiff(
            before: map([entry("/", 500), entry("/gone", 500)]),
            after: map([entry("/", 0)]),
            root: "/", threshold: 100
        )
        let gone = try #require(removed.node("/gone"))
        #expect(gone.status == .removed)
        #expect(removed.percent(for: gone) == "−100%")
    }

    @Test func sourcesDoNotCountParentAndChildTwice() throws {
        let before = map([entry("/", 0), entry("/a", 0), entry("/a/b", 0)])
        let after = map([entry("/", 1_000), entry("/a", 1_000), entry("/a/b", 1_000)])
        let diff = SnapshotDiff(before: before, after: after, root: "/", threshold: 100)
        let sources = diff.sources()
        #expect(sources.map(\.path) == ["/a/b"])
        let summary = diff.summary()
        #expect(summary.grewBytes == 1_000)
        #expect(summary.grewCount == 1)
    }

    /// 真实磁盘上父子都是几百 GB 的变化：判断同方向时不能把两个字节数相乘（会溢出崩溃）。
    @Test func sourcesHandleTerabyteScaleChanges() {
        let before = map([entry("/", 900_000_000_000), entry("/Users", 600_000_000_000), entry("/Users/me", 600_000_000_000)])
        let after = map([entry("/", 400_000_000_000), entry("/Users", 100_000_000_000), entry("/Users/me", 100_000_000_000)])
        let diff = SnapshotDiff(before: before, after: after, root: "/", threshold: 100_000_000)

        #expect(diff.sources().map(\.path) == ["/Users/me"])
        #expect(diff.summary().shrankBytes == -500_000_000_000)
    }

    @Test func recordWritesZeroSizedSkippedNode() throws {
        let fixture = try Fixture()
        try fixture.write("tree/keep/blob.bin", bytes: 2_000_000)
        try fixture.write("tree/secret/blob.bin", bytes: 2_000_000)
        let engine = try fixture.engine()
        try engine.updateConfig { $0.skipPaths = [fixture.path("tree/secret")] }
        let outcome = try engine.scanner.scan(path: fixture.path("tree"))
        let session = try #require(outcome.session)
        let entries = try engine.sessions.entries(of: session.id)
        let skipped = try #require(entries[fixture.path("tree/secret")])
        #expect(skipped.skipped)
        #expect(skipped.bytes == 0)
    }

    @Test func recordWritesSkippedNodeBelowSnapshotThreshold() throws {
        let fixture = try Fixture()
        try fixture.write("tree/small/tiny.bin", bytes: 1_000)
        try fixture.write("tree/small/secret/blob.bin", bytes: 2_000_000)
        let engine = try fixture.engine()
        try engine.updateConfig { $0.skipPaths = [fixture.path("tree/small/secret")] }
        let outcome = try engine.scanner.scan(path: fixture.path("tree"))
        let session = try #require(outcome.session)
        let entries = try engine.sessions.entries(of: session.id)
        #expect(entries[fixture.path("tree/small")] == nil)
        #expect(entries[fixture.path("tree/small/secret")]?.skipped == true)
    }

    @Test func migrationBackfillsSkippedEntriesForLatestSessionOnly() throws {
        let fixture = try Fixture()
        try fixture.write("tree/keep/blob.bin", bytes: 2_000_000)
        try fixture.write("tree/secret/blob.bin", bytes: 2_000_000)
        var engine: Engine? = try fixture.engine()
        try engine!.updateConfig { $0.skipPaths = [fixture.path("tree/secret")] }
        let first = try #require(try engine!.scanner.scan(path: fixture.path("tree")).session)
        Thread.sleep(forTimeInterval: 1.1)
        let second = try #require(try engine!.scanner.scan(path: fixture.path("tree")).session)

        // 模拟旧库：快照表还没有 flags 列。
        try engine!.store.db.execute("ALTER TABLE snapshot DROP COLUMN flags")
        engine = nil
        let migrated = try fixture.engine()
        let latestEntries = try migrated.sessions.entries(of: second.id)
        #expect(latestEntries[fixture.path("tree/secret")]?.skipped == true)
        let oldEntries = try migrated.sessions.entries(of: first.id)
        #expect(oldEntries[fixture.path("tree/secret")]?.skipped != true)
    }
}
