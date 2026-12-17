import Foundation
import Testing
@testable import MSMCore

@Suite struct QueryTests {
    private typealias Object = [String: Any]
    private func json(_ args: [String], _ engine: Engine) throws -> Object {
        let raw = try SnapshotCLI.run(args + ["--json"], engine: engine)
        return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object)
    }
    private func items(_ result: Object) throws -> [Object] { try #require(result["items"] as? [Object]) }

    // 用精确整数构造占比边界，不依赖 APFS 分配粒度，也不需要访问这些路径。
    private func seed(_ engine: Engine) throws {
        try engine.store.db.execute("""
        INSERT INTO session(id,root,started_at,finished_at,mode,volume_total,volume_free,total_bytes)
          VALUES (1,'/scope',0,100,'full',10000,8000,1000),(2,'/scope',100,200,'full',10000,7700,1100);
        INSERT INTO spath(id,path) VALUES
          (1,'/scope'),(2,'/scope/b'),(3,'/scope/a'),(4,'/scope/tiny'),(5,'/scope/b/sub'),
          (6,'/scope/b/sub/new'),(7,'/scope/missing'),(8,'/scope/b/gone');
        INSERT INTO snapshot_index VALUES
          (1,1,20,10,'["/scope/b"]','vol'),(2,1,20,10,'["/scope/b"]','vol');
        INSERT INTO snapshot_version(root,path,first,stop,kind,depth,bytes,files) VALUES
          (1,1,1,2,0,0,1000,4),(1,1,2,NULL,0,0,1100,4),
          (1,2,1,2,0,1,400,2),(1,2,2,NULL,0,1,600,2),
          (1,3,1,2,1,1,400,1),(1,3,2,NULL,1,1,300,1),
          (1,4,1,NULL,1,1,10,1),(1,5,1,2,0,2,150,1),(1,5,2,NULL,0,2,400,2),
          (1,6,2,NULL,1,3,250,1),(1,7,1,2,1,1,9,1),(1,8,1,2,1,2,50,1);
        """)
    }

    @Test func defaultsTimeFiltersAndCoverage() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        try seed(engine)
        let listing = try json(["ls", "/scope/./", "--at", "1970-01-01T08:02:00+08:00"], engine)
        #expect(listing["snapshot"] as? Int == 1)
        #expect(listing["matched"] as? Int == 2)
        #expect(try items(listing).compactMap { $0["path"] as? String } == ["/scope/a", "/scope/b"])
        let all = try json(["ls", "/scope", "--at=1", "--all", "--type", "file", "--asc"], engine)
        #expect(all["limit"] is NSNull)
        #expect(try items(all).compactMap { $0["sharePercent"] as? Double } == [0.9, 1, 40])
        let delta = try json(["diff", "/scope", "--to", "2"], engine)
        #expect(delta["volumeDeltaBytes"] as? Int == 300)
        #expect(delta["comparableDeltaBytes"] as? Int == 100)
        #expect(delta["unattributedBytes"] as? Int == 200)
        #expect(try items(delta).compactMap { $0["deltaBytes"] as? Int } == [250, 200, -100, -50])
        #expect((delta["unavailable"] as? [Object])?.first?["afterBytes"] is NSNull)
        let files = try json(["diff", "/scope", "--all", "--type", "file", "--change", "up"], engine)
        #expect(try items(files).first?["beforeBytes"] as? Int == 0)
        #expect(try items(files).first?["depth"] as? Int == 3)
        let sub = try json(["diff", "/scope/b", "--from", "1", "--depth", "1", "--top", "1", "--sort", "delta", "--asc"], engine)
        #expect(sub["matched"] as? Int == 2)
        #expect(sub["returned"] as? Int == 1)
        #expect(try items(sub).first?["path"] as? String == "/scope/b/gone")
    }

    @Test func invalidMissingAndLegacy() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        try seed(engine)
        for args in [["ls", "--all", "--top", "3"], ["ls", "--min-share", "nan"], ["ls", "--at", "2026-12-10T00:00:00"],
                     ["diff", "--all", "--depth", "2"], ["diff", "/scope", "--from", "2"], ["diff", "--depth", "0"],
                     ["history", "1", "--runs", "all"], ["history", "--sort", "delta"], ["habits", "--type", "dir"]] {
            do {
                _ = try SnapshotCLI.run(args, engine: engine)
                Issue.record("意外接受参数 \(args)")
            } catch let error as SnapshotQueryError { #expect(error.exitCode == 2) }
        }
        do {
            _ = try json(["diff", "/scope", "--to", "1"], engine)
            Issue.record("首份快照没有基准")
        } catch SnapshotQueryError.missingBaseline(_, let output) {
            #expect(output.contains("missing_baseline"))
        }
        try engine.store.db.execute("""
        INSERT INTO session(id,root,started_at,finished_at,mode) VALUES(3,'/scope',200,300,'full');
        INSERT INTO snapshot(session,path,depth,bytes,files,flags) VALUES(3,1,0,0,0,0),(3,2,1,0,0,0),(3,5,2,0,0,2);
        """)
        let legacy = try json(["ls", "/scope", "--all"], engine)
        #expect(try items(legacy).first?["sharePercent"] is NSNull)
        #expect((legacy["warnings"] as? [String])?.contains("no_file_index") == true)
        let diff = try json(["diff", "/scope", "--all"], engine)
        #expect(diff["deltaBytes"] is NSNull)
        #expect(try items(diff).isEmpty)
    }

    @Test func completedMeasuredAndDeduplicated() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        let store = engine.cleanups
        func run(_ source: String = "msm") throws -> Int64 {
            try store.beginRun(title: "test", source: source, mode: .trash, volumeFree: 100, estimated: 0, sessionBefore: nil)
        }
        func finish(_ id: Int64) throws {
            try store.finishRun(id: id, finishedAt: Date(timeIntervalSince1970: Double(id)), volumeFree: 110,
                                measuredBefore: 0, measuredAfter: 0, succeeded: 1, failed: 0, skipped: 0, sessionAfter: nil)
        }
        func add(_ id: Int64, _ seq: Int, _ path: String, _ size: Int64, _ type: String, _ status: ItemStatus = .succeeded) throws {
            try store.addItem(CleanupItemRecord(run: id, seq: seq, path: path, ruleID: "rule", kind: "path", action: "trash",
                            bytesBefore: size, bytesAfter: 0, status: status, message: nil, detail: nil, type: type))
        }
        let imported = try run("LumaSweeper")
        try add(imported, 0, "/a", 100, "dir")
        try finish(imported)
        let first = try run()
        try add(first, 0, "/a", 10, "dir")
        try add(first, 1, "/a/sub", 5, "dir")
        try add(first, 2, "/ab", 40, "dir")
        try finish(first)
        let second = try run()
        try add(second, 0, "/a/x", 10, "file")
        try add(second, 1, "/a/y", 12, "file")
        try add(second, 2, "/a/z", 20, "file", .failed)
        try add(second, 3, "/a/w", 0, "file", .skipped)
        try finish(second)
        try add(run(), 0, "/a", 999, "dir")
        try engine.store.db.execute("BEGIN DEFERRED")
        defer { try? engine.store.db.execute("ROLLBACK") }
        let latest = try json(["history"], engine)
        #expect(latest["runs"] as? [Int64] == [second])
        #expect(try items(latest).count == 4)
        let old = try json(["history", String(imported)], engine)
        #expect(try items(old).first?["removedBytes"] is NSNull)
        let habits = try items(json(["habits"], engine))
        #expect(habits.count == 2)
        #expect(habits.first?["count"] as? Int == 2)
        #expect(habits.first?["removedBytes"] as? Int == 32)
        #expect(habits.first?["runs"] as? [Int64] == [second, first])
        #expect(habits.last?["path"] as? String == "/ab")
    }

    @Test func actualFileCleanupRetainsCoverageAndType() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        let root = fixture.path("scope")
        let file = try fixture.write("scope/data.bin", bytes: 32768)
        try engine.updateConfig { $0.fullIndexPaths = [root] }
        let first = try #require(try engine.scanner.scan(path: root).session)
        let item = PlanItem(id: "file", title: "test", ruleID: nil, action: .removePath(file),
                            estimatedBytes: 32768, risk: .review, reason: "test", alwaysDelete: true)
        let run = try engine.cleaner.execute(CleanupPlan(title: "test", items: [item]), mode: .delete)
        #expect(run.sessionAfter != nil)
        #expect(try engine.cleanups.items(run: run.run.id).first?.type == "file")
        #expect(try items(json(["habits"], engine)).first?["path"] as? String == root)
        let old = try json(["ls", root, "--at", String(first.id)], engine)
        #expect(try items(old).first?["path"] as? String == file)
        let diff = try json(["diff", root], engine)
        #expect(try items(diff).first?["afterBytes"] as? Int == 0)
        #expect(try items(diff).first?["path"] as? String == file)
        try engine.scanner.markPending(root: root, reason: "gap")
        let pending = try json(["ls", root], engine)
        #expect((pending["warnings"] as? [String])?.contains("pending_calibration") == true)
    }
}
