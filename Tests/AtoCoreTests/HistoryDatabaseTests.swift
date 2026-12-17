import SQLite3
import XCTest
@testable import AtoCore

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ epoch: Int) { value = Date(timeIntervalSince1970: TimeInterval(epoch)) }
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
    func set(epoch: Int) { now = Date(timeIntervalSince1970: TimeInterval(epoch)) }
}

final class HistoryDatabaseTests: XCTestCase {
    /// An hour-aligned Unix timestamp, also aligned to 5 minutes and 1 minute.
    private let base = 1_800_000_000
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HistoryDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private var dbURL: URL { dir.appendingPathComponent("history.sqlite") }

    private func makeDB(clock: TestClock) -> HistoryDatabase {
        HistoryDatabase(url: dbURL, now: { clock.now })
    }

    private func bucket(_ ts: Int, _ values: [HistoryMetric: (Double, Int)]) -> MetricBucket {
        MetricBucket(
            ts: ts,
            means: values.mapValues { $0.0 },
            counts: values.mapValues { $0.1 }
        )
    }

    func testWriteThenReadTier1() async {
        let clock = TestClock(base + 600)
        let db = makeDB(clock: clock)
        await db.write([
            bucket(base, [.cpu: (12.5, 60), .memory: (40, 60)]),
            bucket(base + 60, [.cpu: (20, 30)])
        ])
        let rows = await db.rows(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(rows, [
            HistoryRow(ts: base, values: [.cpu: 12.5, .memory: 40]),
            HistoryRow(ts: base + 60, values: [.cpu: 20])
        ])
        let inner = await db.rows(tier: .minute, from: base + 1, through: base + 59)
        XCTAssertTrue(inner.isEmpty)
        await db.close()
    }

    func testRewriteSameMinuteMerges() async {
        let clock = TestClock(base + 600)
        let db = makeDB(clock: clock)
        await db.write([bucket(base, [.cpu: (10, 1)])])
        await db.write([bucket(base, [.cpu: (40, 3)])])
        let rows = await db.rows(tier: .minute, from: base, through: base)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.values[.cpu] ?? 0, 32.5, accuracy: 1e-9)
        await db.close()
    }

    func testRollupTier2AndTier3() async {
        let clock = TestClock(base + 3600)
        let db = makeDB(clock: clock)
        let cpus: [Double] = [10, 20, 30, 40, 50]
        await db.write(cpus.enumerated().map { i, v in bucket(base + i * 60, [.cpu: (v, 60)]) })

        var t2 = await db.rows(tier: .fiveMinutes, from: base, through: base + 3600)
        XCTAssertEqual(t2.map(\.ts), [base])
        XCTAssertEqual(t2.first?.values[.cpu] ?? 0, 30, accuracy: 1e-9)
        var t3 = await db.rows(tier: .hour, from: base, through: base + 3600)
        XCTAssertEqual(t3.map(\.ts), [base])
        XCTAssertEqual(t3.first?.values[.cpu] ?? 0, 30, accuracy: 1e-9)

        // A later 5-minute bucket leaves the first alone and re-weights the hour by source counts.
        await db.write([bucket(base + 300, [.cpu: (90, 60)])])
        t2 = await db.rows(tier: .fiveMinutes, from: base, through: base + 3600)
        XCTAssertEqual(t2.map(\.ts), [base, base + 300])
        XCTAssertEqual(t2[0].values[.cpu] ?? 0, 30, accuracy: 1e-9)
        XCTAssertEqual(t2[1].values[.cpu] ?? 0, 90, accuracy: 1e-9)
        t3 = await db.rows(tier: .hour, from: base, through: base + 3600)
        XCTAssertEqual(t3.count, 1)
        XCTAssertEqual(t3[0].values[.cpu] ?? 0, (30.0 * 300 + 90.0 * 60) / 360, accuracy: 1e-9)
        await db.close()
    }

    func testRollupCountIsSumOfSourceCounts() async {
        // Re-writing a tier-2 bucket's minute must weight by the tier-1 counts, which sum to 300.
        let clock = TestClock(base + 3600)
        let db = makeDB(clock: clock)
        await db.write((0..<5).map { bucket(base + $0 * 60, [.cpu: (Double($0) * 10 + 10, 60)]) })
        // One more sample at 100 in minute 0: tier-1 mean becomes (10*60 + 100)/61, n 61.
        await db.write([bucket(base, [.cpu: (100, 1)])])
        let t2 = await db.rows(tier: .fiveMinutes, from: base, through: base)
        let weightedSum: Double = 10 * 60 + 100 + 140 * 60
        let expected: Double = weightedSum / 301
        XCTAssertEqual(t2.first?.values[.cpu] ?? 0, expected, accuracy: 1e-9)
        await db.close()
    }

    func testPruneExpiredPerTier() async {
        let clock = TestClock(base + 600)
        let db = makeDB(clock: clock)
        await db.write([bucket(base, [.cpu: (50, 10)])])

        // 25 h later: tier 1 gone, tiers 2 and 3 kept.
        clock.set(epoch: base + 25 * 3600)
        await db.write([bucket(base + 25 * 3600, [.cpu: (1, 1)])])
        var t1 = await db.rows(tier: .minute, from: base, through: base)
        var t2 = await db.rows(tier: .fiveMinutes, from: base, through: base)
        var t3 = await db.rows(tier: .hour, from: base, through: base)
        XCTAssertTrue(t1.isEmpty)
        XCTAssertEqual(t2.count, 1)
        XCTAssertEqual(t3.count, 1)

        // 8 days later: tier 2 gone, tier 3 kept.
        clock.set(epoch: base + 8 * 86_400)
        await db.write([bucket(base + 8 * 86_400, [.cpu: (1, 1)])])
        t2 = await db.rows(tier: .fiveMinutes, from: base, through: base)
        t3 = await db.rows(tier: .hour, from: base, through: base)
        XCTAssertTrue(t2.isEmpty)
        XCTAssertEqual(t3.count, 1)

        // 31 days later: tier 3 gone.
        clock.set(epoch: base + 31 * 86_400)
        await db.write([bucket(base + 31 * 86_400, [.cpu: (1, 1)])])
        t1 = await db.rows(tier: .minute, from: base, through: base)
        t3 = await db.rows(tier: .hour, from: base, through: base)
        XCTAssertTrue(t1.isEmpty)
        XCTAssertTrue(t3.isEmpty)
        await db.close()
    }

    func testCorruptFileIsRenamedAndReplaced() async throws {
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: dbURL)
        let clock = TestClock(base + 600)
        let db = makeDB(clock: clock)
        await db.write([bucket(base, [.cpu: (25, 5)])])

        let recovered = await db.recoveredBrokenFile
        let broken = try XCTUnwrap(recovered)
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
        XCTAssertTrue(broken.lastPathComponent.hasPrefix("history.broken-"))
        XCTAssertTrue(broken.lastPathComponent.hasSuffix(".sqlite"))
        XCTAssertEqual(broken.deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL)

        let rows = await db.rows(tier: .minute, from: base, through: base)
        XCTAssertEqual(rows, [HistoryRow(ts: base, values: [.cpu: 25])])
        await db.close()
    }

    func testHealthyFileIsNotReportedRecovered() async {
        let db = makeDB(clock: TestClock(base))
        await db.write([bucket(base, [.cpu: (1, 1)])])
        let recovered = await db.recoveredBrokenFile
        XCTAssertNil(recovered)
        await db.close()
    }

    func testReopenKeepsRows() async {
        let clock = TestClock(base + 600)
        let first = makeDB(clock: clock)
        await first.write([bucket(base, [.cpu: (10, 60), .netDown: (1000, 60)])])
        await first.close()

        let second = makeDB(clock: clock)
        let rows = await second.rows(tier: .minute, from: base, through: base)
        XCTAssertEqual(rows, [HistoryRow(ts: base, values: [.cpu: 10, .netDown: 1000])])
        let t2 = await second.rows(tier: .fiveMinutes, from: base, through: base)
        XCTAssertEqual(t2.count, 1)
        let recovered = await second.recoveredBrokenFile
        XCTAssertNil(recovered)
        await second.close()
    }

    func testReopenWithoutCloseKeepsRows() async {
        // The crash path: actor A never closes (no checkpoint); actor B must still see the rows.
        let clock = TestClock(base + 600)
        let crashed = makeDB(clock: clock)
        await crashed.write([bucket(base, [.cpu: (10, 60)]), bucket(base + 60, [.gpu: (5, 60)])])

        let reopened = makeDB(clock: clock)
        let rows = await reopened.rows(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(rows, [
            HistoryRow(ts: base, values: [.cpu: 10]),
            HistoryRow(ts: base + 60, values: [.gpu: 5])
        ])
        let recovered = await reopened.recoveredBrokenFile
        XCTAssertNil(recovered)
        await reopened.close()
        await crashed.close()
    }

    func testLockedDatabaseIsNotRenamed() async throws {
        let clock = TestClock(base + 600)
        let seed = makeDB(clock: clock)
        await seed.write([bucket(base, [.cpu: (10, 60)])])
        await seed.close()

        // Another connection holds an exclusive lock (rollback-journal mode, so readers are blocked too).
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let locker = try XCTUnwrap(raw)
        defer { sqlite3_close_v2(locker) }
        XCTAssertEqual(sqlite3_exec(locker, "PRAGMA journal_mode=DELETE", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(locker, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)

        let db = makeDB(clock: clock)
        await db.write([bucket(base + 60, [.cpu: (20, 60)])])
        let whileLocked = await db.rows(tier: .minute, from: 0, through: base + 3600)
        let recovered = await db.recoveredBrokenFile
        XCTAssertNil(recovered)
        XCTAssertTrue(whileLocked.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbURL.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("history.broken-") }, "\(names)")

        // The original rows are still in place once the lock is gone.
        XCTAssertEqual(sqlite3_exec(locker, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        let after = makeDB(clock: clock)
        let rows = await after.rows(tier: .minute, from: base, through: base)
        XCTAssertEqual(rows, [HistoryRow(ts: base, values: [.cpu: 10])])
        await after.close()
    }

    func testFailedMoveOfBrokenFileLeavesEverythingInPlace() async throws {
        let garbage = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        try garbage.write(to: dbURL)
        let wal = URL(fileURLWithPath: dbURL.path + "-wal")
        try Data("wal".utf8).write(to: wal)
        // A read-only folder: the corrupt file is detected but cannot be renamed.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)

        let db = makeDB(clock: TestClock(base))
        await db.write([bucket(base, [.cpu: (1, 1)])])
        let rows = await db.rows(tier: .minute, from: 0, through: base + 3600)
        let recovered = await db.recoveredBrokenFile
        XCTAssertNil(recovered)
        XCTAssertTrue(rows.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertEqual(try Data(contentsOf: dbURL), garbage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wal.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("history.broken-") }, "\(names)")
    }

    /// A file as the release before the charge limit wrote it: no `charge_limit` columns, version 1.
    private func writeVersion1File(percent: Double) throws {
        let columns = HistoryMetric.allCases.filter { $0 != .chargeLimit }
            .map { "\($0.column) REAL, \($0.column)_n INTEGER NOT NULL DEFAULT 0" }
            .joined(separator: ", ")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { sqlite3_close_v2(raw) }
        for sql in [
            "CREATE TABLE metric_buckets (tier INTEGER NOT NULL, ts INTEGER NOT NULL, \(columns), PRIMARY KEY (tier, ts)) WITHOUT ROWID",
            "INSERT INTO metric_buckets (tier, ts, battery_percent, battery_percent_n) VALUES (1, \(base), \(percent), 60)",
            "PRAGMA user_version = 1"
        ] {
            XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK, sql)
        }
    }

    private func scalar(_ sql: String) -> Int {
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(raw) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(raw, sql, -1, &stmt, nil), SQLITE_OK, sql)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func columnCount() -> Int { scalar("SELECT count(*) FROM pragma_table_info('metric_buckets')") }

    func testUpgradeAddsMissingColumnsAndKeepsRows() async throws {
        try writeVersion1File(percent: 77)
        let columnsBefore = columnCount()
        XCTAssertEqual(scalar("PRAGMA user_version"), 1)

        let db = makeDB(clock: TestClock(base + 600))
        await db.write([bucket(base + 60, [.batteryPercent: (70, 60), .chargeLimit: (80, 60)])])
        let rows = await db.rows(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(rows, [
            HistoryRow(ts: base, values: [.batteryPercent: 77]),
            HistoryRow(ts: base + 60, values: [.batteryPercent: 70, .chargeLimit: 80])
        ])
        await db.close()
        XCTAssertEqual(scalar("PRAGMA user_version"), 2)
        XCTAssertEqual(columnCount(), columnsBefore + 2)

        // A second open finds nothing to add and keeps what was written.
        let again = makeDB(clock: TestClock(base + 600))
        let reread = await again.rows(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(reread, rows)
        await again.close()
        XCTAssertEqual(columnCount(), columnsBefore + 2)
        XCTAssertEqual(scalar("PRAGMA user_version"), 2)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("history.broken-") }, "\(names)")
    }

    func testHalfUpgradedFileGetsItsMissingColumn() async throws {
        // An upgrade that stopped between its two ALTERs: `charge_limit` is there, `charge_limit_n` is not.
        let columns = HistoryMetric.allCases.filter { $0 != .chargeLimit }
            .map { "\($0.column) REAL, \($0.column)_n INTEGER NOT NULL DEFAULT 0" }
            .joined(separator: ", ")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        for sql in [
            "CREATE TABLE metric_buckets (tier INTEGER NOT NULL, ts INTEGER NOT NULL, \(columns), PRIMARY KEY (tier, ts)) WITHOUT ROWID",
            "ALTER TABLE metric_buckets ADD COLUMN charge_limit REAL",
            "INSERT INTO metric_buckets (tier, ts, battery_percent, battery_percent_n) VALUES (1, \(base), 77, 60)",
            "PRAGMA user_version = 1"
        ] {
            XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close_v2(raw)
        let columnsBefore = columnCount()
        XCTAssertEqual(scalar("SELECT count(*) FROM pragma_table_info('metric_buckets') WHERE name = 'charge_limit_n'"), 0)

        let db = makeDB(clock: TestClock(base + 600))
        await db.write([bucket(base + 60, [.batteryPercent: (70, 60), .chargeLimit: (80, 60)])])
        let rows = await db.rows(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(rows, [
            HistoryRow(ts: base, values: [.batteryPercent: 77]),
            HistoryRow(ts: base + 60, values: [.batteryPercent: 70, .chargeLimit: 80])
        ])
        await db.close()
        XCTAssertEqual(columnCount(), columnsBefore + 1)
        XCTAssertEqual(scalar("SELECT count(*) FROM pragma_table_info('metric_buckets') WHERE name = 'charge_limit_n'"), 1)
        XCTAssertEqual(scalar("PRAGMA user_version"), 2)
    }

    func testNewerUserVersionIsLeftAlone() async throws {
        let db = makeDB(clock: TestClock(base))
        await db.write([bucket(base, [.cpu: (1, 1)])])
        await db.close()
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "PRAGMA user_version = 3", nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(raw)

        let again = makeDB(clock: TestClock(base))
        await again.write([bucket(base + 60, [.chargeLimit: (80, 1)])])
        let rows = await again.rows(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(rows.last?.values[.chargeLimit], 80)
        await again.close()
        XCTAssertEqual(scalar("PRAGMA user_version"), 3)
    }

    func testUserVersionIsStampedOnce() async {
        let db = makeDB(clock: TestClock(base))
        await db.write([bucket(base, [.cpu: (1, 1)])])
        await db.close()
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close_v2(raw) }
        XCTAssertEqual(sqlite3_exec(raw, "PRAGMA user_version = 7", nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(raw)
        raw = nil
        let again = makeDB(clock: TestClock(base))
        await again.write([bucket(base + 60, [.cpu: (1, 1)])])
        await again.close()
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(raw, "PRAGMA user_version", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 7)
        sqlite3_finalize(stmt)
    }

    func testDeleteAllEmpties() async {
        let clock = TestClock(base + 600)
        let db = makeDB(clock: clock)
        await db.write([bucket(base, [.cpu: (10, 60)]), bucket(base + 60, [.gpu: (5, 60)])])
        await db.deleteAll()
        for tier in HistoryTier.allCases {
            let rows = await db.rows(tier: tier, from: 0, through: base + 86_400)
            XCTAssertTrue(rows.isEmpty, "tier \(tier)")
        }
        // Still usable afterwards.
        await db.write([bucket(base, [.cpu: (7, 1)])])
        let rows = await db.rows(tier: .minute, from: base, through: base)
        XCTAssertEqual(rows.count, 1)
        await db.close()
    }

    func testCreatesMissingDirectory() async {
        let nested = dir.appendingPathComponent("a/b/history.sqlite")
        let db = HistoryDatabase(url: nested, now: { Date(timeIntervalSince1970: TimeInterval(1_800_000_000)) })
        await db.write([bucket(base, [.cpu: (1, 1)])])
        let rows = await db.rows(tier: .minute, from: base, through: base)
        XCTAssertEqual(rows.count, 1)
        await db.close()
    }

    func testWriteSkipsBucketsOlderThanTierOneRetention() async {
        let now = base + 100_000
        let clock = TestClock(now)
        let db = makeDB(clock: clock)
        let stale = now - HistoryTier.minute.retentionSeconds - 3_600
        let fresh = now - 600
        await db.write([
            bucket(HistoryTier.minute.align(stale), [.cpu: (50, 10)]),
            bucket(HistoryTier.minute.align(fresh), [.cpu: (20, 10)])
        ])
        let minute = await db.rows(tier: .minute, from: 0, through: now)
        XCTAssertEqual(minute.map(\.ts), [HistoryTier.minute.align(fresh)])
        // The stale bucket must not have rebuilt a 5-minute or hourly row either.
        let five = await db.rows(tier: .fiveMinutes, from: stale - 3_600, through: stale + 3_600)
        XCTAssertTrue(five.isEmpty)
        let hour = await db.rows(tier: .hour, from: stale - 7_200, through: stale + 7_200)
        XCTAssertTrue(hour.isEmpty)
        await db.close()
    }

    func testOpenIsRetriedAfterFiveMinutes() async throws {
        let clock = TestClock(base + 600)
        // A regular file where the parent directory should be makes the first open fail.
        let blocker = dir.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let url = blocker.appendingPathComponent("history.sqlite")
        let db = HistoryDatabase(url: url, now: { clock.now })

        await db.write([bucket(base, [.cpu: (10, 5)])])
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocker.path))

        try FileManager.default.removeItem(at: blocker)
        // Within five minutes of the failed attempt: no retry, nothing stored.
        clock.set(epoch: base + 600 + 299)
        await db.write([bucket(base + 60, [.cpu: (10, 5)])])
        let early = await db.rows(tier: .minute, from: base, through: base + 120)
        XCTAssertTrue(early.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // After five minutes the open is attempted again and succeeds.
        clock.set(epoch: base + 600 + 301)
        await db.write([bucket(base + 120, [.cpu: (30, 5)])])
        let later = await db.rows(tier: .minute, from: base, through: base + 180)
        XCTAssertEqual(later, [HistoryRow(ts: base + 120, values: [.cpu: 30])])
        await db.close()
    }
}
