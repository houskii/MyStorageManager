import Foundation
@testable import MSMCore
import Testing

@Suite(.serialized) struct CleanupFolderTests {
    @Test func agedCandidatesGroupByParentAndAllowWhole() throws {
        let fixture = try Fixture()
        for version in ["7.6.3", "8.4", "8.9"] {
            try fixture.write("daemon/\(version)/daemon.log", bytes: 200_000)
        }
        let engine = try fixture.engine()
        let daemon = fixture.path("daemon")
        _ = try engine.scanner.scan(path: fixture.root)
        let rule = CleanupRule(
            id: "test.daemon", title: "daemon 日志", ecosystem: "test", category: .logs, risk: .safe,
            summary: "", recovery: "下次构建重新生成日志",
            target: .aged(AgedTarget(parents: [daemon], olderThanDays: 0))
        )
        let folders = engine.rules.folders(from: [engine.rules.evaluate(rule)])
        #expect(folders.count == 1)
        let folder = try #require(folders.first)
        #expect(folder.path == daemon)
        #expect(folder.partialPaths.count == 3)
        #expect(folder.partialBytes > 0)
        #expect(folder.wholeBytes >= folder.partialBytes)
        #expect(folder.allowWhole)
        #expect(folder.note == "下次构建重新生成日志")
    }

    @Test func versionedCandidatesNeverAllowWhole() throws {
        let fixture = try Fixture()
        for version in ["1.0", "1.1", "1.2"] {
            try fixture.write("versions/sdk-\(version)/lib.bin", bytes: 100_000)
        }
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        let rule = CleanupRule(
            id: "test.sdk", title: "SDK", ecosystem: "test", category: .toolchain, risk: .safe,
            summary: "", recovery: "",
            target: .versioned(VersionedTarget(
                parents: [fixture.path("versions")],
                pattern: #"^sdk-(?<version>[0-9.]+)$"#,
                policy: VersionPolicy()
            ))
        )
        let folders = engine.rules.folders(from: [engine.rules.evaluate(rule)])
        #expect(folders.count == 1)
        #expect(folders.first?.allowWhole == false)
        #expect(folders.first?.partialPaths.count == 3)
    }

    @Test func pathsRuleMakesOneFolderPerCandidate() throws {
        let fixture = try Fixture()
        try fixture.write("caches/a/blob.bin", bytes: 40_000)
        try fixture.write("caches/b/blob.bin", bytes: 50_000)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        let rule = CleanupRule(
            id: "test.paths", title: "下载缓存", ecosystem: "test", category: .cache, risk: .safe,
            summary: "", recovery: "",
            target: .paths([fixture.path("caches/a"), fixture.path("caches/b")])
        )
        let folders = engine.rules.folders(from: [engine.rules.evaluate(rule)])
        #expect(folders.count == 2)
        #expect(folders.allSatisfy { $0.partialPaths.isEmpty && $0.allowWhole })
        #expect(Set(folders.map(\.path)) == [fixture.path("caches/a"), fixture.path("caches/b")])
    }

    @Test func protectedAgedParentDoesNotAllowWhole() throws {
        let fixture = try Fixture()
        try fixture.write("daemon/7.6.3/a.log", bytes: 10_000)
        let engine = try fixture.engine()
        let daemon = fixture.path("daemon")
        try engine.updateConfig { $0.protectedPaths = [daemon] }
        _ = try engine.scanner.scan(path: fixture.root)
        let rule = CleanupRule(
            id: "test.daemon", title: "daemon", ecosystem: "test", category: .logs, risk: .safe,
            summary: "", recovery: "",
            target: .aged(AgedTarget(parents: [daemon], olderThanDays: 0))
        )
        // 直接构造一个“候选可删”的评估：evaluate 会把受保护父目录下的候选全部标为保留。
        let evaluation = RuleEvaluation(rule: rule, candidates: [
            RuleCandidate(
                path: daemon + "/7.6.3", name: "7.6.3", bytes: 10_000, lastUsed: 0,
                family: nil, version: nil, decision: .remove, reasons: [], referencedBy: [], sizeFromCache: true
            )
        ])
        let folders = engine.rules.folders(from: [evaluation])
        #expect(folders.first?.allowWhole == false)
    }

    @Test func planUsesOneItemPerFolder() throws {
        let fixture = try Fixture()
        for version in ["7.6.3", "8.4"] {
            try fixture.write("daemon/\(version)/a.log", bytes: 10_000)
        }
        let engine = try fixture.engine()
        let daemon = fixture.path("daemon")
        _ = try engine.scanner.scan(path: fixture.root)
        let rule = CleanupRule(
            id: "test.daemon", title: "daemon", ecosystem: "test", category: .logs, risk: .safe,
            summary: "", recovery: "", target: .aged(AgedTarget(parents: [daemon], olderThanDays: 0))
        )
        let folder = try #require(engine.rules.folders(from: [engine.rules.evaluate(rule)]).first)
        let whole = engine.rules.plan(folders: [(folder, true)], title: "清理")
        #expect(whole.items.count == 1)
        #expect(whole.items.first?.action.kind == "path")
        let partial = engine.rules.plan(folders: [(folder, false)], title: "清理")
        #expect(partial.items.count == 1)
        #expect(partial.items.first?.action.kind == "path-group")
        #expect(partial.items.first?.action.primaryPath == daemon)
    }
}

@Suite(.serialized) struct RemoveChildrenTests {
    @Test func removesOnlyListedChildrenAndWritesOneRecord() throws {
        let fixture = try Fixture()
        try fixture.write("folder/old-1/file.bin", bytes: 10_000)
        try fixture.write("folder/old-2/sub/file.bin", bytes: 20_000)
        try fixture.write("folder/keep/file.bin", bytes: 30_000)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        let parent = fixture.path("folder")
        let plan = CleanupPlan(title: "只清旧的", items: [PlanItem(
            id: "group", title: "folder", ruleID: nil,
            action: .removeChildren(parent: parent, children: [fixture.path("folder/old-1"), fixture.path("folder/old-2")]),
            estimatedBytes: 30_000, risk: .safe, reason: "测试", alwaysDelete: false
        )])
        let progress = Locked<[CleanupProgress]>([])
        let result = try engine.cleaner.execute(plan, mode: .delete) { item in progress.withValue { $0.append(item) } }

        #expect(result.items.count == 1)
        let record = try #require(result.items.first)
        #expect(record.path == parent)
        #expect(record.kind == "path-group")
        #expect(record.status == .succeeded)
        #expect(record.bytesBefore > 0)
        #expect(record.bytesAfter == 0)
        #expect(record.message?.contains("删除 2 项") == true)
        #expect(!FileStat.exists(fixture.path("folder/old-1")))
        #expect(!FileStat.exists(fixture.path("folder/old-2")))
        #expect(FileStat.exists(fixture.path("folder/keep/file.bin")))

        let last = try #require(progress.withValue { $0.last { $0.filesTotal > 0 } })
        // old-1：1 个文件 + old-1 本身；old-2：1 个文件 + sub + old-2 本身。
        #expect(last.filesTotal == 2 + 3)
        #expect(last.filesDone <= last.filesTotal)
        #expect(last.bytesTotal == 30_000)
        #expect(last.bytesDone <= last.bytesTotal)
    }
}

@Suite(.serialized) struct CleanupCacheUpdateTests {
    @Test func deletedFoldersAndFilesUpdateCacheWithoutScanning() throws {
        let fixture = try Fixture()
        try fixture.write("tree/old/big.bin", bytes: 2_000_000)
        try fixture.write("tree/old/small.txt", bytes: 10_000)
        try fixture.write("tree/dir/sub/blob.bin", bytes: 300_000)
        try fixture.write("tree/big.bin", bytes: 1_500_000)
        try fixture.write("tree/small.txt", bytes: 1_000)
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        _ = try engine.scanner.scan(path: tree)
        let bigParent = try #require(try engine.cache.nodeID(for: tree))
        #expect(try engine.cache.bigFiles(of: bigParent).contains { $0.name == "big.bin" })

        let plan = CleanupPlan(title: "删文件和目录", items: [
            PlanItem(id: "dir", title: "dir", ruleID: nil, action: .removePath(fixture.path("tree/dir")), estimatedBytes: 0, risk: .safe, reason: "", alwaysDelete: false),
            PlanItem(id: "big", title: "big.bin", ruleID: nil, action: .removePath(fixture.path("tree/big.bin")), estimatedBytes: 0, risk: .safe, reason: "", alwaysDelete: false),
            PlanItem(id: "small", title: "small.txt", ruleID: nil, action: .removePath(fixture.path("tree/small.txt")), estimatedBytes: 0, risk: .safe, reason: "", alwaysDelete: false)
        ])
        let progress = Locked<[CleanupProgress]>([])
        let result = try engine.cleaner.execute(plan, mode: .delete) { item in progress.withValue { $0.append(item) } }

        #expect(result.run.succeeded == 3)
        #expect(result.rescannedPaths.isEmpty)
        #expect(!progress.withValue { $0.contains { $0.phase.contains("扫描") } })
        #expect(try engine.cache.node(path: fixture.path("tree/dir")) == nil)
        #expect(try !engine.cache.bigFiles(of: bigParent).contains { $0.name == "big.bin" })
        #expect(try engine.cache.node(path: tree)?.totalBytes == TreeScanner.measure(tree)?.bytes)
        #expect(result.sessionAfter != nil)
    }

    @Test func leftoverPathIsRescannedAndCacheStillMatches() throws {
        let fixture = try Fixture()
        try fixture.write("tree/locked/victim/a.bin", bytes: 50_000)
        try fixture.write("tree/locked/victim/b.bin", bytes: 50_000)
        try fixture.write("tree/normal/a.bin", bytes: 20_000)
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        _ = try engine.scanner.scan(path: tree)
        let lockedParent = fixture.path("tree/locked")
        chmod(lockedParent, 0o555)
        defer { chmod(lockedParent, 0o755) }

        let plan = CleanupPlan(title: "没删干净", items: [
            PlanItem(id: "victim", title: "victim", ruleID: nil, action: .removePath(fixture.path("tree/locked/victim")), estimatedBytes: 0, risk: .safe, reason: "", alwaysDelete: false),
            PlanItem(id: "normal", title: "normal", ruleID: nil, action: .removePath(fixture.path("tree/normal")), estimatedBytes: 0, risk: .safe, reason: "", alwaysDelete: false)
        ])
        let progress = Locked<[CleanupProgress]>([])
        let result = try engine.cleaner.execute(plan, mode: .delete) { item in progress.withValue { $0.append(item) } }
        #expect(FileStat.exists(fixture.path("tree/locked/victim")))
        #expect(result.rescannedPaths == [fixture.path("tree/locked/victim")])
        #expect(!progress.withValue { $0.contains { $0.phase.contains("扫描") } })
        #expect(try engine.cache.node(path: tree)?.totalBytes == TreeScanner.measure(tree)?.bytes)
    }
}

@Suite(.serialized) struct GitEntryStatusTests {
    @Test func entryStatusesMapDirectChildren() throws {
        let fixture = try Fixture()
        let repo = fixture.path("repo")
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try fixture.git(["init", "-b", "main"], in: repo)
        try fixture.git(["config", "user.name", "msm-test"], in: repo)
        try fixture.git(["config", "user.email", "msm-test@example.com"], in: repo)
        try fixture.write("repo/.gitignore", bytes: 0, content: "build/\n")
        try fixture.write("repo/clean.txt", bytes: 0, content: "clean\n")
        try fixture.write("repo/src/modified.txt", bytes: 0, content: "one\n")
        try fixture.write("repo/docs/readme.txt", bytes: 0, content: "docs\n")
        try fixture.git(["add", "."], in: repo)
        try fixture.git(["commit", "-m", "init"], in: repo)
        try fixture.write("repo/src/modified.txt", bytes: 0, content: "two\n")
        try fixture.write("repo/notes/untracked.txt", bytes: 0, content: "new\n")
        try fixture.write("repo/build/out.bin", bytes: 1_000)

        let engine = try fixture.engine()
        let statuses = engine.git.entryStatuses(in: repo, repoRoot: repo)
        #expect(statuses["src"]?.state == .modified)
        #expect(statuses["src"]?.count == 1)
        #expect(statuses["notes"]?.state == .untracked)
        #expect(statuses["build"]?.state == .ignored)
        #expect(statuses[".git"]?.state == .repoData)
        #expect(statuses["clean.txt"] == nil)
        #expect(statuses["docs"] == nil)

        let nested = engine.git.entryStatuses(in: repo + "/src", repoRoot: repo)
        #expect(nested["modified.txt"]?.state == .modified)
        #expect(nested["notes"] == nil)

        let source = try #require(engine.git.ignoreSource(path: repo + "/build", repoRoot: repo))
        #expect(source == ".gitignore 第 1 行 build/")
    }
}
