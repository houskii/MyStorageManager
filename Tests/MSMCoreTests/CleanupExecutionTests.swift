import Foundation
import Testing
@testable import MSMCore

struct CleanupExecutionTests {
    @Test func customAISelectionIsCheckedAgainBeforeDeletion() async throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        let log = try fx.write("selected/old.log", bytes: 123)
        let keep = try fx.write("selected/protected.log", bytes: 55)
        let dir = fx.path("selected")
        var rule = CleanupRule(id: "custom.test", title: "logs", ecosystem: "test", category: .custom,
                               risk: .review, summary: "", recovery: "", target: .paths([dir]), isCustom: true)
        rule.cleanupMode = .delete
        rule.cleanupInstruction = "只删日志"
        try engine.updateConfig { $0.customRules = [rule]; $0.protectedPaths = [keep] }
        let source = engine.rules.plan(from: [engine.rules.evaluate(rule)])
        #expect(source.items.count == 1)
        #expect(throws: MSMError.self) { try engine.cleaner.execute(source, rescanAfter: false) }

        func selectAll() async throws -> CleanupPlan {
            try await AICleanup.plan(source, config: engine.config) { prompt in
                let line = try #require(prompt.split(separator: "\n").last)
                let groups = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [[String: Any]])
                let rows = try #require(groups.first?["candidates"] as? [[String: Any]])
                #expect(rows.count == 1)
                let id = try #require(rows.first?["id"] as? String)
                return "[\"\(id)\"]"
            }
        }

        let stale = try await selectAll()
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: log), options: .atomic)
        #expect(throws: MSMError.self) { try engine.cleaner.execute(stale, rescanAfter: false) }
        #expect(FileStat.exists(log))
        let fresh = try await selectAll()
        let result = try engine.cleaner.execute(fresh, rescanAfter: false)
        #expect(result.items.first?.action == "delete")
        #expect(!FileStat.exists(log))
        #expect(FileStat.exists(keep))
        #expect(FileStat.exists(dir))
    }

    @Test func parentRemovalAndCommandRespectUserProtection() throws {
        let fx = try Fixture()
        let engine = try fx.engine()
        let path = try fx.write("cache/protected", bytes: 1)
        try engine.updateConfig { $0.protectedPaths = [path] }
        let command = CommandTarget(executable: "/usr/bin/touch", arguments: [fx.path("started")], measurePaths: [fx.path("cache")])
        let actions: [PlanAction] = [.removePath(fx.path("cache")), .command(command)]
        let items = actions.map { PlanItem(id: $0.kind, title: "", ruleID: nil, action: $0, estimatedBytes: 0,
                                           risk: .review, reason: "", alwaysDelete: true) }
        let result = try engine.cleaner.execute(CleanupPlan(title: "", items: items), rescanAfter: false)
        #expect(result.items.map(\.status) == [.skipped, .skipped])
        #expect(FileStat.exists(path))
        #expect(!FileStat.exists(fx.path("started")))
    }
}
