import Foundation
import Testing
@testable import MSMCore

struct DiskPatrolTests {
    @Test func scheduleRespectsRecentScansAndFailures() throws {
        let legacy = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        var preferences = legacy.patrol
        #expect(!preferences.autoAI)
        #expect(!preferences.due(lastAttempt: nil, lastScan: nil))
        preferences.intervalHours = 6
        let now = Date()
        #expect(preferences.due(lastAttempt: nil, lastScan: nil))
        #expect(!preferences.due(lastAttempt: now, lastScan: nil))
        #expect(!preferences.due(lastAttempt: nil, lastScan: now))
        #expect(preferences.due(lastAttempt: nil, lastScan: now.addingTimeInterval(-21600), now: now))
    }

    @Test func watchGrowthAndPrompt() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        let root = fixture.path("tree")
        try engine.updateConfig { $0.fullIndexPaths = [root] }
        try fixture.write("tree/private-project/a", bytes: 100_000)
        try fixture.write("tree/focus/b", bytes: 50_000)
        _ = try engine.scanner.scan(path: root)
        var preferences = PatrolPreferences()
        preferences.minimumMB = 1
        preferences.watch = fixture.path("tree/focus")
        let first = try DiskPatrol(engine: engine, report: engine.reports.report(root: root), preferences: preferences)
        #expect(first.findings.first?.reason == "关注目录")
        #expect(first.usedDelta == nil)
        #expect(!first.findings.contains { $0.reason == "快照新增" })
        try fixture.write("tree/private-project/c", bytes: 2_000_000)
        _ = try engine.scanner.scan(path: root, forceFull: true)
        let second = try DiskPatrol(engine: engine, report: engine.reports.report(root: root), preferences: preferences)
        #expect(second.findings.contains { $0.path.hasSuffix("private-project") && $0.reason == "较上次增长" })
        let prompt = second.prompt(instructions: "保留开发环境")
        #expect(prompt.contains("保留开发环境"))
        #expect(!prompt.contains(root))
        #expect(!prompt.contains("private-project"))
        #expect(!prompt.contains("focus"))
        #expect(Set(second.findings.map(\.id)).count == second.findings.count)
    }
}

extension DiskPatrolTests {
    @Test func dailyScheduleSkipsEarlierSlotsAndRunsAtMostOnce() throws {
        var prefs = PatrolPreferences()
        prefs.dailyHour = 3
        let now = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 3)))
        #expect(!prefs.due(lastAttempt: nil, lastScan: nil, now: now.addingTimeInterval(-1)))
        #expect(prefs.due(lastAttempt: nil, lastScan: nil, now: now))
        #expect(prefs.due(lastAttempt: nil, lastScan: now.addingTimeInterval(-60), now: now.addingTimeInterval(3_600)))
        #expect(!prefs.due(lastAttempt: now, lastScan: nil, now: now.addingTimeInterval(60)))
        #expect(!prefs.due(lastAttempt: nil, lastScan: now, now: now.addingTimeInterval(3600)))
        #expect(prefs.due(lastAttempt: now, lastScan: now, now: now.addingTimeInterval(86_400)))
    }

    @Test func advicePinsTheFourQueriesAndDoesNotExportPaths() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        let root = fixture.path("drive")
        let folder = fixture.path("drive/private-project")
        try fixture.write("drive/private-project/private-name", bytes: 8_192)
        try engine.updateConfig { $0.fullIndexPaths = [root] }
        let first = try engine.scanner.scan(path: root)
        let initial = try DiskAdvice.read(root: root, engine: engine)
        #expect(initial.warnings.contains("missing_baseline"))
        #expect(initial.evidence.allSatisfy { $0.deltaBytes == nil })
        let store = engine.cleanups
        for _ in 0..<2 {
            let id = try store.beginRun(title: "hidden", source: "msm", mode: .trash, volumeFree: 10, estimated: 0, sessionBefore: nil)
            try store.addItem(CleanupItemRecord(run: id, seq: 0, path: folder, ruleID: "private-rule", kind: "path", action: "trash",
                           bytesBefore: 100, bytesAfter: 20, status: .succeeded, message: nil, detail: nil, type: "dir"))
            try store.finishRun(id: id, finishedAt: Date(), volumeFree: 10, measuredBefore: 100, measuredAfter: 20,
                                succeeded: 1, failed: 0, skipped: 0, sessionAfter: nil)
        }
        try fixture.append("drive/private-project/private-name", bytes: 65_536)
        let last = try engine.scanner.scan(path: root, forceFull: true)
        let advice = try DiskAdvice.read(root: root, engine: engine)
        #expect(advice.from == first.session?.id)
        #expect(advice.session.id == last.session?.id)
        #expect(advice.runID == 2)
        #expect(advice.queries.map { $0[0] } == ["ls","diff","history","habits"])
        #expect(!advice.prompt.contains(root))
        #expect(!advice.prompt.contains("private-"))
        #expect(!advice.prompt.contains("hidden"))
        #expect(advice.prompt.contains("共移除 160 B"))
        #expect(advice.resolve("[P1]").contains("private-project"))
        #expect(advice.suggestions.count == 1)
        #expect(advice.suggestions.first?.suggestion.contains("保留期") == true)
        #expect(try engine.sessions.sessions().count == 2)
    }

    @Test func smallDirectoryCrossingThresholdIsNotNewGrowth() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        let root = fixture.path("disk")
        try fixture.write("disk/old/file", bytes: 8_192)
        _ = try engine.scanner.scan(path: root)
        try fixture.append("disk/old/file", bytes: 2_000_000)
        _ = try engine.scanner.scan(path: root, forceFull: true)
        let analysis = try DiskAdvice.read(root: root, engine: engine)
        #expect(analysis.warnings.contains("not_indexed"))
        #expect(analysis.evidence.first?.bytes != nil)
        #expect(analysis.evidence.first?.deltaBytes == nil)
    }
}
