import Foundation
@testable import MSMCore
import Testing

/// 审查复现用例的反向断言：这里的每一条都要求危险操作被拦下，或缓存与实测保持一致。
@Suite(.serialized) struct RegressionTests {
    struct Setup {
        let fixture: Fixture
        let engine: Engine
        let remote: String
        let work: String
        let worktree: String
    }

    private func randomFile(_ fixture: Fixture, _ relative: String, bytes: Int) throws {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, bytes) }
        let full = fixture.path(relative)
        try FileManager.default.createDirectory(atPath: PathUtil.parent(full), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: full, contents: data)
    }

    private func makeSetup(bigHistory: Bool = false, keepWorktree: Bool = false) throws -> Setup {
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
        if bigHistory {
            try randomFile(fixture, "seed/blob.bin", bytes: 4_000_000)
            try fixture.git(["add", "."], in: seed)
            try fixture.git(["commit", "-m", "big"], in: seed)
            try FileManager.default.removeItem(atPath: seed + "/blob.bin")
            try fixture.git(["add", "-A"], in: seed)
            try fixture.git(["commit", "-m", "drop big"], in: seed)
        }
        try fixture.git(["push", "origin", "main"], in: seed)
        try FileManager.default.removeItem(atPath: seed)
        let work = fixture.path("work")
        try fixture.git(["clone", "file://" + remote, work], in: fixture.root)
        let worktree = fixture.path("wt-feature")
        if keepWorktree {
            try fixture.git(["worktree", "add", worktree, "-b", "feature"], in: work)
            try fixture.write("wt-feature/notes.txt", bytes: 0, content: "untracked notes")
        }
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        return Setup(fixture: fixture, engine: engine, remote: remote, work: work, worktree: worktree)
    }

    private func run(_ engine: Engine, _ op: GitOperation, rescan: Bool = false) throws -> CleanupResult {
        let plan = CleanupPlan(title: "t", items: [PlanItem(id: "g", title: "t", ruleID: nil, action: .git(op), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        return try engine.cleaner.execute(plan, mode: .delete, rescanAfter: rescan)
    }

    private func assertCachedMatchesMeasured(_ engine: Engine, path: String) throws {
        let cached = try #require(try engine.cache.node(path: path)?.totalBytes)
        let measured = try #require(TreeScanner.measure(path)?.bytes)
        #expect(cached == measured, "缓存 \(cached) != 实测 \(measured)")
    }

    // MARK: - Git 拦截

    @Test func skipWorktreeModificationBlocksSlim() throws {
        let s = try makeSetup()
        try s.fixture.write("work/src/file0.txt", bytes: 0, content: "LOCAL ONLY EDIT\n")
        try s.fixture.git(["update-index", "--skip-worktree", "src/file0.txt"], in: s.work)
        let op = GitOperation.slimClone(commonDir: s.work + "/.git", worktree: s.work)
        let preview = GitActions(engine: s.engine).preview(op)
        #expect(!preview.canExecute, "\(preview.blockers)")
        let result = try run(s.engine, op)
        #expect(result.run.skipped == 1)
        let after = try String(contentsOfFile: s.work + "/src/file0.txt", encoding: .utf8)
        #expect(after.contains("LOCAL ONLY EDIT"))
    }

    @Test func detachedMainHeadOrphanCommitBlocksDelete() throws {
        let s = try makeSetup()
        try s.fixture.git(["checkout", "--detach"], in: s.work)
        try s.fixture.write("work/src/orphan.txt", bytes: 0, content: "orphan")
        try s.fixture.git(["add", "."], in: s.work)
        try s.fixture.git(["commit", "-m", "orphan"], in: s.work)
        let preview = GitActions(engine: s.engine).preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.canExecute, "\(preview.blockers)")
    }

    @Test func localOnlyTagBlocksDelete() throws {
        let s = try makeSetup()
        try s.fixture.git(["checkout", "-b", "tmp"], in: s.work)
        try s.fixture.write("work/src/tagged.txt", bytes: 0, content: "tagged")
        try s.fixture.git(["add", "."], in: s.work)
        try s.fixture.git(["commit", "-m", "tagged"], in: s.work)
        try s.fixture.git(["tag", "v-local"], in: s.work)
        try s.fixture.git(["checkout", "main"], in: s.work)
        try s.fixture.git(["branch", "-D", "tmp"], in: s.work)
        let preview = GitActions(engine: s.engine).preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.canExecute, "\(preview.blockers)")
    }

    @Test func staleRemoteTrackingRefBlocksDelete() throws {
        let s = try makeSetup()
        try s.fixture.git(["checkout", "-b", "topic"], in: s.work)
        try s.fixture.write("work/src/topic.txt", bytes: 0, content: "topic")
        try s.fixture.git(["add", "."], in: s.work)
        try s.fixture.git(["commit", "-m", "topic"], in: s.work)
        try s.fixture.git(["push", "origin", "topic"], in: s.work)
        try s.fixture.git(["checkout", "main"], in: s.work)
        try s.fixture.git(["update-ref", "-d", "refs/heads/topic"], in: s.remote)
        let onServer = try s.fixture.git(["ls-remote", "--heads", "origin", "topic"], in: s.work)
        #expect(onServer.isEmpty)
        let preview = GitActions(engine: s.engine).preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.canExecute, "\(preview.blockers)")
    }

    @Test func lockedOrMovedWorktreeBlocksDelete() throws {
        let s = try makeSetup(keepWorktree: true)
        try s.fixture.write("wt-feature/src/file1.txt", bytes: 0, content: "staged change\n")
        try s.fixture.git(["add", "src/file1.txt"], in: s.worktree)
        try s.fixture.git(["worktree", "lock", s.worktree, "--reason", "on external disk"], in: s.work)
        try FileManager.default.moveItem(atPath: s.worktree, toPath: s.fixture.path("unmounted-wt"))
        let preview = GitActions(engine: s.engine).preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.canExecute, "\(preview.blockers)")
    }

    @Test func nestedRepoInRegenerableIgnoredDirBlocksDelete() throws {
        let s = try makeSetup()
        let nested = s.work + "/build"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        try s.fixture.git(["init", "-b", "main"], in: nested)
        try s.fixture.write("work/build/precious.txt", bytes: 0, content: "only copy")
        try s.fixture.git(["add", "."], in: nested)
        try s.fixture.git(["commit", "-m", "local only"], in: nested)
        let preview = GitActions(engine: s.engine).preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.canExecute, "\(preview.blockers)")
    }

    @Test func alternatesDependentCloneIsNotBrokenByDelete() throws {
        let s = try makeSetup()
        let other = s.fixture.path("other")
        try s.fixture.git(["clone", "--shared", s.work, other], in: s.fixture.root)
        // 让缓存认识这个新 clone，alternates 检查才能列出借用方。
        _ = try s.engine.scanner.scan(path: s.fixture.root)
        let op = GitOperation.deleteClone(commonDir: s.work + "/.git", worktree: s.work)
        let preview = GitActions(engine: s.engine).preview(op)
        #expect(!preview.canExecute, "\(preview.blockers)")
        let result = try run(s.engine, op)
        #expect(result.run.skipped == 1)
        #expect(Shell.run("git", ["-C", other, "log", "--oneline"]).succeeded)
    }

    @Test func dirtySubmoduleBlocksDelete() throws {
        let s = try makeSetup()
        let lib = s.fixture.path("lib.git")
        try FileManager.default.createDirectory(atPath: lib, withIntermediateDirectories: true)
        try s.fixture.git(["init", "--bare", "-b", "main"], in: lib)
        let libSeed = s.fixture.path("libseed")
        try s.fixture.git(["clone", "file://" + lib, libSeed], in: s.fixture.root)
        try s.fixture.write("libseed/README", bytes: 0, content: "lib\n")
        try s.fixture.git(["add", "."], in: libSeed)
        try s.fixture.git(["commit", "-m", "lib"], in: libSeed)
        try s.fixture.git(["push", "origin", "main"], in: libSeed)
        try s.fixture.git(["-c", "protocol.file.allow=always", "submodule", "add", "file://" + lib, "lib"], in: s.work)
        try s.fixture.git(["commit", "-m", "add lib"], in: s.work)
        try s.fixture.write("work/lib/README", bytes: 0, content: "lib v2 (never pushed)\n")
        try s.fixture.git(["commit", "-am", "lib v2"], in: s.work + "/lib")
        try s.fixture.git(["add", "lib"], in: s.work)
        try s.fixture.git(["commit", "-m", "bump lib"], in: s.work)
        try s.fixture.git(["push", "origin", "main"], in: s.work)
        try s.fixture.write("work/lib/README", bytes: 0, content: "lib v3 uncommitted\n")
        try s.fixture.write("work/lib/scratch.txt", bytes: 0, content: "untracked in submodule")
        let preview = GitActions(engine: s.engine).preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.canExecute, "\(preview.blockers)")
        #expect(FileManager.default.fileExists(atPath: s.work + "/lib/scratch.txt"))
    }

    @Test func slimKeepsHeadAndWorkingTreeConsistent() throws {
        let s = try makeSetup()
        try s.fixture.git(["checkout", "-b", "topic", "--track", "origin/main"], in: s.work)
        try s.fixture.write("work/src/topic.txt", bytes: 0, content: "topic work")
        try s.fixture.git(["add", "."], in: s.work)
        try s.fixture.git(["commit", "-m", "topic"], in: s.work)
        try s.fixture.git(["push", "origin", "topic"], in: s.work)
        let headBefore = try s.fixture.git(["rev-parse", "HEAD"], in: s.work)
        let op = GitOperation.slimClone(commonDir: s.work + "/.git", worktree: s.work)
        // upstream 指向 origin/main，但远端同名分支 topic 的 sha 与本地 HEAD 一致，应该选 topic 并保持 HEAD 不变。
        let preview = GitActions(engine: s.engine).preview(op)
        #expect(preview.canExecute, "\(preview.blockers)")
        let result = try run(s.engine, op)
        #expect(result.run.succeeded == 1, "\(result.items.first?.message ?? "")")
        let headAfter = try s.fixture.git(["rev-parse", "HEAD"], in: s.work)
        let branch = try s.fixture.git(["rev-parse", "--abbrev-ref", "HEAD"], in: s.work)
        #expect(branch == "topic")
        #expect(headAfter == headBefore)
        #expect(FileManager.default.fileExists(atPath: s.work + "/src/topic.txt"))
    }

    @Test func sparseCheckoutIsNotMistakenForHiddenEdits() throws {
        let s = try makeSetup()
        try s.fixture.git(["sparse-checkout", "set", "--no-cone", "/.gitignore", "/src/file0.txt"], in: s.work)
        #expect(!FileManager.default.fileExists(atPath: s.work + "/src/file1.txt"))
        let preview = GitActions(engine: s.engine).preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.blockers.contains { $0.contains("skip-worktree") }, "\(preview.blockers)")
    }

    @Test func sameSecondBackupsDoNotOverwriteEachOther() throws {
        let s = try makeSetup()
        let a = s.fixture.path("x/app")
        let b = s.fixture.path("y/app")
        try s.fixture.git(["worktree", "add", a, "-b", "fa"], in: s.work)
        try s.fixture.git(["worktree", "add", b, "-b", "fb"], in: s.work)
        try s.fixture.write("x/app/only-in-a.txt", bytes: 0, content: "A")
        try s.fixture.write("y/app/only-in-b.txt", bytes: 0, content: "B")
        let items = [a, b].enumerated().map { index, path in
            PlanItem(id: "\(index)", title: path, ruleID: nil, action: .git(.removeWorktree(commonDir: s.work + "/.git", worktree: path)), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)
        }
        let result = try s.engine.cleaner.execute(CleanupPlan(title: "two", items: items), mode: .delete, rescanAfter: false)
        #expect(result.run.succeeded == 2)
        let archives = result.items.compactMap { item -> String? in
            item.detail.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }?["backup"]
        }
        #expect(archives.count == 2)
        #expect(archives[0] != archives[1])
        let first = Shell.run("tar", ["-tzf", archives[0]]).output
        let second = Shell.run("tar", ["-tzf", archives[1]]).output
        #expect(first.contains("only-in-a.txt"))
        #expect(!first.contains("only-in-b.txt"))
        #expect(second.contains("only-in-b.txt"))
        #expect(!second.contains("only-in-a.txt"))
    }

    // MARK: - 保护名单 / removePath

    @Test func protectedSubtreeAncestorIsProtected() throws {
        let fixture = try Fixture()
        try fixture.write("keep/inner/precious.bin", bytes: 100)
        let engine = try fixture.engine()
        try engine.updateConfig { $0.protectedPaths = [fixture.path("keep/inner")] }
        _ = try engine.scanner.scan(path: fixture.root)
        let plan = CleanupPlan(title: "t", items: [PlanItem(id: "k", title: "k", ruleID: nil, action: .removePath(fixture.path("keep")), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        let result = try engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.run.skipped == 1)
        #expect(FileManager.default.fileExists(atPath: fixture.path("keep/inner/precious.bin")))
    }

    @Test func protectedPathsAreCaseInsensitive() throws {
        let protected = ProtectedPaths(config: AppConfig())
        #expect(protected.protectingPath(for: PathUtil.home + "/LIBRARY") != nil)
        #expect(protected.protectingPath(for: PathUtil.home + "/.SSH") != nil)
        #expect(protected.protectingPath(for: PathUtil.home + "/library/keychains") != nil)
    }

    @Test func removingDotGitDirectoryIsBlocked() throws {
        let fixture = try Fixture()
        let repo = fixture.path("proj")
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try fixture.git(["init", "-b", "main"], in: repo)
        try fixture.write("proj/a.txt", bytes: 10)
        try fixture.git(["add", "."], in: repo)
        try fixture.git(["commit", "-m", "unpushed"], in: repo)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        let plan = CleanupPlan(title: "t", items: [PlanItem(id: "g", title: "g", ruleID: nil, action: .removePath(repo + "/.git"), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        let result = try engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.run.skipped == 1)
        #expect(FileManager.default.fileExists(atPath: repo + "/.git"))
    }

    // MARK: - 增量缓存

    @Test func rowidReuseKeepsCacheConsistent() throws {
        let fixture = try Fixture()
        try fixture.write("tree/A/seed.bin", bytes: 10_000)
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        _ = try engine.scanner.scan(path: tree)
        try fixture.write("tree/A/old/sub/f.bin", bytes: 100_000)
        Thread.sleep(forTimeInterval: 2)
        _ = try engine.scanner.scan(path: tree)
        #expect(try engine.cache.node(path: fixture.path("tree/A/old/sub")) != nil)

        try FileManager.default.removeItem(atPath: fixture.path("tree/A/old"))
        try fixture.write("tree/A/new/sub/g.bin", bytes: 3_000_000)
        Thread.sleep(forTimeInterval: 2)
        let outcome = try engine.scanner.scan(path: tree)
        #expect(outcome.mode == .incremental)
        try assertCachedMatchesMeasured(engine, path: tree)
    }

    @Test func slowDirDeferralKeepsCacheConsistent() throws {
        let fixture = try Fixture()
        try fixture.write("tree/a/x.bin", bytes: 10_000)
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        _ = try engine.scanner.scan(path: tree)
        try engine.cache.markSlowDirectory(fixture.path("tree/a"), entries: 60_000, seconds: 3)
        try fixture.write("tree/a/y.bin", bytes: 3_000_000)
        Thread.sleep(forTimeInterval: 2)
        let first = try engine.scanner.scan(path: tree)
        #expect(first.deferred == [fixture.path("tree/a")])
        try engine.store.db.run("UPDATE slow_dir SET read_at = 0")
        Thread.sleep(forTimeInterval: 1)
        let second = try engine.scanner.scan(path: tree)
        #expect(second.mode == .incremental)
        try assertCachedMatchesMeasured(engine, path: tree)
    }

    @Test func hardLinkIsNotCountedTwice() throws {
        let fixture = try Fixture()
        try fixture.write("tree/a/f.bin", bytes: 2_000_000)
        try FileManager.default.createDirectory(atPath: fixture.path("tree/b"), withIntermediateDirectories: true)
        #expect(link(fixture.path("tree/a/f.bin"), fixture.path("tree/b/hl.bin")) == 0)
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        _ = try engine.scanner.scan(path: tree)
        try fixture.write("tree/b/touch.txt", bytes: 10)
        Thread.sleep(forTimeInterval: 2)
        _ = try engine.scanner.scan(path: tree)
        try assertCachedMatchesMeasured(engine, path: tree)
    }

    @Test func overlappingRootsAreCollapsedAndMeasured() throws {
        let fixture = try Fixture()
        try fixture.write("tree/docs/a.bin", bytes: 10_000)
        try fixture.write("tree/other/b.bin", bytes: 10_000)
        let engine = try fixture.engine()
        let tree = fixture.path("tree")
        let docs = fixture.path("tree/docs")
        try engine.updateConfig { $0.skipPaths = [docs] }
        _ = try engine.scanner.scan(path: tree)
        _ = try engine.scanner.scan(path: docs)
        try engine.updateConfig { $0.skipPaths = [] }
        _ = try engine.scanner.scan(path: tree, forceFull: true)
        #expect(try engine.cache.roots().count == 1)
        try fixture.write("tree/docs/big.bin", bytes: 3_000_000)
        Thread.sleep(forTimeInterval: 2)
        let outcome = try engine.scanner.scan(path: tree)
        #expect(outcome.mode == .incremental)
        try assertCachedMatchesMeasured(engine, path: tree)
    }

    @Test func symlinkedAncestorKeepsCacheConsistent() throws {
        let fixture = try Fixture()
        try fixture.write("tree/a/x.bin", bytes: 10_000)
        let engine = try fixture.engine()
        let real = fixture.path("tree")
        #expect(real.hasPrefix("/private/var/"))
        let viaSymlink = String(real.dropFirst("/private".count))
        _ = try engine.scanner.scan(path: viaSymlink)
        try fixture.write("tree/a/y.bin", bytes: 3_000_000)
        Thread.sleep(forTimeInterval: 2)
        let outcome = try engine.scanner.scan(path: viaSymlink)
        #expect(outcome.mode == .incremental)
        let cached = try #require(try engine.cache.node(path: viaSymlink)?.totalBytes)
        let measured = try #require(TreeScanner.measure(real)?.bytes)
        #expect(cached == measured)
    }

    @Test func deletingAScanRootDropsRootRecord() throws {
        let fixture = try Fixture()
        try fixture.write("solo/a.bin", bytes: 10_000)
        let engine = try fixture.engine()
        let solo = fixture.path("solo")
        _ = try engine.scanner.scan(path: solo)
        let plan = CleanupPlan(title: "t", items: [PlanItem(id: "s", title: "s", ruleID: nil, action: .removePath(solo), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        _ = try engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(try !engine.cache.roots().contains { $0.path == solo })
        try fixture.write("solo/b.bin", bytes: 3_000_000)
        Thread.sleep(forTimeInterval: 2)
        let outcome = try engine.scanner.scan(path: solo)
        let measured = try #require(TreeScanner.measure(solo)?.bytes)
        #expect(outcome.totalBytes == measured)
        try assertCachedMatchesMeasured(engine, path: solo)
    }

    @Test func slimRefreshesCachedGitDirectorySize() throws {
        let s = try makeSetup(bigHistory: true)
        let gitDir = s.work + "/.git"
        Thread.sleep(forTimeInterval: 1)
        let result = try run(s.engine, .slimClone(commonDir: gitDir, worktree: s.work), rescan: true)
        #expect(result.run.succeeded == 1, "\(result.items.first?.message ?? "")")
        let cached = try #require(try s.engine.cache.node(path: gitDir)?.totalBytes)
        let measured = try #require(TreeScanner.measure(gitDir)?.bytes)
        #expect(abs(cached - measured) <= 64 * 1024, "缓存 \(cached) 实测 \(measured)")
    }

    // MARK: - 新增的安全检查

    @Test func backupListFailureBlocksPreview() throws {
        let s = try makeSetup()
        // 索引损坏后 ls-files 失败，必须返回 nil 而不是空清单。
        try Data("not an index".utf8).write(to: URL(fileURLWithPath: s.work + "/.git/index"))
        let actions = GitActions(engine: s.engine)
        #expect(actions.backupCandidates(worktree: s.work) == nil)
        let preview = actions.preview(.deleteClone(commonDir: s.work + "/.git", worktree: s.work))
        #expect(!preview.canExecute, "\(preview.blockers)")
        #expect(FileManager.default.fileExists(atPath: s.work + "/src/file0.txt"))
    }

    @Test func changeDuringExecutionAbortsWithoutDeleting() throws {
        let s = try makeSetup()
        try s.fixture.write("work/first.txt", bytes: 0, content: "first")
        let op = GitOperation.deleteClone(commonDir: s.work + "/.git", worktree: s.work)
        let preview = GitActions(engine: s.engine).preview(op)
        #expect(preview.canExecute, "\(preview.blockers)")
        let plan = CleanupPlan(title: "t", items: [PlanItem(id: "g", title: "t", ruleID: nil, action: .git(op), estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false)])
        let result = try s.engine.cleaner.execute(plan, mode: .delete, rescanAfter: false) { progress in
            if progress.phase == "备份未跟踪文件" {
                try? s.fixture.write("work/late.txt", bytes: 0, content: "late change")
            }
        }
        #expect(result.run.succeeded == 0)
        #expect(result.items.first?.message?.contains("执行期间仓库有变化，已中止") == true, "\(result.items.first?.message ?? "")")
        #expect(FileManager.default.fileExists(atPath: s.work + "/src/file0.txt"))
        #expect(FileManager.default.fileExists(atPath: s.work + "/first.txt"))
        #expect(FileManager.default.fileExists(atPath: s.work + "/late.txt"))
    }

    @Test func pruneOnlyRemovesSafeRegistrations() throws {
        let s = try makeSetup(keepWorktree: true)
        let commonDir = s.work + "/.git"
        let admin = commonDir + "/worktrees"
        // 被移动的 worktree：缓存里记的是新位置，但登记还指向旧位置。
        let moved = s.fixture.path("moved-wt")
        try FileManager.default.moveItem(atPath: s.worktree, toPath: moved)
        // 目录已删、分支提交仍在：登记可以安全删除。
        let safe = s.fixture.path("wt-safe")
        try s.fixture.git(["worktree", "add", safe, "-b", "safe"], in: s.work)
        try FileManager.default.removeItem(atPath: safe)
        // detached 且有独有提交：必须保留登记。
        let orphan = s.fixture.path("wt-orphan")
        try s.fixture.git(["worktree", "add", orphan, "-b", "orphan"], in: s.work)
        try s.fixture.git(["checkout", "--detach"], in: orphan)
        try s.fixture.write("wt-orphan/only.txt", bytes: 0, content: "orphan")
        try s.fixture.git(["add", "."], in: orphan)
        try s.fixture.git(["commit", "-m", "orphan"], in: orphan)
        try FileManager.default.removeItem(atPath: orphan)
        // 被 lock 的登记：目录不在也不能删。
        let locked = s.fixture.path("wt-locked")
        try s.fixture.git(["worktree", "add", locked, "-b", "locked"], in: s.work)
        try s.fixture.git(["worktree", "lock", locked], in: s.work)
        try FileManager.default.removeItem(atPath: locked)
        _ = try s.engine.scanner.scan(path: s.fixture.root, forceFull: true)

        let preview = GitActions(engine: s.engine).preview(.pruneWorktrees(commonDir: commonDir))
        #expect(preview.canExecute, "\(preview.blockers)")
        let result = try run(s.engine, .pruneWorktrees(commonDir: commonDir))
        #expect(result.run.succeeded == 1)
        #expect(!FileManager.default.fileExists(atPath: admin + "/wt-safe"))
        #expect(FileManager.default.fileExists(atPath: admin + "/wt-feature"))
        #expect(FileManager.default.fileExists(atPath: admin + "/wt-orphan"))
        #expect(FileManager.default.fileExists(atPath: admin + "/wt-locked"))
        #expect(result.items.first?.detail?.contains("wt-locked") == true)
        #expect(result.items.first?.detail?.contains("wt-orphan") == true)
    }
}
