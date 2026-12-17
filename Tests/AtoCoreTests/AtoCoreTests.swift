import XCTest
@testable import RulesKit
@testable import SMCKit
@testable import SettingsKit
@testable import AtoCore
@testable import TimeWeatherKit

final class AtoCoreTests: XCTestCase {
    func testRingBufferWrapAroundAndOrder() {
        var rb = RingBuffer<Int>(capacity: 3)
        XCTAssertTrue(rb.values().isEmpty)
        rb.append(1)
        rb.append(2)
        rb.append(3)
        XCTAssertEqual(rb.values(), [1, 2, 3])
        rb.append(4)
        rb.append(5)
        XCTAssertEqual(rb.values(), [3, 4, 5])
        XCTAssertEqual(rb.latest, 5)
    }

    func testUnitFormatters() {
        XCTAssertEqual(StatUnitFormatter.formatTemperature(25, unit: .celsius), "25°C")
        XCTAssertEqual(StatUnitFormatter.formatTemperature(0, unit: .fahrenheit), "32°F")
        XCTAssertEqual(StatUnitFormatter.formatTemperature(0, unit: .kelvin), "273 K")

        XCTAssertEqual(StatUnitFormatter.formatBandwidth(1_500_000, unit: .bytes), "1.5 MB/s")
        XCTAssertEqual(StatUnitFormatter.formatBandwidth(1_000_000, unit: .bits), "8.0 Mb/s")

        XCTAssertEqual(StatUnitFormatter.formatBytes(1024, base: .binary), "1.0 KiB")
        XCTAssertEqual(StatUnitFormatter.formatBytes(1000, base: .si), "1.0 KB")
        XCTAssertEqual(StatUnitFormatter.formatMinutes(125), "2:05")
    }

    func testFuzzyClockAndAstronomy() {
        var cal = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        cal.timeZone = utc

        let comps = DateComponents(year: 2026, month: 6, day: 21, hour: 14, minute: 20)
        let date = cal.date(from: comps)!
        XCTAssertEqual(FuzzyClockFormatter.format(date, timeZone: utc), "twenty past two")

        let astro = AstronomyCalculator.calculate(date: date, latitude: 37.7749, longitude: -122.4194, timeZone: utc)
        XCTAssertNotNil(astro.sunrise)
        XCTAssertNotNil(astro.sunset)
        XCTAssertGreaterThanOrEqual(astro.moonIlluminationPercent, 0)
        XCTAssertLessThanOrEqual(astro.moonIlluminationPercent, 100)
    }

    func testCalendarGridGenerator() {
        var cal = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        cal.timeZone = utc
        let ref = cal.date(from: DateComponents(year: 2026, month: 12, day: 6))!

        let rows = CalendarGridGenerator.generateMonth(for: ref, firstWeekday: 2, today: ref, timeZone: utc)
        XCTAssertEqual(rows.count, 6)
        XCTAssertTrue(rows.allSatisfy { $0.days.count == 7 })
        XCTAssertEqual(CalendarGridGenerator.weekdayHeaders(firstWeekday: 2).first, "Mo")
        let todayCells = rows.flatMap(\.days).filter(\.isToday)
        XCTAssertEqual(todayCells.count, 1)
        XCTAssertEqual(todayCells.first?.dayNumber, 6)
    }

    func testFanCurveInterpolationAndRuleDuration() {
        let curve = [
            FanCurvePoint(temperatureCelsius: 40, rpmPercent: 20),
            FanCurvePoint(temperatureCelsius: 80, rpmPercent: 100)
        ]
        XCTAssertEqual(FanCurveInterpolator.targetSpeedPercent(forTemperature: 30, curve: curve), 20, accuracy: 0.01)
        XCTAssertEqual(FanCurveInterpolator.targetSpeedPercent(forTemperature: 60, curve: curve), 60, accuracy: 0.01)
        XCTAssertEqual(FanCurveInterpolator.targetSpeedPercent(forTemperature: 95, curve: curve), 100, accuracy: 0.01)

        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(
            name: "High CPU",
            enabled: true,
            metric: .cpuUsage,
            op: .above,
            threshold: 80,
            durationSeconds: 5,
            cooldownSeconds: 60
        )

        var snap = TelemetrySnapshot()
        snap.cpu.totalPercent = 90
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: snap, now: t0).isEmpty)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: snap, now: t0.addingTimeInterval(3)).isEmpty)
        let fired = evaluator.evaluate(rules: [rule], snapshot: snap, now: t0.addingTimeInterval(6))
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(fired.first?.rule.name, "High CPU")
    }

    func testProcessNetworkMonitorParsing() {
        let monitor = ProcessNetworkMonitor()
        let csv1 = """
        Safari.101,1000,500,
        curl.202,200,100,
        """
        let csv2 = """
        Safari.101,3000,1500,
        curl.202,200,100,
        """
        let t0 = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(monitor.parseAndComputeRates(csv: csv1, now: t0).isEmpty)
        let rates = monitor.parseAndComputeRates(csv: csv2, now: t0.addingTimeInterval(2))
        XCTAssertEqual(rates[101] ?? 0, 1500.0, accuracy: 0.01)
        XCTAssertNil(rates[202])
    }

    func testSettingsProfileExportImportRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("config.json")
        let exportURL = tempDir.appendingPathComponent("profile.atobar")

        let store = SettingsStore(fileURL: configURL)
        store.settings.theme.combinedMode = true
        store.settings.theme.colorPreset = .orange
        store.settings.units.bandwidth = .bits
        try store.exportProfile(to: exportURL)

        let store2 = SettingsStore(fileURL: tempDir.appendingPathComponent("config2.json"))
        try store2.importProfile(from: exportURL)

        XCTAssertTrue(store2.settings.theme.combinedMode)
        XCTAssertEqual(store2.settings.theme.colorPreset, .orange)
        XCTAssertEqual(store2.settings.units.bandwidth, .bits)
    }

    func testLegacyConfigMigratesOnceAndMovesToAtoColor() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let oldURL = tempDir.appendingPathComponent("StatBar/config.json")
        let newURL = tempDir.appendingPathComponent("AtoBar/config.json")

        let old = SettingsStore(fileURL: oldURL)
        old.settings.theme.colorPreset = .systemAccent
        old.settings.units.bandwidth = .bits
        old.flush()

        XCTAssertEqual(LegacyMigration.migrateConfig(from: oldURL, to: newURL), .migrated)
        let migrated = SettingsStore(fileURL: newURL)
        XCTAssertEqual(migrated.settings.theme.colorPreset, .ato)
        XCTAssertEqual(migrated.settings.units.bandwidth, .bits)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldURL.path), "old config is kept")
        // An existing new config is never overwritten.
        XCTAssertEqual(LegacyMigration.migrateConfig(from: oldURL, to: newURL), .nothingToMigrate)
    }

    func testLegacyMigrationRetriesAfterFailedCopyAndStopsOnceDone() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        let oldURL = tempDir.appendingPathComponent("StatBar/config.json")
        let newURL = tempDir.appendingPathComponent("AtoBar/config.json")
        let defaults = throwawayDefaults("migration")

        let old = SettingsStore(fileURL: oldURL)
        old.settings.units.bandwidth = .bits
        old.flush()
        // A plain file where the new config's folder should be makes the copy fail.
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data().write(to: tempDir.appendingPathComponent("AtoBar"))

        func run() -> Bool {
            LegacyMigration.runIfNeeded(defaults: defaults, legacyDefaults: nil, legacyConfig: oldURL, newConfig: newURL)
        }
        XCTAssertFalse(run())
        XCTAssertFalse(defaults.bool(forKey: LegacyMigration.doneKey), "a failed copy must not mark the migration done")

        try fm.removeItem(at: tempDir.appendingPathComponent("AtoBar"))
        XCTAssertTrue(run(), "retries and succeeds on the next launch")
        XCTAssertTrue(defaults.bool(forKey: LegacyMigration.doneKey))
        XCTAssertEqual(SettingsStore(fileURL: newURL).settings.units.bandwidth, .bits)
        XCTAssertFalse(run(), "done flag stops further runs")
    }

    func testLegacyMigrationIsDoneWhenThereIsNothingToMigrate() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        let defaults = throwawayDefaults("migration")

        let migrated = LegacyMigration.runIfNeeded(
            defaults: defaults,
            legacyDefaults: nil,
            legacyConfig: tempDir.appendingPathComponent("StatBar/config.json"),
            newConfig: tempDir.appendingPathComponent("AtoBar/config.json")
        )
        XCTAssertFalse(migrated)
        XCTAssertTrue(defaults.bool(forKey: LegacyMigration.doneKey))
    }

    func testLegacyDefaultsMigrationRenamesKeys() {
        let old = throwawayDefaults("old")
        let new = throwawayDefaults("new")
        old.set("hour", forKey: "statbar.popover.historyRange")
        old.set(180.0, forKey: "NSStatusItem Preferred Position StatBar")
        old.set(220.0, forKey: "NSStatusItem Preferred Position StatBar-cpu")

        LegacyMigration.migrateDefaults(from: old, to: new)
        XCTAssertEqual(new.string(forKey: "atobar.popover.historyRange"), "hour")
        XCTAssertEqual(new.double(forKey: "NSStatusItem Preferred Position AtoBar"), 180)
        XCTAssertEqual(new.double(forKey: "NSStatusItem Preferred Position AtoBar-cpu"), 220)
    }

    func testSMCValueCodecRoundTrips() {
        // 'flt ' is little-endian IEEE754.
        let fltBytes = SMCValueCodec.encode(type: "flt ", size: 4, value: 2317)!
        XCTAssertEqual(SMCValueCodec.decode(type: "flt ", bytes: fltBytes) ?? 0, 2317, accuracy: 0.001)
        // fpe2 is big-endian 14.2 fixed point (Intel fan speeds).
        XCTAssertEqual(SMCValueCodec.encode(type: "fpe2", size: 2, value: 6000), [0x5D, 0xC0])
        XCTAssertEqual(SMCValueCodec.decode(type: "fpe2", bytes: [0x5D, 0xC0]) ?? 0, 6000, accuracy: 0.001)
        // sp78 is big-endian signed 8.8 fixed point (Intel temperatures).
        XCTAssertEqual(SMCValueCodec.decode(type: "sp78", bytes: [0x2A, 0x80]) ?? 0, 42.5, accuracy: 0.001)
        XCTAssertEqual(SMCValueCodec.decode(type: "ui16", bytes: [0x01, 0x02]), 258)
        XCTAssertEqual(SMCValueCodec.encode(type: "ui8 ", size: 1, value: 1), [1])
        // Size mismatch or unknown type must refuse to encode rather than write garbage.
        XCTAssertNil(SMCValueCodec.encode(type: "ui8 ", size: 2, value: 1))
        XCTAssertNil(SMCValueCodec.encode(type: "ioft", size: 8, value: 1))
        // Non-finite values must not trap and must not be written.
        for type in [("flt ", 4), ("ui8 ", 1), ("ui16", 2), ("ui32", 4), ("fpe2", 2)] {
            for bad in [Double.nan, .infinity, -.infinity] {
                XCTAssertNil(SMCValueCodec.encode(type: type.0, size: type.1, value: bad), "\(type.0) \(bad)")
            }
        }
        // A finite 'flt ' value beyond Float's range is refused rather than encoded as infinity.
        XCTAssertNil(SMCValueCodec.encode(type: "flt ", size: 4, value: 1e39))
        // Huge finite values clamp instead of trapping.
        XCTAssertEqual(SMCValueCodec.encode(type: "ui8 ", size: 1, value: 1e300), [0xFF])
        XCTAssertEqual(SMCValueCodec.encode(type: "fpe2", size: 2, value: 1e300), [0xFF, 0xFF])
        XCTAssertEqual(SMCValueCodec.encode(type: "ui16", size: 2, value: -5), [0, 0])
        XCTAssertEqual(SMCValueCodec.string(fromFourCC: SMCValueCodec.fourCC("F0Md")), "F0Md")
    }

    func testFanTargetIsClampedToFanLimits() {
        XCTAssertEqual(SMCFanControl.clamp(rpm: 500, minRPM: 2317, maxRPM: 6800), 2317)
        XCTAssertEqual(SMCFanControl.clamp(rpm: 9000, minRPM: 2317, maxRPM: 6800), 6800)
        XCTAssertEqual(SMCFanControl.clamp(rpm: 4000, minRPM: 2317, maxRPM: 6800), 4000)
        XCTAssertEqual(SMCFanControl.clamp(rpm: .nan, minRPM: 2317, maxRPM: 6800), 2317)
    }

    func testFanCurveRuleIsSustainedButNeverFiresAnEvent() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(
            name: "Curve",
            metric: .maxTemperatureCelsius,
            op: .above,
            threshold: 70,
            durationSeconds: 5,
            action: .setFanCurve,
            fanCurve: [FanCurvePoint(temperatureCelsius: 50, rpmPercent: 20)]
        )
        var hot = TelemetrySnapshot()
        hot.sensors = SensorsSample(sensors: [
            SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: 80),
            SensorReading(id: "TB0T", label: "Battery", kind: .temperature, value: 95, isSimple: false)
        ])
        // The rule watches the hottest CPU/GPU reading, not unrelated sensors.
        XCTAssertEqual(hot.sensors.maxTemperatureCelsius, 80)

        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: hot, now: t0).isEmpty)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: hot, now: t0.addingTimeInterval(6)).isEmpty)
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))

        var cool = TelemetrySnapshot()
        cool.sensors = SensorsSample(sensors: [
            SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: 60)
        ])
        _ = evaluator.evaluate(rules: [rule], snapshot: cool, now: t0.addingTimeInterval(7))
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    func testCompactRateFormatting() {
        XCTAssertEqual(StatUnitFormatter.formatCompactRate(0, unit: .bytes), "0B")
        XCTAssertEqual(StatUnitFormatter.formatCompactRate(7_100, unit: .bytes), "7.1KB")
        XCTAssertEqual(StatUnitFormatter.formatCompactRate(13_200, unit: .bytes), "13KB")
        XCTAssertEqual(StatUnitFormatter.formatCompactRate(108_000_000, unit: .bytes), "108MB")
        XCTAssertEqual(StatUnitFormatter.formatCompactRate(1_500_000, unit: .bits), "12Mb")
    }

    func testDefaultLayoutIsCompactCombined() {
        let settings = AppSettings()
        XCTAssertTrue(settings.theme.combinedMode)
        let inMenubar = settings.modules.filter { $0.enabled && $0.showInCombined }.map(\.id)
        XCTAssertEqual(Set(inMenubar), [.cpu, .memory, .disks, .sensors])
        XCTAssertEqual(settings.modules.first { $0.id == .disks }?.displayMode, .pie)
        // Network keeps sampling for the popover even though it is not in the menubar.
        XCTAssertTrue(settings.modules.first { $0.id == .network }?.enabled ?? false)
    }
}

final class HistoryTests: XCTestCase {
    func testTieredHistoryAveragesIntoCoarserRanges() {
        var h = TieredHistory()
        for i in 1...10 { h.append(Double(i)) }
        XCTAssertEqual(h.values(.minute), (1...10).map(Double.init))
        // Two full 5-sample buckets: mean(1...5) = 3, mean(6...10) = 8.
        XCTAssertEqual(h.values(.fiveMinutes), [3, 8])
        // The hour bucket needs 60 samples before it emits a point.
        XCTAssertEqual(h.values(.hour), [])
        XCTAssertEqual(h.latest, 10)
    }

    func testTieredHistoryCapsPointsAndSkipsNonFinite() {
        var h = TieredHistory()
        for i in 0..<200 { h.append(Double(i)) }
        h.append(.nan)
        XCTAssertEqual(h.values(.minute).count, TieredHistory.pointsPerRange)
        XCTAssertEqual(h.values(.minute).last, 199)
        XCTAssertEqual(h.values(.hour).count, 3)
    }

    func testProcessSeriesDropsProcessesNotSeenRecently() {
        var series = ProcessSeries()
        series.record([(id: "1", value: 10), (id: "2", value: 20)])
        for _ in 0...ProcessSeries.expiry {
            series.record([(id: "1", value: 5)])
        }
        XCTAssertEqual(series.values(for: "1").count, min(ProcessSeries.capacity, ProcessSeries.expiry + 2))
        XCTAssertEqual(series.values(for: "2"), [])
        XCTAssertEqual(series.trackedCount, 1)
    }
}
