import Foundation
import Testing
@testable import MSMCore

struct StorageUsageTests {
    @Test func countsAllRootsBeyondRecentListAndSeparatesDiskFromPages() throws {
        let fixture = try Fixture()
        let store = try Store(paths: AppPaths(root: fixture.dataDir))
        let sessions = SessionStore(store: store)
        let db = store.db
        try db.execute("""
        WITH RECURSIVE numbers(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM numbers WHERE n<205)
        INSERT INTO session(root,started_at,finished_at,mode)
        SELECT CASE n%2 WHEN 0 THEN '/a' ELSE '/b' END, n, n, 'full' FROM numbers;
        INSERT INTO spath(path) VALUES('/a/b');
        """)
        #expect(try sessions.sessions().count == 200)
        let report = try sessions.storageUsageReport()
        #expect(report.snapshotCount == 205)
        let allocated = try ["", "-wal", "-shm"].map { suffix in
            try #require(FileStat.lstat(store.paths.database + suffix)?.allocatedBytes)
        }
        #expect(report.diskBytes == allocated.reduce(0, +))
        #expect(report.mainBytes == allocated[0])
        #expect(report.logBytes == allocated[1])
        #expect(report.sharedMemoryBytes == allocated[2])

        let legacy = try sessions.storageUsage()
        #expect(legacy["快照数据"] == report.pageBytes[.snapshot])
        #expect(legacy["共享路径与索引"] == report.pageBytes[.paths])
        #expect(legacy["目录与大文件缓存"] == report.pageBytes[.cache])
        let snapshot = try #require(try db.scalarInt("""
        SELECT SUM(pgsize) FROM dbstat WHERE name IN (
          SELECT name FROM sqlite_master WHERE tbl_name IN ('session','snapshot','snapshot_version','snapshot_index','spath')
        )
        """))
        #expect(report.snapshotBytes == snapshot)
        #expect(report.pageBytes.values.reduce(0, +) == report.logicalBytes)
        #expect(try #require(report.pageBytes[.cache]) > 0)
        #expect(try #require(report.pageBytes[.paths]) > 0)
    }

    @Test func unavailableTableStatisticsDoNotInventSizes() throws {
        let fixture = try Fixture()
        let store = try Store(paths: AppPaths(root: fixture.dataDir))
        // 仅在这个连接中遮蔽 dbstat，模拟 SQLite 不提供可用的分表统计。
        try store.db.execute("CREATE TEMP TABLE dbstat(unavailable INT)")
        let sessions = SessionStore(store: store)
        let report = try sessions.storageUsageReport()
        #expect(report.snapshotCount == 0)
        #expect(try #require(report.diskBytes) > 0)
        #expect(report.snapshotBytes == nil)
        #expect(report.pageBytes[.other] == nil)
        #expect(report.pageBytes[.cache] == nil)
        #expect(try sessions.storageUsage()["快照数据"] == nil)
    }
}
