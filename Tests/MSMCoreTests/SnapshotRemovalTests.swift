import Foundation
@testable import MSMCore
import Testing

struct SnapshotRemovalTests {
    @Test func deletingLatestPreservesEarlierAndNewScan() throws {
        let f = try Fixture(), e = try f.engine(), root = f.path("tree")
        let path = try f.write("tree/dir/a", bytes: 1_500_000)
        let first = try #require(try e.scanner.scan(path: root).session)
        let old = try #require(try e.sessions.fileEntries(of: first.id)[path])
        try f.append("tree/dir/a", bytes: 2_000_000)
        let last = try #require(try e.scanner.scan(path: root, forceFull: true).session)
        try e.store.db.run("""
            INSERT INTO cleanup_run(started_at, finished_at, title, deletion_mode, session_before, session_after)
            VALUES(1, 2, 'retained', 'trash', ?, ?)
            """, [first.id, last.id])
        try e.sessions.deleteSnapshots(.one(last))
        #expect(try e.sessions.latest(root: root) == first)
        #expect(try e.sessions.fileEntries(of: first.id)[path] == old)
        #expect(try e.store.db.scalarInt("SELECT session_before FROM cleanup_run WHERE session_after IS NULL") == first.id)
        let next = try #require(try e.scanner.scan(path: root, forceFull: true).session)
        #expect(try #require(try e.sessions.fileEntries(of: next.id)[path]).bytes > old.bytes)
        #expect(throws: MSMError.self) { try e.sessions.deleteSnapshots(.one(last)) }
        #expect(try e.sessions.latest(root: root) == next)
    }

    @Test func allCoversEveryRootPreservingFilesCacheAndHistory() throws {
        let f = try Fixture(), e = try f.engine(), db = e.store.db
        let path = try f.write("tree/dir/a", bytes: 1_500_000)
        try f.write("other/b", bytes: 200)
        let one = try #require(try e.scanner.scan(path: f.path("tree")).session)
        let two = try #require(try e.scanner.scan(path: f.path("other")).session)
        try db.run("""
            INSERT INTO cleanup_run(started_at, finished_at, title, deletion_mode, session_before, session_after)
            VALUES(1, 2, 'retained', 'trash', ?, ?)
            """, [one.id, two.id])
        try db.execute("""
            WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<201)
            INSERT INTO session(root, started_at, finished_at, mode) SELECT 'fixture', n, n, 'full' FROM seq;
            """)
        let sessions = try e.sessions.sessions(limit: -1)
        #expect(sessions.count == 203)
        #expect(throws: MSMError.self) { try e.sessions.deleteSnapshots(.all([two, one])) }
        #expect(try e.sessions.sessions(limit: -1) == sessions)
        try e.sessions.deleteSnapshots(.all(sessions))
        for table in ["session", "snapshot_index", "snapshot_version", "snapshot", "spath"] {
            #expect(try db.scalarInt("SELECT count(*) FROM \(table)") == 0)
        }
        #expect(try db.scalarInt("SELECT count(*) FROM cleanup_run WHERE session_before IS NULL AND session_after IS NULL") == 1)
        #expect(try e.cache.roots().count == 2)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)).count == 1_500_000)
        let next = try #require(try e.scanner.scan(path: one.root).session)
        #expect(try e.sessions.fileEntries(of: next.id)[path] != nil)
    }

    @Test func scanningAndCleanupPreventDeletion() throws {
        let f = try Fixture(), e = try f.engine()
        try f.write("tree/a", bytes: 128)
        let one = try #require(try e.scanner.scan(path: f.path("tree")).session)
        let fd = open(e.paths.database + ".scan.lock", O_RDWR)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: MSMError.self) { try e.sessions.deleteSnapshots(.one(one)) }
        try #require(flock(fd, LOCK_UN) == 0)
        try e.store.db.execute("INSERT INTO cleanup_run(started_at,title,deletion_mode) VALUES(1,'busy','trash')")
        #expect(throws: MSMError.self) { try e.sessions.deleteSnapshots(.all([one])) }
        #expect(try e.sessions.sessions() == [one])
    }

    @Test func errorsRollBackDeletion() throws {
        let f = try Fixture(), e = try f.engine()
        let path = try f.write("tree/a", bytes: 1_500_000)
        let one = try #require(try e.scanner.scan(path: f.path("tree")).session)
        try e.store.db.execute("""
            CREATE TEMP TRIGGER reject_delete BEFORE DELETE ON session BEGIN SELECT RAISE(ABORT, 'test'); END;
            """)
        for removal in [SnapshotRemoval.one(one), .all([one])] {
            #expect(throws: (any Error).self) { try e.sessions.deleteSnapshots(removal) }
            #expect(try e.sessions.fileEntries(of: one.id)[path] != nil)
            #expect(try e.sessions.sessions() == [one])
        }
    }
}
