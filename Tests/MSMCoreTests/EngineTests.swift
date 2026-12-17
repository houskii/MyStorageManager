import Foundation
@testable import MSMCore
import Testing

@Suite(.serialized) struct ScanTests {
    @Test func fullScanMatchesDu() throws {
        let fixture = try Fixture()
        try fixture.write("tree/a/b/big.bin", bytes: 3_000_000)
        try fixture.write("tree/c/small.txt", bytes: 5_000)
        let engine = try fixture.engine()
        let outcome = try engine.scanner.scan(path: fixture.path("tree"))
        #expect(outcome.mode == .full)
        let du = Shell.run("du", ["-sk", fixture.path("tree")]).output.split(separator: "\t").first.flatMap { Int64($0) }
        #expect(outcome.totalBytes == (du ?? -1) * 1024)
        #expect(try engine.cache.bigFiles(of: engine.cache.nodeID(for: fixture.path("tree/a/b"))!).first?.name == "big.bin")
    }

    @Test func incrementalScanMatchesFreshMeasurement() throws {
        let fixture = try Fixture()
        try fixture.write("tree/a/b/big.bin", bytes: 3_000_000)
        try fixture.write("tree/c/small.txt", bytes: 5_000)
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        _ = try engine.scanner.scan(path: tree)

        try fixture.write("tree/d/e/new.bin", bytes: 2_000_000)
        try fixture.append("tree/c/small.txt", bytes: 4_000_000)
        try FileManager.default.removeItem(atPath: fixture.path("tree/a/b"))
        Thread.sleep(forTimeInterval: 2)

        let outcome = try engine.scanner.scan(path: tree)
        #expect(outcome.mode == .incremental)
        let cached = try #require(try engine.cache.node(path: tree))
        #expect(cached.totalBytes == TreeScanner.measure(tree)?.bytes)
        #expect(try engine.cache.node(path: fixture.path("tree/a/b")) == nil)
        #expect(try engine.cache.node(path: fixture.path("tree/d/e")) != nil)

        // 两次快照之间的归因：d 是新增，c 增长。
        let report = try engine.reports.report(root: tree)
        #expect(report.from != nil)
        #expect(report.scannedDelta > 0)
    }

    /// 增量刷新要汇报“第几个 / 共几个”和当前目录，不能只停在读取变更记录那一步。
    @Test func incrementalScanReportsStepProgress() throws {
        let fixture = try Fixture()
        for index in 0..<6 { try fixture.write("tree/d\(index)/f.bin", bytes: 10_000) }
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        _ = try engine.scanner.scan(path: tree)
        for index in 0..<6 { try fixture.write("tree/d\(index)/g.bin", bytes: 20_000) }
        Thread.sleep(forTimeInterval: 2)

        let reports = Locked<[ScanProgress]>([])
        let outcome = try engine.scanner.scan(path: tree) { item in reports.withValue { $0.append(item) } }
        #expect(outcome.mode == .incremental)
        let all = reports.withValue { $0 }
        #expect(all.contains { $0.phase.hasPrefix("读取上次扫描以来的变更记录") })
        #expect(all.contains { $0.steps > 0 && $0.step > 0 && $0.current != nil })
        #expect(all.contains { $0.phase == "生成快照" })
        #expect(!all.contains { $0.phase.contains("FSEvents") })
    }

    @Test func subtreeScanReusesContainingRoot() throws {
        let fixture = try Fixture()
        try fixture.write("tree/x/y/file.bin", bytes: 1_500_000)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.path("tree"))
        let outcome = try engine.scanner.scan(path: fixture.path("tree/x"))
        #expect(outcome.mode == .incremental)
        #expect(try engine.cache.roots().count == 1)
    }
}

@Suite(.serialized) struct RuleTests {
    private func makeKonan(_ fixture: Fixture) throws -> CleanupRule {
        for version in ["2.1.21-eap-10035", "2.1.21-eap-10072", "2.1.21-eap-10108", "2.0.255-bytekmp.beta.6"] {
            try fixture.write("konan/kotlin-native-prebuilt-macos-aarch64-\(version)/bin/konanc", bytes: 200_000)
        }
        try fixture.write("konan/kotlin-native-prebuilt-macos-aarch64-2.1.21-eap-10072/._AppleDouble", bytes: 10)
        try fixture.write("repo/.git/HEAD", bytes: 0, content: "ref: refs/heads/main\n")
        try fixture.write("repo/gradle.properties", bytes: 0, content: "meta.kotlin.native.version = 2.1.21-eap-10035\n")
        return CleanupRule(
            id: "test.konan", title: "konan", ecosystem: "test", category: .toolchain, risk: .safe, summary: "", recovery: "",
            target: .versioned(VersionedTarget(
                parents: [fixture.path("konan")],
                pattern: #"^kotlin-native-prebuilt-(?<family>[a-z]+-[a-z0-9_]+)-(?<version>.+)$"#,
                policy: VersionPolicy(keepLatest: 1, keepReferenced: true),
                referenceFiles: ["gradle.properties"]
            ))
        )
    }

    @Test func versionRetentionKeepsLatestAndReferenced() throws {
        let fixture = try Fixture()
        let rule = try makeKonan(fixture)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        let evaluation = engine.rules.evaluate(rule)
        let decisions = Dictionary(uniqueKeysWithValues: evaluation.candidates.map { ($0.version ?? "", $0.decision) })
        #expect(decisions["2.1.21-eap-10108"] == .keep)
        #expect(decisions["2.1.21-eap-10035"] == .keep)
        #expect(decisions["2.1.21-eap-10072"] == .remove)
        #expect(decisions["2.0.255-bytekmp.beta.6"] == .remove)
        let referenced = evaluation.candidates.first { $0.version == "2.1.21-eap-10035" }
        #expect(referenced?.referencedBy == [fixture.path("repo")])
    }

    @Test func withoutKnownRepositoriesReferencedVersionsAreKept() throws {
        let fixture = try Fixture()
        let rule = try makeKonan(fixture)
        let engine = try fixture.engine()
        // 没扫描过任何仓库：无法判断引用，全部保留，宁可少清。
        let evaluation = engine.rules.evaluate(rule)
        #expect(evaluation.removable.isEmpty)
    }

    @Test func cleanupRecordsBeforeAndAfter() throws {
        let fixture = try Fixture()
        let rule = try makeKonan(fixture)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        let plan = engine.rules.plan(from: [engine.rules.evaluate(rule)])
        #expect(plan.items.count == 2)
        let result = try engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.run.succeeded == 2)
        #expect(result.items.allSatisfy { $0.bytesBefore > 0 && $0.bytesAfter == 0 })
        #expect(!FileManager.default.fileExists(atPath: fixture.path("konan/kotlin-native-prebuilt-macos-aarch64-2.1.21-eap-10072")))
        #expect(FileManager.default.fileExists(atPath: result.manifestPath))
        let hits = try engine.cleanups.history(for: fixture.path("konan"))
        #expect(hits.count == 2)
        #expect(hits.allSatisfy { $0.relation == .inside })
        // 缓存同步扣除了被删目录。
        #expect(try engine.cache.node(path: fixture.path("konan/kotlin-native-prebuilt-macos-aarch64-2.1.21-eap-10072")) == nil)
    }

    @Test func protectedPathRules() throws {
        let protected = ProtectedPaths(config: AppConfig())
        #expect(protected.protectingPath(for: "~/Library") != nil)
        #expect(protected.protectingPath(for: "~/.ssh/id_ed25519") != nil)
        #expect(protected.protectingPath(for: "/usr/bin") != nil)
        #expect(protected.protectingPath(for: "~/Library/Caches/Homebrew") == nil)
    }

    @Test func cleanupSkipsProtectedAndGitPaths() throws {
        let fixture = try Fixture()
        try fixture.write("proj/.git/HEAD", bytes: 0, content: "ref: refs/heads/main\n")
        try fixture.write("proj/src/main.c", bytes: 100)
        try fixture.write("keep/data.bin", bytes: 100)
        try fixture.write("gone/data.bin", bytes: 100)
        let engine = try fixture.engine()
        try engine.updateConfig { $0.protectedPaths = [fixture.path("keep")] }
        _ = try engine.scanner.scan(path: fixture.root)
        let plan = CleanupPlan(title: "t", items: ["proj", "keep/data.bin", "gone"].map { relative in
            PlanItem(id: relative, title: relative, ruleID: nil, action: .removePath(fixture.path(relative)), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)
        })
        let result = try engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.run.skipped == 2)
        #expect(result.run.succeeded == 1)
        #expect(FileManager.default.fileExists(atPath: fixture.path("proj/src/main.c")))
        #expect(FileManager.default.fileExists(atPath: fixture.path("keep/data.bin")))
        #expect(!FileManager.default.fileExists(atPath: fixture.path("gone")))
    }
}

@Suite(.serialized) struct HistoryTests {
    @Test func regrowthAfterCleanupIsReported() throws {
        let fixture = try Fixture()
        try fixture.write("cache/pkg-a/blob.bin", bytes: 2_000_000)
        try fixture.write("cache/pkg-b/blob.bin", bytes: 2_000_000)
        let engine = try fixture.engine()
        try engine.updateConfig { $0.reportMinDeltaBytes = 500_000 }
        _ = try engine.scanner.scan(path: fixture.root)

        let plan = CleanupPlan(title: "clean", items: [PlanItem(id: "c", title: "cache", ruleID: nil, action: .removePath(fixture.path("cache")), estimatedBytes: 0, risk: .safe, reason: "", alwaysDelete: false)])
        let cleaned = try engine.cleaner.execute(plan, mode: .delete)
        #expect(cleaned.run.removedBytes >= 4_000_000)
        #expect(cleaned.run.sessionBefore != nil)
        #expect(cleaned.sessionAfter != nil)
        #expect(cleaned.run.sessionAfter == cleaned.sessionAfter?.id)
        // 清理后快照来自缓存：被删目录不在快照里，根的大小已经扣掉。
        let after = try engine.sessions.entries(of: cleaned.sessionAfter!.id)
        #expect(after[fixture.path("cache")] == nil)

        Thread.sleep(forTimeInterval: 1.1)
        try fixture.write("cache/pkg-c/blob.bin", bytes: 3_000_000)
        Thread.sleep(forTimeInterval: 2)
        _ = try engine.scanner.scan(path: fixture.root)

        let report = try engine.reports.report(root: fixture.root)
        let entry = try #require(report.regrowth.first { $0.path == fixture.path("cache") } ?? nil, "缺少回涨记录")
        #expect(entry.timesCleaned == 1)
        #expect(entry.survivedBytes == 0)
        let finding = try #require(report.growth.first { $0.path.hasPrefix(fixture.path("cache")) })
        #expect(finding.history.contains { $0.relation == .same || $0.relation == .contains })
        #expect(report.suggestions.contains { $0.kind == .regrowth })
    }
}

@Suite(.serialized) struct SnapshotRetentionTests {
    @Test func pruneKeepsRecentAndOnePerDay() throws {
        let fixture = try Fixture()
        try fixture.write("tree/a.bin", bytes: 1_000)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.path("tree"))
        let db = engine.store.db
        let now = Date()
        // 伪造 20 天前同一天的 3 份快照、1 份 3 天前的快照。
        for (offset, hour) in [(20, 9), (20, 12), (20, 18), (3, 10)] {
            let time = now.addingTimeInterval(-Double(offset) * 86_400).timeIntervalSince1970 + Double(hour)
            try db.run("INSERT INTO session(root, started_at, finished_at, mode) VALUES(?, ?, ?, 'full')", [fixture.path("tree"), time, time])
        }
        let removed = try engine.sessions.prune(now: now)
        #expect(removed == 2)
        #expect(try engine.sessions.sessions(root: fixture.path("tree")).count == 3)
    }
}
