import Foundation
@testable import MSMCore
import Testing

@Suite struct RemoverTests {
    @Test func removesNestedTreeAndCountsEveryEntry() throws {
        let fixture = try Fixture()
        for top in 0..<4 {
            for file in 0..<5 {
                try fixture.write("victim/t\(top)/sub/f\(file).bin", bytes: 1_000)
            }
            try fixture.write("victim/t\(top)/loose.txt", bytes: 10)
        }
        try fixture.write("victim/root.txt", bytes: 10)
        let reports = Locked<[Int64]>([])
        try Remover.remove(fixture.path("victim")) { done in reports.withValue { $0.append(done) } }
        #expect(!FileStat.exists(fixture.path("victim")))
        // 4×(5 文件 + sub + loose + t) + root.txt + victim 本身 = 34
        #expect(reports.withValue { $0.last } == 34)
    }

    @Test func symlinkedDirectoryIsUnlinkedNotFollowed() throws {
        let fixture = try Fixture()
        try fixture.write("keep/important.txt", bytes: 10)
        try fixture.write("victim/a.txt", bytes: 10)
        try FileManager.default.createSymbolicLink(atPath: fixture.path("victim/link"), withDestinationPath: fixture.path("keep"))
        try Remover.remove(fixture.path("victim")) { _ in }
        #expect(!FileStat.exists(fixture.path("victim")))
        #expect(FileStat.exists(fixture.path("keep/important.txt")))
    }

    @Test func executorDeleteModeReportsFileProgress() throws {
        let fixture = try Fixture()
        for index in 0..<30 { try fixture.write("cache/d\(index % 3)/f\(index).bin", bytes: 2_000) }
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.path("cache"))
        let plan = CleanupPlan(title: "测试", items: [PlanItem(
            id: "path:x", title: "cache", ruleID: nil, action: .removePath(fixture.path("cache")),
            estimatedBytes: 0, risk: .review, reason: "测试", alwaysDelete: false
        )])
        let progress = Locked<[CleanupProgress]>([])
        let result = try engine.cleaner.execute(plan, mode: .delete, rescanAfter: false) { item in progress.withValue { $0.append(item) } }
        #expect(result.items.first?.status == .succeeded)
        #expect(!FileStat.exists(fixture.path("cache")))
        let last = progress.withValue { $0.last { $0.filesDone > 0 } }
        // 分母改成文件 + 目录：30 个文件 + 3 个子目录 + cache 本身。
        #expect(last?.filesTotal == 34)
        #expect((last?.filesDone ?? 0) >= 34)
        #expect((last?.filesDone ?? 0) <= (last?.filesTotal ?? 0))
        #expect(result.run.isRunning == false)
    }
}

@Suite struct UndeletableDirectoryTests {
    /// 父目录不可写时，目录本身删不掉但内容能清空：算成功，目录保留。
    @Test func emptiedButUndeletableDirectoryCountsAsSuccess() throws {
        let fixture = try Fixture()
        try fixture.write("locked/victim/a/b.bin", bytes: 5_000)
        try fixture.write("locked/victim/c.bin", bytes: 5_000)
        let parent = fixture.path("locked")
        chmod(parent, 0o555)
        defer { chmod(parent, 0o755) }
        let engine = try fixture.engine()
        let plan = CleanupPlan(title: "t", items: [PlanItem(
            id: "v", title: "victim", ruleID: nil, action: .removePath(fixture.path("locked/victim")),
            estimatedBytes: 0, risk: .review, reason: "", alwaysDelete: false
        )])
        let result = try engine.cleaner.execute(plan, mode: .delete, rescanAfter: false)
        #expect(result.items.first?.status == .succeeded, "\(result.items.first?.message ?? "")")
        #expect(FileStat.exists(fixture.path("locked/victim")))
        #expect(!FileStat.exists(fixture.path("locked/victim/c.bin")))
        #expect(result.items.first?.message?.contains("目录本身") == true)
    }
}
