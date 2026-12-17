import Foundation
@testable import MSMCore
import Testing

/// 用本地 bare 仓库充当远端，验证盘点、worktree 移除、未推送拦截、depth=1 瘦身。
@Suite(.serialized) struct GitTests {
    struct Setup {
        let fixture: Fixture
        let engine: Engine
        let remote: String
        let work: String
        let worktree: String
    }

    private func makeSetup() throws -> Setup {
        let fixture = try Fixture()
        let remote = fixture.path("remote.git")
        try FileManager.default.createDirectory(atPath: remote, withIntermediateDirectories: true)
        try fixture.git(["init", "--bare", "-b", "main"], in: remote)

        let seed = fixture.path("seed")
        try fixture.git(["clone", "file://" + remote, seed], in: fixture.root)
        try fixture.write("seed/.gitignore", bytes: 0, content: "local.properties\nbuild/\n")
        for index in 0..<3 {
            try fixture.write("seed/src/file\(index).txt", bytes: 0, content: String(repeating: "line \(index)\n", count: 2000))
            try fixture.git(["add", "."], in: seed)
            try fixture.git(["commit", "-m", "commit \(index)"], in: seed)
        }
        try fixture.git(["push", "origin", "main"], in: seed)
        try FileManager.default.removeItem(atPath: seed)

        let work = fixture.path("work")
        try fixture.git(["clone", "file://" + remote, work], in: fixture.root)
        let worktree = fixture.path("wt-feature")
        try fixture.git(["worktree", "add", worktree, "-b", "feature"], in: work)
        try fixture.write("wt-feature/notes.txt", bytes: 0, content: "untracked notes")
        try fixture.write("wt-feature/local.properties", bytes: 0, content: "sdk.dir=/x")
        try fixture.write("wt-feature/build/out.bin", bytes: 50_000)

        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        return Setup(fixture: fixture, engine: engine, remote: remote, work: work, worktree: worktree)
    }

    @Test func inventoryGroupsWorktreesUnderClone() throws {
        let setup = try makeSetup()
        let inventory = setup.engine.git.refresh()
        let clone = try #require(inventory.allClones.first { $0.mainWorktree == setup.work })
        #expect(clone.worktrees.count == 2)
        #expect(clone.unpushedCommits == 0)
        #expect(clone.remoteKey == GitURL.normalize("file://" + setup.remote))
        let linked = try #require(clone.worktrees.first { $0.path == setup.worktree })
        #expect(linked.state == .untrackedOnly)
        #expect(linked.branch == "feature")
        #expect(linked.removalBlockers.isEmpty)
    }

    @Test func removeWorktreeBacksUpUntrackedAndKeepsBranch() throws {
        let setup = try makeSetup()
        let commonDir = setup.work + "/.git"
        let actions = GitActions(engine: setup.engine)
        let preview = actions.preview(.removeWorktree(commonDir: commonDir, worktree: setup.worktree))
        #expect(preview.canExecute)
        let included = Set(preview.backup.filter(\.included).map(\.path))
        #expect(included.contains("notes.txt"))
        #expect(included.contains("local.properties"))
        #expect(preview.backup.contains { $0.path.hasPrefix("build") && !$0.included })

        let plan = CleanupPlan(title: "rm", items: [PlanItem(id: "g", title: "rm", ruleID: nil, action: .git(.removeWorktree(commonDir: commonDir, worktree: setup.worktree)), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        let result = try setup.engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.run.succeeded == 1)
        #expect(!FileManager.default.fileExists(atPath: setup.worktree))
        #expect(try setup.fixture.git(["branch", "--list", "feature"], in: setup.work).contains("feature"))

        let detail = try #require(result.items.first?.detail)
        let archive = try #require((try JSONSerialization.jsonObject(with: Data(detail.utf8)) as? [String: String])?["backup"])
        let listing = Shell.run("tar", ["-tzf", archive]).output
        #expect(listing.contains("notes.txt"))
        #expect(listing.contains("local.properties"))
        #expect(!listing.contains("out.bin"))
    }

    @Test func unpushedCommitsBlockDeletion() throws {
        let setup = try makeSetup()
        try setup.fixture.git(["worktree", "remove", "--force", setup.worktree], in: setup.work)
        try setup.fixture.write("work/src/local-only.txt", bytes: 0, content: "not pushed")
        try setup.fixture.git(["add", "."], in: setup.work)
        try setup.fixture.git(["commit", "-m", "local only"], in: setup.work)

        let commonDir = setup.work + "/.git"
        let preview = GitActions(engine: setup.engine).preview(.deleteClone(commonDir: commonDir, worktree: setup.work))
        #expect(!preview.canExecute)
        #expect(preview.blockers.contains { $0.contains("未推送") })

        let plan = CleanupPlan(title: "del", items: [PlanItem(id: "g", title: "del", ruleID: nil, action: .git(.deleteClone(commonDir: commonDir, worktree: setup.work)), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        let result = try setup.engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.run.skipped == 1)
        #expect(FileManager.default.fileExists(atPath: setup.work + "/src/local-only.txt"))
    }

    @Test func slimRecloneKeepsUntrackedFiles() throws {
        let setup = try makeSetup()
        try setup.fixture.git(["worktree", "remove", "--force", setup.worktree], in: setup.work)
        try setup.fixture.write("work/scratch.txt", bytes: 0, content: "keep me")
        try setup.fixture.write("work/local.properties", bytes: 0, content: "sdk.dir=/y")
        try setup.fixture.write("work/.git/info/exclude", bytes: 0, content: "scratch-local/\n")
        let headBefore = try setup.fixture.git(["rev-parse", "HEAD"], in: setup.work)

        let commonDir = setup.work + "/.git"
        let preview = GitActions(engine: setup.engine).preview(.slimClone(commonDir: commonDir, worktree: setup.work))
        #expect(preview.canExecute, "\(preview.blockers)")

        let plan = CleanupPlan(title: "slim", items: [PlanItem(id: "g", title: "slim", ruleID: nil, action: .git(.slimClone(commonDir: commonDir, worktree: setup.work)), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        let result = try setup.engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.run.succeeded == 1, "\(result.items.first?.message ?? "")")
        #expect(FileManager.default.fileExists(atPath: setup.work + "/.git/shallow"))
        #expect(try setup.fixture.git(["rev-parse", "HEAD"], in: setup.work) == headBefore)
        #expect(try setup.fixture.git(["rev-list", "--count", "HEAD"], in: setup.work) == "1")
        #expect((try? String(contentsOfFile: setup.work + "/scratch.txt", encoding: .utf8)) == "keep me")
        #expect((try? String(contentsOfFile: setup.work + "/local.properties", encoding: .utf8)) == "sdk.dir=/y")
        #expect((try? String(contentsOfFile: setup.work + "/.git/info/exclude", encoding: .utf8)) == "scratch-local/\n")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: setup.fixture.root).filter { $0.contains(".msm-slim-") || $0.contains(".msm-old-") }
        #expect(leftovers.isEmpty)
    }
}
