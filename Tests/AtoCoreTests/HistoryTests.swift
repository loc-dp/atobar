import XCTest
import SettingsKit
@testable import AtoCore

final class LongHistoryTests: XCTestCase {
    // 2024-01-01 12:00:00 UTC, a whole minute.
    private let base = Date(timeIntervalSince1970: 1_704_110_400)

    private func at(_ seconds: Double) -> Date { base.addingTimeInterval(seconds) }

    func testValuesRespectSampledModules() {
        var s = TelemetrySnapshot()
        s.cpu.totalPercent = 40
        s.gpu.utilizationPercent = 10
        let v = HistoryMetric.values(from: s, sampled: [.cpu], pingRecordable: false)
        XCTAssertEqual(v, [.cpu: 40])

        s.cpu.cores = [CoreLoadSample(id: 0, isPerformanceCore: true, user: 10, system: 0, nice: 0)]
        s.cpu.performancePercent = 55
        s.cpu.efficiencyPercent = 22
        let withCores = HistoryMetric.values(from: s, sampled: [.cpu], pingRecordable: false)
        XCTAssertEqual(withCores, [.cpu: 40, .cpuPerf: 55, .cpuEff: 22])
    }

    func testValuesSensorsAndBattery() {
        var s = TelemetrySnapshot()
        s.sensors.sensors = [
            SensorReading(id: "group.cpu.p", label: "CPU", kind: .temperature, value: 60),
            SensorReading(id: "PSTR", label: "System", kind: .power, value: 12)
        ]
        s.sensors.fans = [
            FanReading(id: 0, label: "L", currentRPM: 1200, minRPM: 0, maxRPM: 5000),
            FanReading(id: 1, label: "R", currentRPM: 1800, minRPM: 0, maxRPM: 5000)
        ]
        s.battery.hasBattery = true
        s.battery.chargePercent = 80
        s.battery.isPluggedIn = true
        let v = HistoryMetric.values(from: s, sampled: [.sensors, .power], pingRecordable: false)
        XCTAssertEqual(v, [.temperature: 60, .systemPower: 12, .fanRPM: 1800, .batteryPercent: 80, .onAC: 1])

        s.battery.hasBattery = false
        let noBattery = HistoryMetric.values(from: s, sampled: [.power], pingRecordable: false)
        XCTAssertNil(noBattery[.batteryPercent])
        XCTAssertNil(noBattery[.onAC])

        s.battery.hasBattery = true
        s.battery.isPluggedIn = false
        XCTAssertEqual(HistoryMetric.values(from: s, sampled: [.power], pingRecordable: false)[.onAC], 0)
    }

    func testValuesChargeLimit() {
        var s = TelemetrySnapshot()
        s.battery.hasBattery = true
        s.battery.chargePercent = 80
        XCTAssertNil(HistoryMetric.values(from: s, sampled: [.power], pingRecordable: false)[.chargeLimit])

        s.battery.chargeLimit = 80
        XCTAssertEqual(HistoryMetric.values(from: s, sampled: [.power], pingRecordable: false)[.chargeLimit], 80)
        XCTAssertNil(HistoryMetric.values(from: s, sampled: [.cpu], pingRecordable: false)[.chargeLimit], "module not sampled")

        s.battery.hasBattery = false
        XCTAssertNil(HistoryMetric.values(from: s, sampled: [.power], pingRecordable: false)[.chargeLimit])
        XCTAssertEqual(HistoryMetric.chargeLimit.column, "charge_limit")
        XCTAssertEqual(HistoryMetric.chargeLimit.csvHeader, "Charge limit (%)")
        XCTAssertEqual(HistoryMetric.chargeLimit.module, .power)
    }

    func testHistoryStoreRecordsChargeLimitOnlyWhileThereIsOne() {
        var s = TelemetrySnapshot()
        s.battery.hasBattery = true
        s.battery.chargePercent = 70
        var store = HistoryStore()
        store.record(s)
        XCTAssertTrue(store.chargeLimit.values(.minute).isEmpty)

        s.battery.chargeLimit = 80
        store.record(s)
        XCTAssertEqual(store.chargeLimit.values(.minute), [80])

        var other = HistoryStore()
        other.record(s, excluding: [.power])
        XCTAssertTrue(other.chargeLimit.values(.minute).isEmpty)
    }

    func testHistoryStoreForgetsTheLimitOnceNoneIsInForce() {
        var s = TelemetrySnapshot()
        s.battery.hasBattery = true
        s.battery.chargePercent = 70
        s.battery.chargeLimit = 80
        var store = HistoryStore()
        for _ in 0..<3 { store.record(s) }
        XCTAssertEqual(store.chargeLimit.values(.minute), [80, 80, 80])

        // Control turned off: the old limits must not stay behind as the newest points of the export.
        s.battery.chargeLimit = nil
        store.record(s)
        for range in HistoryRange.liveRanges { XCTAssertTrue(store.chargeLimit.values(range).isEmpty, "\(range)") }
        XCTAssertEqual(store.batteryPercent.values(.minute).count, 4)

        s.battery.chargeLimit = 90
        store.record(s)
        XCTAssertEqual(store.chargeLimit.values(.minute), [90])
    }

    func testHistoryStoreRecordsBatteryAndFan() {
        var s = TelemetrySnapshot()
        s.battery.hasBattery = true
        s.battery.chargePercent = 70
        s.sensors.fans = [
            FanReading(id: 0, label: "L", currentRPM: 1000, minRPM: 0, maxRPM: 5000),
            FanReading(id: 1, label: "R", currentRPM: 2000, minRPM: 0, maxRPM: 5000)
        ]
        var store = HistoryStore()
        store.record(s)
        XCTAssertEqual(store.batteryPercent.values(.minute), [70])
        XCTAssertEqual(store.fanRPM.values(.minute), [2000])

        store.record(TelemetrySnapshot())
        XCTAssertEqual(store.batteryPercent.values(.minute), [70], "no battery, nothing appended")
        XCTAssertEqual(store.fanRPM.values(.minute), [2000], "no fans, nothing appended")

        var other = HistoryStore()
        other.record(s, excluding: [.power, .sensors])
        XCTAssertTrue(other.batteryPercent.values(.minute).isEmpty)
        XCTAssertTrue(other.fanRPM.values(.minute).isEmpty)
    }

    func testPingNeedsPingRecordable() {
        var s = TelemetrySnapshot()
        s.network.pingLatencyMs = 20
        XCTAssertNil(HistoryMetric.values(from: s, sampled: [.network], pingRecordable: false)[.ping])
        XCTAssertEqual(HistoryMetric.values(from: s, sampled: [.network], pingRecordable: true)[.ping], 20)
        XCTAssertNil(HistoryMetric.values(from: s, sampled: [.cpu], pingRecordable: true)[.ping])
    }

    func testAccumulatorAveragesWithinMinute() {
        var acc = HistoryAccumulator()
        XCTAssertNil(acc.add([.cpu: 10], at: at(5)))
        XCTAssertNil(acc.add([.cpu: 20], at: at(25)))
        XCTAssertNil(acc.add([.cpu: 60], at: at(45)))
        let bucket = acc.add([.cpu: 99], at: at(62))
        XCTAssertEqual(bucket?.ts, Int(base.timeIntervalSince1970))
        XCTAssertEqual(bucket?.means[.cpu], 30)
        XCTAssertEqual(bucket?.counts[.cpu], 3)
        // The new tick opened a fresh bucket.
        let open = acc.drain()
        XCTAssertEqual(open?.ts, Int(base.timeIntervalSince1970) + 60)
        XCTAssertEqual(open?.means[.cpu], 99)
        XCTAssertNil(acc.drain())
    }

    func testAccumulatorKeepsPerMetricCounts() {
        var acc = HistoryAccumulator()
        _ = acc.add([.cpu: 10, .gpu: 7], at: at(1))
        _ = acc.add([.cpu: 20], at: at(11))
        _ = acc.add([.cpu: 30], at: at(21))
        let bucket = acc.drain()
        XCTAssertEqual(bucket?.counts[.cpu], 3)
        XCTAssertEqual(bucket?.counts[.gpu], 1)
        XCTAssertEqual(bucket?.means[.gpu], 7)
    }

    func testAccumulatorClockBackwardsFlushes() {
        var acc = HistoryAccumulator()
        XCTAssertNil(acc.add([.cpu: 50], at: at(5 * 60 + 10)))
        let bucket = acc.add([.cpu: 10], at: at(3 * 60))
        XCTAssertEqual(bucket?.ts, Int(base.timeIntervalSince1970) + 5 * 60)
        XCTAssertEqual(bucket?.means[.cpu], 50)
        XCTAssertEqual(acc.drain()?.ts, Int(base.timeIntervalSince1970) + 3 * 60)
    }

    func testAccumulatorIgnoresNonFinite() {
        var acc = HistoryAccumulator()
        _ = acc.add([.cpu: .nan, .gpu: .infinity, .memory: 5], at: at(1))
        _ = acc.add([.cpu: 10], at: at(11))
        let bucket = acc.drain()
        XCTAssertEqual(bucket?.counts[.cpu], 1)
        XCTAssertEqual(bucket?.means[.cpu], 10)
        XCTAssertNil(bucket?.counts[.gpu])
        XCTAssertEqual(bucket?.counts[.memory], 1)
    }

    func testMergedIsCountWeighted() {
        let a = MetricBucket(ts: 0, means: [.cpu: 10], counts: [.cpu: 1])
        let b = MetricBucket(ts: 60, means: [.cpu: 40, .gpu: 5], counts: [.cpu: 3, .gpu: 2])
        let m = a.merged(with: b)
        XCTAssertEqual(m.means[.cpu], 32.5)
        XCTAssertEqual(m.counts[.cpu], 4)
        XCTAssertEqual(m.means[.gpu], 5)
        XCTAssertEqual(m.counts[.gpu], 2)
        XCTAssertEqual(m.ts, 0)
    }

    func testTierAlign() {
        XCTAssertEqual(HistoryTier.fiveMinutes.align(1_000_123), 1_000_123 - 1_000_123 % 300)
        XCTAssertEqual(HistoryTier.minute.align(125), 120)
        XCTAssertEqual(HistoryTier.hour.align(7_300), 7_200)
        XCTAssertEqual(HistoryTier.hour.retentionSeconds, 2_592_000)
    }

    func testLiveRangesUnchanged() {
        XCTAssertEqual(HistoryRange.liveRanges, [.minute, .fiveMinutes, .hour])
        var h = TieredHistory()
        for i in 0..<200 { h.append(Double(i)) }
        for range in HistoryRange.liveRanges {
            XCTAssertLessThanOrEqual(h.values(range).count, TieredHistory.pointsPerRange)
        }
        XCTAssertEqual(h.values(.minute).count, 60)
        XCTAssertTrue(h.values(.day).isEmpty)
        XCTAssertTrue(h.values(.week).isEmpty)
        XCTAssertTrue(h.values(.month).isEmpty)
        XCTAssertEqual(HistoryRange.day.shortLabel, "24h")
        XCTAssertEqual(HistoryRange.week.shortLabel, "7d")
        XCTAssertEqual(HistoryRange.month.shortLabel, "30d")
        XCTAssertEqual(HistoryRange.day.tier, .minute)
        XCTAssertNil(HistoryRange.hour.tier)
    }

    func testAlignLeavesGapsNil() {
        let now = base.addingTimeInterval(30 * 60 + 17)          // 12:30:17
        let last = Int(base.timeIntervalSince1970) + 30 * 60      // 12:30:00
        let rows = [0, 1, 5].map { HistoryRow(ts: last - 60 * (59 - $0), values: [.cpu: Double($0 + 10)]) }
        let slots = HistorySlots.align(rows: rows, metric: .cpu, tier: .minute, slotCount: 1440, now: now)
        XCTAssertEqual(slots.count, 1440)
        // Rows sit in the last hour: minutes 0, 1 and 5 of it. The last slot is the current minute.
        let firstOfHour = 1440 - 60
        XCTAssertEqual(slots[firstOfHour], 10)
        XCTAssertEqual(slots[firstOfHour + 1], 11)
        for i in 2...4 { XCTAssertNil(slots[firstOfHour + i]) }
        XCTAssertEqual(slots[firstOfHour + 5], 15)
        XCTAssertNil(slots[1439])
        XCTAssertNil(slots[0])
        let withNow = HistorySlots.align(
            rows: [HistoryRow(ts: last, values: [.cpu: 7])], metric: .cpu, tier: .minute, slotCount: 1440, now: now)
        XCTAssertEqual(withNow[1439], 7)
        // A metric the row lacks stays nil.
        XCTAssertNil(HistorySlots.align(rows: rows, metric: .gpu, tier: .minute, slotCount: 1440, now: now)[firstOfHour])
    }

    func testAlignSlotCounts() {
        for (range, count) in [(HistoryRange.day, 1440), (.week, 2016), (.month, 720)] {
            let tier = try! XCTUnwrap(range.tier)
            XCTAssertEqual(range.slotCount, count)
            XCTAssertEqual(HistorySlots.align(rows: [], metric: .cpu, tier: tier, slotCount: range.slotCount, now: base).count, count)
        }
    }

    func testDownsampleMeansAndNil() {
        XCTAssertEqual(HistorySlots.downsample([1, 3, nil, nil, 5, nil], maxMarks: 3), [2, nil, 5])
        XCTAssertEqual(HistorySlots.downsample([1, 2, 3], maxMarks: 5), [1, 2, 3])
        XCTAssertLessThanOrEqual(HistorySlots.downsample([Double?](repeating: 1, count: 2016), maxMarks: 100).count, 100)
        XCTAssertTrue(HistorySlots.downsample([1, 2], maxMarks: 0).isEmpty)
    }

    func testDownsampleAnchorsNewestGroup() {
        // Group size 3; the short group is the oldest one, so the newest mark never shifts.
        XCTAssertEqual(HistorySlots.downsample([1, 2, 3, 4, 5], maxMarks: 2), [1.5, 4])
        XCTAssertEqual(HistorySlots.downsample([2, 3, 4, 5], maxMarks: 2), [2.5, 4.5])
        XCTAssertEqual(HistorySlots.downsample([0, 1, 2, 3, 4, 5], maxMarks: 2), [1, 4])
    }

    func testMarkDateIsTheStartOfTheMark() {
        // 1000 s past an hour boundary falls in the five minutes from 900 s; its last minute is 1140 s.
        let end = HistorySlots.windowEnd(now: Date(timeIntervalSince1970: 7_200 + 1_000), tier: .minute, group: 5)
        XCTAssertEqual(end.timeIntervalSince1970, 7_200 + 1_140)
        let newest = HistorySlots.markDate(index: 287, marks: 288, tier: .minute, group: 5, end: end)
        XCTAssertEqual(newest.timeIntervalSince1970, 7_200 + 900)
        let older = HistorySlots.markDate(index: 285, marks: 288, tier: .minute, group: 5, end: end)
        XCTAssertEqual(older.timeIntervalSince1970, 7_200 + 900 - 2 * 5 * 60)
    }

    func testGroupSize() {
        XCTAssertEqual(HistorySlots.groupSize(count: 1440, maxMarks: 300), 5)
        XCTAssertEqual(HistorySlots.groupSize(count: 2016, maxMarks: 300), 7)
        XCTAssertEqual(HistorySlots.groupSize(count: 720, maxMarks: 300), 3)
        XCTAssertEqual(HistorySlots.groupSize(count: 60, maxMarks: 300), 1)
    }

    // MARK: - CSV

    private let utc = TimeZone(identifier: "UTC")!

    func testCSVHeaderAndRows() {
        let rows = [
            HistoryRow(ts: 1_765_350_300, values: [.cpu: 12.5, .netDown: 2048]),
            HistoryRow(ts: 1_765_350_360, values: [.cpu: 12.5])
        ]
        // Metrics come out in allCases order whatever order they are asked for.
        let csv = HistoryCSV.make(rows: rows, metrics: [.netDown, .cpu], timeZone: utc)
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines[0], "timestamp,cpu_percent,net_down_bytes_per_s")
        XCTAssertEqual(lines[1], "2025-12-10T07:05:00+00:00,12.5,2048")
        XCTAssertEqual(lines[2], "2025-12-10T07:06:00+00:00,12.5,")
        XCTAssertEqual(lines[3], "", "every line, the last included, ends with a newline")
        XCTAssertEqual(lines.count, 4)
    }

    func testCSVWithNoRowsIsHeaderOnly() {
        XCTAssertEqual(HistoryCSV.make(rows: [], metrics: [.cpu], timeZone: utc), "timestamp,cpu_percent\n")
    }

    func testCSVUsesGivenTimeZoneOffset() {
        let row = [HistoryRow(ts: 1_765_350_300, values: [.cpu: 1])]
        let vn = HistoryCSV.make(rows: row, metrics: [.cpu], timeZone: TimeZone(identifier: "Asia/Ho_Chi_Minh")!)
        XCTAssertTrue(vn.contains("2025-12-10T14:05:00+07:00,1"), vn)
        let la = HistoryCSV.make(rows: row, metrics: [.cpu], timeZone: TimeZone(identifier: "America/Los_Angeles")!)
        XCTAssertTrue(la.contains("2025-12-09T23:05:00-08:00,1"), la)
    }

    func testCSVNumberFormat() {
        let row = [HistoryRow(ts: 0, values: [.cpu: 0.33333, .gpu: 1_048_576.0, .memory: 12.50, .ping: -0.0001, .temperature: .nan])]
        let csv = HistoryCSV.make(rows: row, metrics: [.cpu, .gpu, .memory, .ping, .temperature], timeZone: utc)
        XCTAssertTrue(csv.hasSuffix(",0.333,1048576,12.5,0,\n"), csv)
    }

    func testLiveRowsRightAligned() {
        let end = Date(timeIntervalSince1970: 1_000_000)
        let rows = HistoryCSV.liveRows([.cpu: [1, 2, 3], .gpu: [9]], secondsPerPoint: 5, end: end)
        XCTAssertEqual(rows.map(\.ts), [999_990, 999_995, 1_000_000])
        XCTAssertEqual(rows.map { $0.values[.cpu] }, [1, 2, 3])
        XCTAssertEqual(rows.map { $0.values[.gpu] }, [nil, nil, 9])
        XCTAssertTrue(HistoryCSV.liveRows([:], secondsPerPoint: 5, end: end).isEmpty)
    }

    func testSuggestedFileName() {
        let date = Date(timeIntervalSince1970: 1_765_350_300) // 2025-12-10 07:05 UTC
        XCTAssertEqual(HistoryCSV.suggestedFileName(range: .day, date: date, timeZone: utc), "AtoBar-history-24h-2025-12-10.csv")
        XCTAssertEqual(HistoryCSV.suggestedFileName(range: .minute, date: date, timeZone: utc), "AtoBar-history-1m-2025-12-10.csv")
        // 12:05 UTC is already the next day in Auckland.
        let later = date.addingTimeInterval(5 * 3600)
        XCTAssertEqual(
            HistoryCSV.suggestedFileName(range: .week, date: later, timeZone: TimeZone(identifier: "Pacific/Auckland")!),
            "AtoBar-history-7d-2025-12-11.csv"
        )
    }
}

final class HistoryValueSanityTests: XCTestCase {
    func testAbsurdRatesAreDropped() {
        var s = TelemetrySnapshot()
        s.disk.readBytesPerSec = 4e12
        s.disk.writeBytesPerSec = 5e8
        s.network.downloadBytesPerSec = 2e11
        s.network.uploadBytesPerSec = 1e6
        let v = HistoryMetric.values(from: s, sampled: [.disks, .network], pingRecordable: false)
        XCTAssertNil(v[.diskRead])
        XCTAssertNil(v[.netDown])
        XCTAssertEqual(v[.diskWrite], 5e8)
        XCTAssertEqual(v[.netUp], 1e6)
    }

    func testNonFiniteValuesAreDropped() {
        var s = TelemetrySnapshot()
        s.cpu.totalPercent = .nan
        s.gpu.utilizationPercent = .infinity
        s.disk.readBytesPerSec = .infinity
        s.memory.pressurePercent = 30
        let v = HistoryMetric.values(from: s, sampled: [.cpu, .gpu, .memory, .disks], pingRecordable: false)
        XCTAssertNil(v[.cpu])
        XCTAssertNil(v[.gpu])
        XCTAssertNil(v[.diskRead])
        XCTAssertEqual(v[.memory], 30)
    }
}
