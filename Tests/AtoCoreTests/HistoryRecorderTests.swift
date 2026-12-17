import XCTest
import SettingsKit
@testable import AtoCore

actor FakeHistoryStore: HistoryStoring {
    private(set) var writes: [[MetricBucket]] = []
    private(set) var closed = false
    private(set) var deleted = false
    private(set) var rowCalls: [(tier: HistoryTier, from: Int, through: Int)] = []
    var storedRows: [HistoryRow] = []
    var storedUsage: [AppUsageBucket] = []
    /// Lets a test hold a `rows` call open to prove a second load does not start behind it.
    var rowsDelay: Duration?

    /// Lets a test hold `deleteAll` open so a read can slip in before the wipe.
    var deleteDelay: Duration?

    func setRowsDelay(_ delay: Duration?) { rowsDelay = delay }
    func setDeleteDelay(_ delay: Duration?) { deleteDelay = delay }
    func setStoredRows(_ rows: [HistoryRow]) { storedRows = rows }
    func setStoredUsage(_ usage: [AppUsageBucket]) { storedUsage = usage }

    func write(_ buckets: [MetricBucket]) async { writes.append(buckets) }
    func rows(tier: HistoryTier, from: Int, through: Int) async -> [HistoryRow] {
        rowCalls.append((tier, from, through))
        // The read sees the rows as they are when it starts, like a query that is already running.
        let snapshot = storedRows.filter { $0.ts >= from && $0.ts <= through }
        if let rowsDelay { try? await Task.sleep(for: rowsDelay) }
        return snapshot
    }
    func appUsage(tier: HistoryTier, from: Int, through: Int) async -> [AppUsageBucket] {
        storedUsage.filter { $0.ts >= from && $0.ts <= through }
    }
    func deleteAll() async {
        if let deleteDelay { try? await Task.sleep(for: deleteDelay) }
        deleted = true
        storedRows = []
    }
    func close() async { closed = true }
}

private final class RecorderClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 0)
    func set(_ epoch: Int) { now = Date(timeIntervalSince1970: TimeInterval(epoch)) }
}

@MainActor
final class HistoryRecorderTests: XCTestCase {
    /// 2024-01-01 12:00:00 UTC.
    private let noon = 1_704_110_400

    private func snapshot(cpu: Double = 40, gpu: Double = 10) -> TelemetrySnapshot {
        var s = TelemetrySnapshot()
        s.cpu.totalPercent = cpu
        s.gpu.utilizationPercent = gpu
        return s
    }

    private func makeRecorder() -> (HistoryRecorder, FakeHistoryStore, RecorderClock) {
        let store = FakeHistoryStore()
        let clock = RecorderClock()
        clock.set(noon)
        return (HistoryRecorder(store: store, now: { clock.now }), store, clock)
    }

    func testRecorderWritesFinishedMinuteOnce() async {
        let (recorder, store, clock) = makeRecorder()
        for second in 1...59 {
            clock.set(noon + second)
            recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        }
        await recorder.waitForPendingWrites()
        let early = await store.writes
        XCTAssertTrue(early.isEmpty)

        clock.set(noon + 60)
        recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        await recorder.waitForPendingWrites()
        let writes = await store.writes
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.count, 1)
        XCTAssertEqual(writes.first?.first?.ts, noon)
        XCTAssertEqual(writes.first?.first?.counts[.cpu], 59)
    }

    func testRecorderIgnoresSamplesWhenDisabled() async {
        let (recorder, store, clock) = makeRecorder()
        recorder.isEnabled = false
        for second in stride(from: 0, to: 120, by: 10) {
            clock.set(noon + second)
            recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        }
        clock.set(noon + 120)
        recorder.isEnabled = true
        recorder.flushPartial()
        await recorder.waitForPendingWrites()
        let afterEnable = await store.writes
        XCTAssertTrue(afterEnable.isEmpty)

        // Recording resumes with the first tick after re-enabling, not with the disabled minutes.
        recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        clock.set(noon + 180)
        recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        await recorder.waitForPendingWrites()
        let writes = await store.writes
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.first?.ts, noon + 120)
        XCTAssertEqual(writes.first?.first?.counts[.cpu], 1)
    }

    func testTurningHistoryOffWritesTheOpenMinute() async {
        let (recorder, store, _) = makeRecorder()
        recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        recorder.isEnabled = false
        await recorder.waitForPendingWrites()
        let writes = await store.writes
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.first?.ts, noon)
    }

    func testFlushPartialWritesOpenMinute() async {
        let (recorder, store, clock) = makeRecorder()
        clock.set(noon + 5)
        recorder.record(snapshot(cpu: 20), sampled: [.cpu], pingRecordable: false)
        clock.set(noon + 15)
        recorder.record(snapshot(cpu: 60), sampled: [.cpu], pingRecordable: false)
        recorder.flushPartial()
        recorder.flushPartial()   // nothing left to write
        await recorder.waitForPendingWrites()
        let writes = await store.writes
        XCTAssertEqual(writes.count, 1)
        let bucket = writes.first?.first
        XCTAssertEqual(bucket?.ts, noon)
        XCTAssertEqual(bucket?.means[.cpu], 40)
        XCTAssertEqual(bucket?.counts[.cpu], 2)
    }

    func testRecordUsesOnlySampledModules() async {
        let (recorder, store, _) = makeRecorder()
        // The snapshot carries a GPU value, but the GPU was not sampled on this tick.
        recorder.record(snapshot(cpu: 30, gpu: 90), sampled: [.cpu], pingRecordable: false)
        recorder.flushPartial()
        await recorder.waitForPendingWrites()
        let bucket = await store.writes.first?.first
        XCTAssertEqual(bucket?.means[.cpu], 30)
        XCTAssertNil(bucket?.means[.gpu])
    }

    func testFlushForQuitWritesPartialAndClosesStore() async {
        let (recorder, store, _) = makeRecorder()
        recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        recorder.flushForQuit()
        let writes = await store.writes
        let closed = await store.closed
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(closed)
    }

    func testDeleteAllClearsStoreAndOpenMinute() async {
        let (recorder, store, _) = makeRecorder()
        recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        await recorder.deleteAll()
        recorder.flushPartial()
        await recorder.waitForPendingWrites()
        let writes = await store.writes
        let deleted = await store.deleted
        XCTAssertTrue(writes.isEmpty)
        XCTAssertTrue(deleted)
    }

    func testRecorderWithoutStoreIsInert() {
        let recorder = HistoryRecorder(store: nil)
        recorder.record(snapshot(), sampled: [.cpu], pingRecordable: false)
        recorder.flushPartial()
        let started = Date()
        recorder.flushForQuit()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1, "with no store there is nothing to wait for")
    }

    func testHistoryStoreRecordExcludingSkipsModules() {
        var s = TelemetrySnapshot()
        s.cpu.totalPercent = 10
        s.gpu.utilizationPercent = 50
        var store = HistoryStore()
        store.record(s, excluding: [.gpu])
        XCTAssertTrue(store.gpu.values(.minute).isEmpty)
        XCTAssertEqual(store.cpu.values(.minute), [10])
        store.record(s)
        XCTAssertEqual(store.gpu.values(.minute), [50])
    }

    func testSeriesCachesFor30s() async {
        let (recorder, store, clock) = makeRecorder()
        await store.setStoredRows([HistoryRow(ts: noon, values: [.cpu: 42])])

        XCTAssertTrue(recorder.series(.cpu, range: .day).isEmpty, "empty before the first load lands")
        await recorder.waitForPendingLoads()
        var calls = await store.rowCalls.count
        XCTAssertEqual(calls, 1)
        let loaded = recorder.series(.cpu, range: .day)
        XCTAssertEqual(loaded.count, 1440)
        // The last mark covers noon to 12:04; noon is the first of its five minutes.
        XCTAssertEqual(loaded[1435], 42)

        clock.set(noon + 29)
        _ = recorder.series(.cpu, range: .day)
        _ = recorder.series(.gpu, range: .day)
        await recorder.waitForPendingLoads()
        calls = await store.rowCalls.count
        XCTAssertEqual(calls, 1, "within 30 s no new load, and metrics share a range's load")

        clock.set(noon + 31)
        _ = recorder.series(.cpu, range: .day)
        await recorder.waitForPendingLoads()
        calls = await store.rowCalls.count
        XCTAssertEqual(calls, 2)
        let lastTier = await store.rowCalls.last?.tier
        XCTAssertEqual(lastTier, .minute)
    }

    func testMarksAreCachedUntilALoadLands() async {
        let (recorder, store, clock) = makeRecorder()
        await store.setStoredRows([HistoryRow(ts: noon, values: [.cpu: 42])])

        XCTAssertTrue(recorder.marks(.cpu, range: .week, maxMarks: 300).isEmpty, "empty before the first load")
        XCTAssertNil(recorder.loadedAt(range: .week))
        await recorder.waitForPendingLoads()
        XCTAssertEqual(recorder.loadedAt(range: .week), Date(timeIntervalSince1970: TimeInterval(noon)))

        let first = recorder.marks(.cpu, range: .week, maxMarks: 300)
        XCTAssertEqual(first.count, 288)
        XCTAssertEqual(first.last ?? nil, 42)
        XCTAssertEqual(recorder.marksComputeCount, 1)

        clock.set(noon + 10)
        let second = recorder.marks(.cpu, range: .week, maxMarks: 300)
        XCTAssertEqual(second, first)
        XCTAssertEqual(recorder.marksComputeCount, 1, "second call is served from the cache")

        _ = recorder.marks(.gpu, range: .week, maxMarks: 300)
        _ = recorder.marks(.cpu, range: .week, maxMarks: 100)
        XCTAssertEqual(recorder.marksComputeCount, 3, "another metric or mark budget is its own entry")

        // A later load replaces the slots, so the marks are computed again.
        await store.setStoredRows([HistoryRow(ts: noon + 600, values: [.cpu: 90])])
        clock.set(noon + 600)
        _ = recorder.marks(.cpu, range: .week, maxMarks: 300)   // stale: starts a reload, still serves the old marks
        XCTAssertEqual(recorder.marksComputeCount, 3)
        await recorder.waitForPendingLoads()
        XCTAssertEqual(recorder.loadedAt(range: .week), Date(timeIntervalSince1970: TimeInterval(noon + 600)))
        let refreshed = recorder.marks(.cpu, range: .week, maxMarks: 300)
        XCTAssertEqual(recorder.marksComputeCount, 4)
        XCTAssertEqual(refreshed.last ?? nil, 90)
    }

    func testDeleteAllDropsCachedMarks() async {
        let (recorder, store, _) = makeRecorder()
        await store.setStoredRows([HistoryRow(ts: noon, values: [.cpu: 42])])
        _ = recorder.marks(.cpu, range: .day, maxMarks: 300)
        await recorder.waitForPendingLoads()
        XCTAssertFalse(recorder.marks(.cpu, range: .day, maxMarks: 300).isEmpty)
        await recorder.deleteAll()
        XCTAssertNil(recorder.loadedAt(range: .day))
        XCTAssertTrue(recorder.marks(.cpu, range: .day, maxMarks: 300).isEmpty)
    }

    func testDeleteAllPublishesChangeBeforeClearingCache() async {
        let (recorder, store, _) = makeRecorder()
        await store.setStoredRows([HistoryRow(ts: noon, values: [.cpu: 42])])
        _ = recorder.marks(.cpu, range: .day, maxMarks: 300)
        await recorder.waitForPendingLoads()
        var changes = 0
        var seenAtPublish: [Double?]?
        let sub = recorder.objectWillChange.sink {
            changes += 1
            // willChange fires before the cache is dropped, so a redraw scheduled by it sees empty data.
            if seenAtPublish == nil { seenAtPublish = recorder.marks(.cpu, range: .day, maxMarks: 300) }
        }
        await recorder.deleteAll()
        XCTAssertEqual(changes, 2, "once before the cache is dropped, once after the store is wiped")
        XCTAssertEqual(seenAtPublish?.isEmpty, false, "published before the cache was cleared")
        XCTAssertTrue(recorder.marks(.cpu, range: .day, maxMarks: 300).isEmpty)
        sub.cancel()
    }

    func testDeleteAllDoesNotServeRowsReadWhileItWasDeleting() async {
        let (recorder, store, _) = makeRecorder()
        await store.setStoredRows([HistoryRow(ts: noon, values: [.cpu: 42])])
        await store.setDeleteDelay(.milliseconds(150))
        _ = recorder.marks(.cpu, range: .day, maxMarks: 300)
        await recorder.waitForPendingLoads()
        XCTAssertEqual(recorder.marks(.cpu, range: .day, maxMarks: 300).compactMap { $0 }, [42])

        // A chart redraw triggered by the publish reads the (still full) store while the wipe is pending.
        var redraws: [Task<Void, Never>] = []
        let sub = recorder.objectWillChange.sink {
            redraws.append(Task { @MainActor in _ = recorder.marks(.cpu, range: .day, maxMarks: 300) })
        }
        await recorder.deleteAll()
        sub.cancel()
        for redraw in redraws { await redraw.value }
        await recorder.waitForPendingLoads()
        let calls = await store.rowCalls.count
        XCTAssertGreaterThan(calls, 1, "the redraw really started a read during the delete")
        XCTAssertTrue(recorder.series(.cpu, range: .day).compactMap { $0 }.isEmpty, "deleted rows must not be served")
        await recorder.waitForPendingLoads()
        XCTAssertTrue(recorder.series(.cpu, range: .day).compactMap { $0 }.isEmpty)
    }

    func testSeriesDoesNotStartSecondLoadWhileOneIsInFlight() async {
        let (recorder, store, clock) = makeRecorder()
        await store.setRowsDelay(.milliseconds(200))
        _ = recorder.series(.cpu, range: .week)
        clock.set(noon + 100)
        _ = recorder.series(.cpu, range: .week)
        _ = recorder.series(.gpu, range: .week)
        await recorder.waitForPendingLoads()
        let calls = await store.rowCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.tier, .fiveMinutes)
    }

    func testSeriesPublishesWhenLoadLands() async {
        let (recorder, _, _) = makeRecorder()
        var changes = 0
        let sub = recorder.objectWillChange.sink { changes += 1 }
        _ = recorder.series(.cpu, range: .month)
        await recorder.waitForPendingLoads()
        XCTAssertEqual(changes, 1)
        sub.cancel()
    }

    func testSeriesIgnoresLiveRanges() async {
        let (recorder, store, _) = makeRecorder()
        XCTAssertTrue(recorder.series(.cpu, range: .hour).isEmpty)
        await recorder.waitForPendingLoads()
        let calls = await store.rowCalls.count
        XCTAssertEqual(calls, 0)
    }

    func testExportRowsWindows() async {
        let (recorder, store, _) = makeRecorder()
        let rows = (0..<100).map { HistoryRow(ts: noon - 60 * $0, values: [.cpu: Double($0)]) }.reversed()
        await store.setStoredRows(Array(rows))
        let hour = await recorder.exportRows(range: .hour)
        XCTAssertEqual(hour.count, 60)
        XCTAssertEqual(hour.last?.ts, noon)
        XCTAssertEqual(hour.first?.ts, noon - 59 * 60)
        let day = await recorder.exportRows(range: .day)
        XCTAssertEqual(day.count, 100)
        let calls = await store.rowCalls
        XCTAssertEqual(calls.map(\.tier), [.minute, .minute])
        let live = await recorder.exportRows(range: .minute)
        XCTAssertTrue(live.isEmpty)
    }
}
