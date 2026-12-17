import SQLite3
import XCTest
@testable import AtoCore

final class AppUsageTests: XCTestCase {
    /// An hour-aligned Unix timestamp, also aligned to 5 minutes and 1 minute.
    private let base = 1_800_000_000
    private var dir: URL!
    private var dbURL: URL { dir.appendingPathComponent("history.sqlite") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppUsageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func app(_ name: String, _ value: Double) -> AppUsage { AppUsage(key: "proc:\(name)", name: name, value: value) }

    private func group(pid: Int32, name: String, bundle: String? = nil, cpu: Double, memory: UInt64 = 0) -> ProcessGroup {
        ProcessGroup(id: bundle ?? ProcessGroup.standaloneID(pid: pid), displayName: name, bundlePath: bundle,
                     bundleIdentifier: nil, primaryPID: pid, uid: 501, memberCount: 1, cpuPercent: cpu, memoryBytes: memory)
    }

    private func bucket(_ ts: Int, samples: Int = 6, cpu: [AppUsage], memory: [AppUsage] = []) -> MetricBucket {
        MetricBucket(ts: ts, means: [.cpu: 50], counts: [.cpu: 60],
                     usage: AppUsageBucket(ts: ts, samples: samples, apps: [.cpu: cpu, .memory: memory].filter { !$0.value.isEmpty }))
    }

    private func database(at epoch: Int) -> HistoryDatabase {
        HistoryDatabase(url: dbURL, now: { Date(timeIntervalSince1970: TimeInterval(epoch)) })
    }

    private func count(_ table: String) throws -> Int {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: Lists

    func testCPUIsAShareOfTheWholeMac() {
        let lists = AppUsageKind.lists(groups: [group(pid: 1, name: "Chrome", bundle: "/Applications/Chrome.app", cpu: 400)], cores: 8)
        XCTAssertEqual(lists[.cpu], [AppUsage(key: "/Applications/Chrome.app", name: "Chrome", value: 50)])
        XCTAssertEqual(lists[.cpu]?.first?.bundlePath, "/Applications/Chrome.app")
    }

    func testProcessesOutsideAppsMergeByNameNotPID() {
        let lists = AppUsageKind.lists(
            groups: [group(pid: 10, name: "node", cpu: 80), group(pid: 99, name: "node", cpu: 40)], cores: 1)
        XCTAssertEqual(lists[.cpu], [app("node", 120)])
        XCTAssertNil(lists[.cpu]?.first?.bundlePath)
    }

    func testTinyUsersAreLeftOut() {
        let lists = AppUsageKind.lists(groups: [group(pid: 1, name: "idle", cpu: 0.05, memory: 1_000)], cores: 8)
        XCTAssertEqual(lists[.cpu] ?? [], [])
        XCTAssertEqual(lists[.memory] ?? [], [])
    }

    func testUsageSpanAcrossAPauseIsRejected() {
        XCTAssertFalse(ProcessSampler.isUsableUsageSpan(0))
        XCTAssertTrue(ProcessSampler.isUsableUsageSpan(10))
        XCTAssertFalse(ProcessSampler.isUsableUsageSpan(3600))
    }

    func testPopoverPassesDoNotDisturbTheUsageBaseline() throws {
        let sampler = ProcessSampler()
        XCTAssertNil(sampler.sampleUsage())
        let end = Date().addingTimeInterval(0.6)
        var x = 0.0
        while Date() < end { x += sin(x + 1) }
        XCTAssertTrue(x.isFinite)
        // Two passes right before the read would leave a shared baseline almost no time.
        _ = sampler.sample()
        _ = sampler.sample()
        let usage = try XCTUnwrap(sampler.sampleUsage())
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        let own = try XCTUnwrap(usage[.cpu]?.first { $0.name.contains("xctest") }?.value) * cores
        XCTAssertGreaterThan(own, 40)
    }

    // MARK: Minute averages

    func testAppMissingFromASampleCountsAsZero() {
        var acc = HistoryAccumulator()
        let start = Date(timeIntervalSince1970: TimeInterval(base))
        _ = acc.add([.cpu: 50], usage: [.cpu: [app("a", 60)]], at: start)
        _ = acc.add([.cpu: 50], at: start.addingTimeInterval(5))
        _ = acc.add([.cpu: 50], usage: [.cpu: [app("b", 20)]], at: start.addingTimeInterval(10))
        let usage = acc.drain()?.usage
        XCTAssertEqual(usage?.samples, 2)
        XCTAssertEqual(usage?.apps[.cpu], [app("a", 30), app("b", 10)])
    }

    func testOnlyTheTopFiveAreKept() {
        var acc = HistoryAccumulator()
        let apps = (1...9).map { app("p\($0)", Double($0)) }
        _ = acc.add([.cpu: 50], usage: [.cpu: apps], at: Date(timeIntervalSince1970: TimeInterval(base)))
        XCTAssertEqual(acc.drain()?.usage?.apps[.cpu]?.map(\.name), ["p9", "p8", "p7", "p6", "p5"])
    }

    // MARK: Database

    func testRollUpWeighsIdleMinutes() async {
        let db = database(at: base + 600)
        await db.write([
            bucket(base, cpu: [app("build", 90)], memory: [app("build", 1e9)]),
            bucket(base + 60, cpu: [], memory: [app("build", 1e9)])
        ])
        for tier in [HistoryTier.fiveMinutes, .hour] {
            let usage = await db.appUsage(tier: tier, from: base, through: base)
            XCTAssertEqual(usage.first?.samples, 12)
            XCTAssertEqual(usage.first?.apps[.cpu], [app("build", 45)])
            XCTAssertEqual(usage.first?.apps[.memory], [app("build", 1e9)])
        }
        await db.close()
    }

    func testTwoHalvesOfAMinuteAreCombined() async {
        let db = database(at: base + 60)
        await db.write([bucket(base, samples: 1, cpu: [app("a", 80)])])
        await db.write([bucket(base, samples: 3, cpu: [app("a", 40)])])
        let usage = await db.appUsage(tier: .minute, from: base, through: base)
        XCTAssertEqual(usage, [AppUsageBucket(ts: base, samples: 4, apps: [.cpu: [app("a", 50)]])])
        await db.close()
    }

    func testNamesWithQuotesAndNonASCIISurvive() async {
        let db = database(at: base + 60)
        let name = "Trình \"duyệt\"; DROP TABLE apps; -- 🦊"
        await db.write([bucket(base, cpu: [app(name, 80)])])
        let usage = await db.appUsage(tier: .minute, from: base, through: base)
        XCTAssertEqual(usage.first?.apps[.cpu], [app(name, 80)])
        await db.close()
    }

    func testDatabaseFromBeforeAppUsageKeepsItsRows() async throws {
        let old = database(at: base + 60)
        await old.write([MetricBucket(ts: base, means: [.cpu: 33], counts: [.cpu: 60])])
        await old.close()
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP TABLE apps; DROP TABLE app_usage;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        let db = database(at: base + 120)
        await db.write([bucket(base + 60, cpu: [app("a", 10)])])
        let rows = await db.rows(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(rows.map { $0.values[.cpu] }, [33, 50])
        let usage = await db.appUsage(tier: .minute, from: base, through: base + 60)
        XCTAssertEqual(usage.map(\.ts), [base + 60])
        let moved = await db.recoveredBrokenFile
        XCTAssertNil(moved)
        await db.close()
    }

    func testDeleteAllRemovesAppNames() async throws {
        let db = database(at: base + 60)
        await db.write([bucket(base, cpu: [app("secret", 10)])])
        await db.deleteAll()
        await db.close()
        XCTAssertEqual(try count("apps"), 0)
        XCTAssertEqual(try count("app_usage"), 0)
    }

    func testNamesGoOnceTheirLastBucketExpires() async throws {
        let first = database(at: base + 60)
        await first.write([bucket(base, cpu: [app("old", 10)])])
        await first.close()
        let later = base + HistoryTier.hour.retentionSeconds + 7200
        let db = database(at: later)
        await db.write([bucket(later, cpu: [app("new", 10)])])
        await db.close()
        XCTAssertEqual(try count("apps"), 1)
    }

    // MARK: Chart marks

    func testAppMarksLineUpWithTheChart() {
        // 1440 one-minute slots fold into 288 marks of 5.
        let now = Date(timeIntervalSince1970: TimeInterval(base + 30))
        let peak = base - 180 * 60
        let rows = [HistoryRow(ts: peak, values: [.cpu: 90])]
        let slots = HistorySlots.align(rows: rows, metric: .cpu, tier: .minute, slotCount: 1440, now: now)
        let marks = HistorySlots.downsample(slots, maxMarks: HistorySlots.maxChartMarks)
        let apps = HistorySlots.appMarks(
            [AppUsageBucket(ts: peak, samples: 6, apps: [.cpu: [app("a", 70)]])],
            tier: .minute, slotCount: 1440, maxMarks: HistorySlots.maxChartMarks, now: now)[.cpu] ?? []
        XCTAssertEqual(apps.count, marks.count)
        XCTAssertEqual(apps.firstIndex { !$0.isEmpty }, marks.firstIndex { $0 != nil })
    }

    func testPinnedMomentAndItsValueStayPutAsTheWindowMoves() {
        for (tier, slots) in [(HistoryTier.minute, 1440), (.fiveMinutes, 2016), (.hour, 720)] {
            let group = HistorySlots.groupSize(count: slots, maxMarks: HistorySlots.maxChartMarks)
            let spike = base - 3 * 3600
            func read(_ minutes: Int) -> (marks: [Double?], end: Date) {
                let now = Date(timeIntervalSince1970: TimeInterval(base + minutes * 60 + 20))
                let end = HistorySlots.windowEnd(now: now, tier: tier, group: group)
                let last = tier.align(Int(now.timeIntervalSince1970))
                let rows = stride(from: last - (slots - 1) * tier.bucketSeconds, through: last, by: tier.bucketSeconds)
                    .map { HistoryRow(ts: $0, values: [.cpu: $0 == spike ? 100 : 10]) }
                return (HistorySlots.downsample(
                    HistorySlots.align(rows: rows, metric: .cpu, tier: tier, slotCount: slots, now: end),
                    maxMarks: HistorySlots.maxChartMarks), end)
            }
            let first = read(0)
            let pinned = first.marks.firstIndex { ($0 ?? 0) > 10 }!
            let count = first.marks.count
            let time = HistorySlots.markDate(index: pinned, marks: count, tier: tier, group: group, end: first.end)
            for minutes in 0...400 {
                let later = read(minutes)
                let index = HistorySlots.movedMark(pinned, marks: count, tier: tier, group: group, from: first.end, to: later.end)!
                XCTAssertEqual(later.marks[index], first.marks[pinned], "\(tier) after \(minutes) min")
                XCTAssertEqual(HistorySlots.markDate(index: index, marks: count, tier: tier, group: group, end: later.end), time)
            }
        }
        let end = Date(timeIntervalSince1970: TimeInterval(base))
        XCTAssertNil(HistorySlots.movedMark(0, marks: 288, tier: .minute, group: 5, from: end, to: end + 300))
    }

    func testCutOffProcessNamesAreCompleted() {
        XCTAssertEqual(ProcessSampler.fullName(procName: "com.apple.Virtualization.Virtua", executable: "com.apple.Virtualization.VirtualMachine"),
                       "com.apple.Virtualization.VirtualMachine")
        XCTAssertEqual(ProcessSampler.fullName(procName: "a worker that gave itself a name", executable: "python3.11"),
                       "a worker that gave itself a name")
        XCTAssertEqual(ProcessSampler.fullName(procName: "", executable: "tool"), "tool")
    }

    @MainActor
    func testRecorderServesAppsAlignedToMarks() async {
        let store = FakeHistoryStore()
        await store.setStoredRows([HistoryRow(ts: base, values: [.cpu: 70])])
        await store.setStoredUsage([AppUsageBucket(ts: base, samples: 6, apps: [.cpu: [app("a", 60)]])])
        let now = Date(timeIntervalSince1970: TimeInterval(base + 5))
        let recorder = HistoryRecorder(store: store, now: { now })
        XCTAssertTrue(recorder.topApps(.cpu, range: .week).isEmpty)
        _ = recorder.marks(.cpu, range: .week, maxMarks: HistorySlots.maxChartMarks)
        await recorder.waitForPendingLoads()
        let marks = recorder.marks(.cpu, range: .week, maxMarks: HistorySlots.maxChartMarks)
        let apps = recorder.topApps(.cpu, range: .week)
        XCTAssertEqual(apps.count, marks.count)
        XCTAssertEqual(apps.last, [app("a", 60)])
        XCTAssertEqual(marks.last, 70)
        await recorder.deleteAll()
        XCTAssertTrue(recorder.topApps(.cpu, range: .week).isEmpty)
    }
}
