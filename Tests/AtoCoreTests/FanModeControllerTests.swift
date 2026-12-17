import XCTest
@testable import RulesKit
@testable import SettingsKit
@testable import AtoCore

private final class FakeFanControl: FanControlling, @unchecked Sendable {
    var isAvailable = true
    var lastError: String?
    var writes: [(index: Int, rpm: Double)] = []
    var restores: [Bool] = []
    var refreshCount = 0

    func setFanTargetRPM(fanIndex: Int, rpm: Double) { writes.append((fanIndex, rpm)) }
    func restoreAutomaticFans(wait: Bool) { restores.append(wait) }
    func refreshAvailability() { refreshCount += 1 }
}

private final class TestClock {
    var now = Date(timeIntervalSince1970: 1000)
    func advance(to seconds: TimeInterval) { now = Date(timeIntervalSince1970: 1000 + seconds) }
}

@MainActor
final class FanModeControllerTests: XCTestCase {
    private let minRPM = 2317.0
    private let maxRPM = 6800.0
    private var fake: FakeFanControl!
    private var clock: TestClock!
    private var chosen: [FanPreset] = []

    override func setUp() async throws {
        fake = FakeFanControl()
        clock = TestClock()
        chosen = []
    }

    private func makeController(_ preset: FanPreset) -> FanModeController {
        let clock = self.clock!
        return FanModeController(
            fanControl: fake,
            initialPreset: preset,
            onPresetChosen: { [weak self] in self?.chosen.append($0) },
            now: { clock.now }
        )
    }

    private func snapshot(temp: Double?, currentRPM: Double = 2317, manualFans: Bool = false) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        let sensors = temp.map {
            [SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: $0)]
        } ?? []
        let fans = (0..<2).map {
            FanReading(id: $0, label: "Fan \($0 + 1)", currentRPM: currentRPM, minRPM: minRPM, maxRPM: maxRPM, isManual: manualFans)
        }
        snap.sensors = SensorsSample(sensors: sensors, fans: fans, fanControlAvailable: true)
        return snap
    }

    private func rpm(_ percent: Double) -> Double { minRPM + percent / 100 * (maxRPM - minRPM) }

    private func assertWrites(_ expected: [Double], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fake.writes.map(\.index), Array(0..<expected.count), file: file, line: line)
        for (write, value) in zip(fake.writes, expected) {
            XCTAssertEqual(write.rpm, value, accuracy: 0.001, file: file, line: line)
        }
    }

    // MARK: - Presets

    func testAutomaticNoDemandWritesNothing() {
        let controller = makeController(.automatic)
        controller.tick(snapshot: snapshot(temp: 80), ruleDemandPercent: nil)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertTrue(fake.restores.isEmpty)
        XCTAssertFalse(controller.ownsFans)
        XCTAssertEqual(controller.status, .automatic)
    }

    func testSilentBelow72HoldsMin() {
        let controller = makeController(.silent)
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        assertWrites([2317, 2317])
        XCTAssertTrue(controller.ownsFans)
        XCTAssertEqual(controller.status, .preset(.silent))
    }

    func testBalancedAt70() {
        let controller = makeController(.balanced)
        controller.tick(snapshot: snapshot(temp: 70), ruleDemandPercent: nil)
        assertWrites([4558.5, 4558.5])
    }

    func testPresetCurveValues() {
        XCTAssertNil(FanPresetCurves.percent(for: .automatic, temperature: 80))
        XCTAssertEqual(FanPresetCurves.percent(for: .silent, temperature: 72), 0)
        XCTAssertEqual(FanPresetCurves.percent(for: .silent, temperature: 92), 80)
        XCTAssertEqual(FanPresetCurves.percent(for: .silent, temperature: 98), 100)
        XCTAssertEqual(FanPresetCurves.percent(for: .balanced, temperature: 50), 20)
        XCTAssertEqual(FanPresetCurves.percent(for: .balanced, temperature: 85), 85)
        XCTAssertEqual(FanPresetCurves.percent(for: .balanced, temperature: 93), 100)
        XCTAssertEqual(FanPresetCurves.percent(for: .cool, temperature: 30), 40)
        XCTAssertEqual(FanPresetCurves.percent(for: .cool, temperature: 65), 70)
        XCTAssertEqual(FanPresetCurves.percent(for: .cool, temperature: 80), 100)
        XCTAssertEqual(FanPresetCurves.percent(for: .fullBlast, temperature: 20), 100)
    }

    func testRuleDemandMaxMerge() {
        let controller = makeController(.balanced)
        controller.tick(snapshot: snapshot(temp: 50), ruleDemandPercent: 60)
        assertWrites([rpm(60), rpm(60)])
        XCTAssertEqual(controller.status, .presetWithRule(.balanced))

        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 50), ruleDemandPercent: 10)
        assertWrites([rpm(20), rpm(20)])
        XCTAssertEqual(controller.status, .preset(.balanced))
    }

    func testAutomaticWithDemand() {
        let controller = makeController(.automatic)
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: 40)
        assertWrites([rpm(40), rpm(40)])
        XCTAssertEqual(controller.status, .rule)
        XCTAssertTrue(controller.ownsFans)

        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        XCTAssertEqual(fake.restores, [false])
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertFalse(controller.ownsFans)
        XCTAssertEqual(controller.status, .automatic)
    }

    func testSkipSmallChanges() {
        let controller = makeController(.balanced)
        controller.tick(snapshot: snapshot(temp: 70), ruleDemandPercent: nil)
        XCTAssertEqual(fake.writes.count, 2)

        // 70.5 °C is 50.875 %: about 39 RPM higher, under the 100 RPM step.
        controller.tick(snapshot: snapshot(temp: 70.5), ruleDemandPercent: nil)
        XCTAssertEqual(fake.writes.count, 2)

        // 75 °C is 60 %: about 448 RPM higher.
        controller.tick(snapshot: snapshot(temp: 75), ruleDemandPercent: nil)
        XCTAssertEqual(fake.writes.count, 4)
    }

    // MARK: - Thermal guard

    func testThermalGuardHysteresis() {
        let controller = makeController(.balanced)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .preset(.balanced))
        clock.advance(to: 4)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .preset(.balanced))

        clock.advance(to: 5)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .thermalGuard)
        XCTAssertEqual(fake.writes.last?.rpm, 6800)

        clock.advance(to: 6)
        controller.tick(snapshot: snapshot(temp: 95), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .thermalGuard)

        clock.advance(to: 7)
        controller.tick(snapshot: snapshot(temp: 91.9), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .preset(.balanced))
    }

    func testGuardTimerRestartsWhenTemperatureDips() {
        let controller = makeController(.silent)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        clock.advance(to: 3)
        controller.tick(snapshot: snapshot(temp: 99), ruleDemandPercent: nil)
        clock.advance(to: 4)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        clock.advance(to: 8)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .preset(.silent))
        clock.advance(to: 9)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .thermalGuard)
    }

    func testGuardStaysLatchedAcrossMissingData() {
        let controller = makeController(.balanced)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        clock.advance(to: 5)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .thermalGuard)

        clock.advance(to: 6)
        controller.tick(snapshot: snapshot(temp: nil), ruleDemandPercent: nil)
        XCTAssertEqual(fake.restores, [false])
        XCTAssertFalse(controller.ownsFans)

        fake.writes = []
        clock.advance(to: 7)
        controller.tick(snapshot: snapshot(temp: 95), ruleDemandPercent: nil)
        assertWrites([6800, 6800])
        XCTAssertEqual(controller.status, .thermalGuard)

        clock.advance(to: 8)
        controller.tick(snapshot: snapshot(temp: 91.9), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .preset(.balanced))
    }

    func testGuardIgnoredInAutomaticWithoutDemand() {
        let controller = makeController(.automatic)
        for second in 0...10 {
            clock.advance(to: TimeInterval(second))
            controller.tick(snapshot: snapshot(temp: 105), ruleDemandPercent: nil)
        }
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(controller.status, .automatic)
        XCTAssertFalse(controller.ownsFans)
    }

    func testGuardOverridesManual() {
        let controller = makeController(.automatic)
        controller.enterManual(currentRPMs: [0: 3000, 1: 3000])
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        assertWrites([3000, 3000])
        XCTAssertEqual(controller.status, .manual)

        clock.advance(to: 5)
        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        assertWrites([6800, 6800])
        XCTAssertEqual(controller.status, .thermalGuard)

        clock.advance(to: 6)
        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 80), ruleDemandPercent: nil)
        assertWrites([3000, 3000])
        XCTAssertEqual(controller.status, .manual)
    }

    // MARK: - Lost data

    func testHelperLostMidControl() {
        let controller = makeController(.silent)
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        XCTAssertTrue(controller.ownsFans)

        fake.isAvailable = false
        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        XCTAssertEqual(fake.restores, [false])
        XCTAssertFalse(controller.ownsFans)
        XCTAssertEqual(controller.status, .unavailable)

        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        controller.tick(snapshot: snapshot(temp: 99), ruleDemandPercent: 80)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(fake.restores, [false])
    }

    func testMissingTemperatureHandsBackThenRetakes() {
        let controller = makeController(.silent)
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        XCTAssertEqual(fake.writes.count, 2)

        controller.tick(snapshot: snapshot(temp: nil), ruleDemandPercent: nil)
        XCTAssertEqual(fake.restores, [false])
        XCTAssertFalse(controller.ownsFans)
        XCTAssertEqual(controller.status, .automatic)

        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        assertWrites([2317, 2317])
        XCTAssertTrue(controller.ownsFans)
    }

    // MARK: - Selection and manual

    func testSelectPresetPersistsAndAutomaticHandsBack() {
        let controller = makeController(.automatic)
        controller.selectPreset(.cool)
        XCTAssertEqual(chosen, [.cool])
        XCTAssertEqual(controller.mode, .preset(.cool))

        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        XCTAssertTrue(controller.ownsFans)
        XCTAssertTrue(fake.restores.isEmpty)

        controller.selectPreset(.automatic)
        XCTAssertEqual(chosen, [.cool, .automatic])
        XCTAssertEqual(fake.restores, [false])
        XCTAssertFalse(controller.ownsFans)
        XCTAssertEqual(controller.mode, .preset(.automatic))
    }

    func testManualRememberedAndNotPersisted() {
        let controller = makeController(.automatic)
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        controller.enterManual(currentRPMs: [0: 2500, 1: 2600])
        controller.setManual(fanIndex: 0, rpm: 4000)
        assertWrites([4000])
        XCTAssertTrue(controller.ownsFans)
        XCTAssertTrue(chosen.isEmpty)
        XCTAssertEqual(controller.mode, .manual(targetsRPM: [0: 4000, 1: 2600]))

        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 80), ruleDemandPercent: 90)
        XCTAssertEqual(fake.writes.count, 1)
        XCTAssertEqual(fake.writes.first?.index, 1)
        XCTAssertEqual(fake.writes.first?.rpm, 2600)
        XCTAssertEqual(controller.status, .manual)
    }

    func testSetManualWaitsForAUsableTick() {
        let controller = makeController(.automatic)
        controller.enterManual(currentRPMs: [0: 2500, 1: 2600])
        // No usable tick yet: the target is stored, not written.
        controller.setManual(fanIndex: 0, rpm: 4000)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertFalse(controller.ownsFans)

        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        assertWrites([4000, 2600])

        // The latest tick was unusable (no temperature): store only.
        controller.tick(snapshot: snapshot(temp: nil), ruleDemandPercent: nil)
        fake.writes = []
        controller.setManual(fanIndex: 1, rpm: 5000)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(controller.mode, .manual(targetsRPM: [0: 4000, 1: 5000]))

        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        assertWrites([4000, 5000])
    }

    func testSetManualDuringGuardStoresUntilGuardClears() {
        let controller = makeController(.balanced)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        clock.advance(to: 5)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .thermalGuard)

        fake.writes = []
        controller.setManual(fanIndex: 0, rpm: 3000)
        XCTAssertTrue(fake.writes.isEmpty)

        clock.advance(to: 6)
        controller.tick(snapshot: snapshot(temp: 95, currentRPM: 6800), ruleDemandPercent: nil)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(controller.status, .thermalGuard)

        clock.advance(to: 7)
        controller.tick(snapshot: snapshot(temp: 91.9, currentRPM: 6800), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .manual)
        XCTAssertEqual(fake.writes.count, 1)
        XCTAssertEqual(fake.writes.first?.index, 0)
        XCTAssertEqual(fake.writes.first?.rpm, 3000)
    }

    func testSetManualFromPresetSwitchesToManual() {
        let controller = makeController(.silent)
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        fake.writes = []
        controller.setManual(fanIndex: 1, rpm: 4200)
        XCTAssertEqual(controller.mode, .manual(targetsRPM: [1: 4200]))
        assertWritesFor(index: 1, rpm: 4200)
        XCTAssertTrue(chosen.isEmpty)

        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 60, currentRPM: 2900), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .manual)
        // Fan 0 has no manual target, so it keeps its current speed (2900 vs 2317 last sent).
        XCTAssertEqual(fake.writes.count, 1)
        XCTAssertEqual(fake.writes.first?.index, 0)
        XCTAssertEqual(fake.writes.first?.rpm, 2900)
    }

    private func assertWritesFor(index: Int, rpm: Double, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fake.writes.count, 1, file: file, line: line)
        XCTAssertEqual(fake.writes.first?.index, index, file: file, line: line)
        XCTAssertEqual(fake.writes.first?.rpm, rpm, file: file, line: line)
    }

    func testManualFanWithoutTargetKeepsCurrentRPM() {
        let controller = makeController(.automatic)
        controller.enterManual(currentRPMs: [0: 3500])
        controller.tick(snapshot: snapshot(temp: 60, currentRPM: 2800), ruleDemandPercent: nil)
        assertWrites([3500, 2800])
    }

    // MARK: - Lifecycle

    func testReleaseForSleepAndQuitWait() {
        let controller = makeController(.silent)
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        controller.releaseForSleep(anyFanManual: false)
        XCTAssertEqual(fake.restores, [true])
        XCTAssertFalse(controller.ownsFans)
        XCTAssertEqual(controller.mode, .preset(.silent))

        fake.writes = []
        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        assertWrites([2317, 2317])

        controller.releaseForQuit(anyFanManual: false)
        XCTAssertEqual(fake.restores, [true, true])
        XCTAssertEqual(controller.mode, .preset(.silent))

        // Not owning and no manual fan: nothing to hand back.
        controller.releaseForQuit(anyFanManual: false)
        XCTAssertEqual(fake.restores, [true, true])
        // Not owning but a fan is manual: hand back anyway.
        controller.releaseForSleep(anyFanManual: true)
        XCTAssertEqual(fake.restores, [true, true, true])
    }

    func testReleaseForSleepClearsLatchedGuard() {
        let controller = makeController(.balanced)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        clock.advance(to: 5)
        controller.tick(snapshot: snapshot(temp: 100), ruleDemandPercent: nil)
        XCTAssertEqual(controller.status, .thermalGuard)

        controller.releaseForSleep(anyFanManual: false)
        fake.writes = []
        clock.advance(to: 600)
        controller.tick(snapshot: snapshot(temp: 95), ruleDemandPercent: nil)
        XCTAssertNotEqual(controller.status, .thermalGuard)
        let balanced95 = rpm(FanPresetCurves.percent(for: .balanced, temperature: 95) ?? 0)
        assertWrites([balanced95, balanced95])
    }

    func testPublishesOnlyOnChange() {
        let controller = makeController(.balanced)
        var statuses: [FanControlStatus] = []
        var modes: [FanControlMode] = []
        let s1 = controller.$status.dropFirst().sink { statuses.append($0) }
        let s2 = controller.$mode.dropFirst().sink { modes.append($0) }
        defer { s1.cancel(); s2.cancel() }

        for _ in 0..<3 { controller.tick(snapshot: snapshot(temp: 70), ruleDemandPercent: nil) }
        XCTAssertEqual(statuses, [.preset(.balanced)])

        controller.selectPreset(.balanced)
        XCTAssertTrue(modes.isEmpty)
        controller.enterManual(currentRPMs: [0: 3000])
        controller.enterManual(currentRPMs: [0: 3000])
        XCTAssertEqual(modes, [.manual(targetsRPM: [0: 3000])])
    }

    func testCheckLeftover() {
        let controller = makeController(.silent)
        controller.checkLeftover(snapshot: snapshot(temp: 60, manualFans: true))
        XCTAssertEqual(fake.restores, [false])

        controller.checkLeftover(snapshot: snapshot(temp: 60, manualFans: false))
        XCTAssertEqual(fake.restores, [false])

        controller.tick(snapshot: snapshot(temp: 60), ruleDemandPercent: nil)
        controller.checkLeftover(snapshot: snapshot(temp: 60, manualFans: true))
        XCTAssertEqual(fake.restores, [false])
    }

    func testNeedsSensors() {
        let controller = makeController(.automatic)
        XCTAssertFalse(controller.needsSensors)
        controller.selectPreset(.silent)
        XCTAssertTrue(controller.needsSensors)
        controller.enterManual(currentRPMs: [:])
        XCTAssertTrue(controller.needsSensors)
    }
}
