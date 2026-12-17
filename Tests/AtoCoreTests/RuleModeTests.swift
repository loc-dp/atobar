import XCTest
@testable import RulesKit
@testable import SettingsKit
@testable import AtoCore

final class RuleModeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1000)

    private func cpuRule() -> RuleDefinition {
        RuleDefinition(name: "CPU", metric: .cpuUsage, op: .above, threshold: 80, durationSeconds: 5, cooldownSeconds: 60)
    }

    private func sensorsRule(durationSeconds: TimeInterval = 5) -> RuleDefinition {
        RuleDefinition(name: "Temp", metric: .maxTemperatureCelsius, op: .above, threshold: 70, durationSeconds: durationSeconds, cooldownSeconds: 60)
    }

    private func hotSnapshot(fresh: Set<ModuleID>? = nil) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.cpu.totalPercent = 90
        snap.sensors = SensorsSample(sensors: [
            SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: 85)
        ])
        snap.freshModules = fresh
        return snap
    }

    /// Evaluates at t0 and t0+6 so a 5 s rule becomes sustained (and fires once).
    private func makeSustained(_ evaluator: RuleEvaluator, rules: [RuleDefinition]) {
        _ = evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t0)
        _ = evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t0.addingTimeInterval(6))
    }

    func testSourceModuleMapping() {
        XCTAssertEqual(RuleMetric.cpuUsage.sourceModule, .cpu)
        XCTAssertEqual(RuleMetric.loadAverage1m.sourceModule, .cpu)
        XCTAssertEqual(RuleMetric.memoryPressure.sourceModule, .memory)
        XCTAssertEqual(RuleMetric.freeMemoryPercent.sourceModule, .memory)
        XCTAssertEqual(RuleMetric.freeDiskSpacePercent.sourceModule, .disks)
        XCTAssertEqual(RuleMetric.maxTemperatureCelsius.sourceModule, .sensors)
        for m in [RuleMetric.batteryLevelPercent, .batteryTimeRemainingMinutes, .bluetoothBatteryPercent, .powerSourceChanged] {
            XCTAssertEqual(m.sourceModule, .power)
        }
        for m in [RuleMetric.internetConnected, .publicIPChanged, .ipv4Changed, .ipv6Changed, .wifiSSIDChanged] {
            XCTAssertEqual(m.sourceModule, .network)
        }
        XCTAssertNil(RuleMetric.hotkeyPressed.sourceModule)
    }

    func testSkippedRuleKeepsItsTimerAndSustainedState() {
        let evaluator = RuleEvaluator()
        let rule = cpuRule()
        makeSustained(evaluator, rules: [rule])
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))

        // Locked tick: only sensors were sampled, cpu values are stale.
        let events = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(fresh: [.sensors]), now: t0.addingTimeInterval(11))
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
        XCTAssertTrue(evaluator.skippedRuleIDs.contains(rule.id))
    }

    func testSkippedRuleDoesNotFireOrAdvanceItsTimer() {
        let evaluator = RuleEvaluator()
        let rule = cpuRule()
        _ = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0)
        // Skipped for a long time: the gap must not count as elapsed.
        let events = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(fresh: [.sensors]), now: t0.addingTimeInterval(600))
        XCTAssertTrue(events.isEmpty)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
        XCTAssertTrue(evaluator.skippedRuleIDs.contains(rule.id))
    }

    func testFreshRuleIsEvaluatedWhenItsModuleWasSampled() {
        let evaluator = RuleEvaluator()
        let rule = sensorsRule()
        _ = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(fresh: [.sensors]), now: t0)
        let events = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(fresh: [.sensors]), now: t0.addingTimeInterval(6))
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(evaluator.skippedRuleIDs.isEmpty)
    }

    /// A rule just enabled on a module that is not sampled yet (rule modules update asynchronously)
    /// sees the default 0 / empty value; the normal-mode snapshot's `freshModules` must keep it quiet.
    func testNormalModeRuleOnUnsampledModuleDoesNotFire() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(name: "Cold", metric: .maxTemperatureCelsius, op: .below, threshold: 10, durationSeconds: 0, cooldownSeconds: 60)
        var snap = TelemetrySnapshot()          // sensors never sampled: the default 0 would match "below 10"
        snap.freshModules = [.cpu]              // what a normal tick samples
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: snap, now: t0).isEmpty)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: snap, now: t0.addingTimeInterval(1)).isEmpty)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))

        snap.freshModules = [.cpu, .sensors]    // sampled, but there is still no temperature reading: no value
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: snap, now: t0.addingTimeInterval(2)).isEmpty)

        snap = snapshot(temperature: 5, fresh: [.cpu, .sensors]) // a real cold reading: it may fire
        XCTAssertEqual(evaluator.evaluate(rules: [rule], snapshot: snap, now: t0.addingTimeInterval(3)).count, 1)
    }

    func testFreshEvaluationClearsSkippedID() {
        let evaluator = RuleEvaluator()
        let rule = sensorsRule()
        _ = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(fresh: []), now: t0)
        XCTAssertTrue(evaluator.skippedRuleIDs.contains(rule.id))

        _ = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(fresh: [.sensors]), now: t0.addingTimeInterval(1))
        XCTAssertFalse(evaluator.skippedRuleIDs.contains(rule.id))
    }

    /// A skip during normal mode must not make unlock reset the rule's timer.
    @MainActor
    func testNormalModeSkipThenFreshKeepsTimerAcrossUnlock() {
        let coordinator = RuleCoordinator()
        let rule = sensorsRule()
        _ = coordinator.evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(fresh: []), now: t0.addingTimeInterval(-1))
        XCTAssertTrue(coordinator.evaluator.skippedRuleIDs.contains(rule.id))
        makeSustained(coordinator.evaluator, rules: [rule])
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.contains(rule.id))

        coordinator.samplingModeChanged(from: .reduced, to: .normal)

        _ = coordinator.evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0.addingTimeInterval(7))
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.contains(rule.id))
    }

    func testResetNilClearsAllTimersAndSustainedState() {
        let evaluator = RuleEvaluator()
        let rule = cpuRule()
        makeSustained(evaluator, rules: [rule])
        evaluator.reset(ruleIDs: nil)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
        // Next evaluation at the same high value starts a fresh timer.
        let t = t0.addingTimeInterval(100)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t).isEmpty)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
        _ = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t.addingTimeInterval(6))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    func testResetWithIDsClearsOnlyThoseRules() {
        let evaluator = RuleEvaluator()
        let cpu = cpuRule()
        let temp = sensorsRule()
        makeSustained(evaluator, rules: [cpu, temp])
        XCTAssertTrue(evaluator.sustainedRuleIDs.isSuperset(of: [cpu.id, temp.id]))

        // Locked: sensors sampled throughout, cpu skipped.
        _ = evaluator.evaluate(rules: [cpu, temp], snapshot: hotSnapshot(fresh: [.sensors]), now: t0.addingTimeInterval(11))
        XCTAssertEqual(evaluator.skippedRuleIDs, [cpu.id])

        evaluator.reset(ruleIDs: evaluator.skippedRuleIDs)
        _ = evaluator.evaluate(rules: [cpu, temp], snapshot: hotSnapshot(), now: t0.addingTimeInterval(12))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(temp.id))
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(cpu.id))
    }

    @MainActor
    func testWakeResetsAllTimers() {
        let coordinator = RuleCoordinator()
        let cpu = cpuRule()
        let temp = sensorsRule()
        let rules = [cpu, temp]
        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t0)
        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t0.addingTimeInterval(6))
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.isSuperset(of: [cpu.id, temp.id]))

        coordinator.samplingModeChanged(from: .stopped, to: .normal)

        let t = t0.addingTimeInterval(7)
        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t)
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.isEmpty)
        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t.addingTimeInterval(6))
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.isSuperset(of: [cpu.id, temp.id]))
    }

    @MainActor
    func testUnlockResetsOnlySkippedRules() {
        let coordinator = RuleCoordinator()
        let cpu = cpuRule()
        let temp = sensorsRule()
        let rules = [cpu, temp]
        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t0)
        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t0.addingTimeInterval(6))

        coordinator.samplingModeChanged(from: .normal, to: .reduced)
        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(fresh: [.sensors]), now: t0.addingTimeInterval(11))
        coordinator.samplingModeChanged(from: .reduced, to: .normal)
        XCTAssertTrue(coordinator.evaluator.skippedRuleIDs.isEmpty)

        _ = coordinator.evaluator.evaluate(rules: rules, snapshot: hotSnapshot(), now: t0.addingTimeInterval(12))
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.contains(temp.id))
        XCTAssertFalse(coordinator.evaluator.sustainedRuleIDs.contains(cpu.id))
    }

    @MainActor
    func testEnteringStoppedChangesNothing() {
        let coordinator = RuleCoordinator()
        let cpu = cpuRule()
        _ = coordinator.evaluator.evaluate(rules: [cpu], snapshot: hotSnapshot(), now: t0)
        _ = coordinator.evaluator.evaluate(rules: [cpu], snapshot: hotSnapshot(), now: t0.addingTimeInterval(6))
        coordinator.samplingModeChanged(from: .normal, to: .stopped)
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.contains(cpu.id))
    }

    func testModulesForRules() {
        let cpu = cpuRule()
        let curve = RuleDefinition(
            name: "Curve", metric: .maxTemperatureCelsius, op: .above, threshold: 60,
            action: .setFanCurve, fanCurve: [FanCurvePoint(temperatureCelsius: 50, rpmPercent: 20)]
        )
        let hotkey = RuleDefinition(name: "Key", metric: .hotkeyPressed, op: .pressed, hotkeyCode: 1)
        let disabledDisk = RuleDefinition(name: "Disk", enabled: false, metric: .freeDiskSpacePercent, op: .below, threshold: 10)
        XCTAssertEqual(RuleCoordinator.modules(for: [cpu, curve, hotkey, disabledDisk]), [.cpu, .sensors])
    }

    func testFanActionsAddSensors() {
        let auto = RuleDefinition(name: "Auto", metric: .cpuUsage, op: .below, threshold: 10, action: .setFanAutomatic)
        XCTAssertEqual(RuleCoordinator.modules(for: [auto]), [.cpu, .sensors])
    }

    private func curveRule(percent: Double) -> RuleDefinition {
        RuleDefinition(
            name: "Curve \(percent)", metric: .maxTemperatureCelsius, op: .above, threshold: 60,
            durationSeconds: 0, action: .setFanCurve,
            fanCurve: [FanCurvePoint(temperatureCelsius: 50, rpmPercent: percent)]
        )
    }

    @MainActor
    func testFanDemandMaxAcrossSustainedCurves() {
        let coordinator = RuleCoordinator()
        coordinator.processTick(rules: [curveRule(percent: 30), curveRule(percent: 70)], snapshot: hotSnapshot())
        XCTAssertEqual(coordinator.fanDemandPercent, 70)
    }

    /// Hottest 85 C, CPU group 60 C, GPU group 50 C.
    private func splitSensorSnapshot(includeGPU: Bool = true) -> TelemetrySnapshot {
        var snap = hotSnapshot()
        var readings = [
            SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: 85),
            SensorReading(id: "group.cpu.p", label: "CPU", kind: .temperature, value: 60)
        ]
        if includeGPU { readings.append(SensorReading(id: "group.gpu", label: "GPU", kind: .temperature, value: 50)) }
        snap.sensors = SensorsSample(sensors: readings)
        return snap
    }

    private func sensorCurve(_ sensor: FanCurveSensor) -> RuleDefinition {
        RuleDefinition(
            name: "Curve \(sensor)", metric: .cpuUsage, op: .above, threshold: 50, durationSeconds: 0,
            action: .setFanCurve,
            fanCurve: [FanCurvePoint(temperatureCelsius: 40, rpmPercent: 0), FanCurvePoint(temperatureCelsius: 90, rpmPercent: 100)],
            fanCurveSensor: sensor
        )
    }

    @MainActor
    func testFanCurveFollowsItsChosenSensor() {
        // Curve: 0% at 40 C rising to 100% at 90 C, so 85 -> 90%, 60 -> 40%, 50 -> 20%.
        let expected: [(FanCurveSensor, Double)] = [(.hottest, 90), (.cpu, 40), (.gpu, 20)]
        for (sensor, percent) in expected {
            let coordinator = RuleCoordinator()
            coordinator.processTick(rules: [sensorCurve(sensor)], snapshot: splitSensorSnapshot())
            XCTAssertEqual(coordinator.fanDemandPercent ?? -1, percent, accuracy: 0.01, "\(sensor)")
        }
    }

    @MainActor
    func testFanCurveOnMissingSensorAsksForNothingWhileOthersStillCount() {
        let coordinator = RuleCoordinator()
        coordinator.processTick(rules: [sensorCurve(.gpu)], snapshot: splitSensorSnapshot(includeGPU: false))
        XCTAssertNil(coordinator.fanDemandPercent)

        coordinator.processTick(rules: [sensorCurve(.gpu), sensorCurve(.cpu)], snapshot: splitSensorSnapshot(includeGPU: false))
        XCTAssertEqual(coordinator.fanDemandPercent ?? -1, 40, accuracy: 0.01)
    }

    func testFanCurveSensorDefaultsToHottestWhenAbsentOrUnknown() throws {
        let absent = #"{"metric":"cpuUsage","op":"above","action":"setFanCurve"}"#
        XCTAssertEqual(try JSONDecoder().decode(RuleDefinition.self, from: Data(absent.utf8)).fanCurveSensor, .hottest)
        let unknown = #"{"metric":"cpuUsage","op":"above","action":"setFanCurve","fanCurveSensor":"ssd"}"#
        XCTAssertEqual(try JSONDecoder().decode(RuleDefinition.self, from: Data(unknown.utf8)).fanCurveSensor, .hottest)
        let gpu = #"{"metric":"cpuUsage","op":"above","action":"setFanCurve","fanCurveSensor":"gpu"}"#
        XCTAssertEqual(try JSONDecoder().decode(RuleDefinition.self, from: Data(gpu.utf8)).fanCurveSensor, .gpu)
    }

    @MainActor
    func testSetFanAutomaticBlocksDemand() {
        let coordinator = RuleCoordinator()
        let auto = RuleDefinition(
            name: "Auto", metric: .cpuUsage, op: .above, threshold: 50, durationSeconds: 0, action: .setFanAutomatic
        )
        coordinator.processTick(rules: [curveRule(percent: 30), curveRule(percent: 70)], snapshot: hotSnapshot())
        XCTAssertEqual(coordinator.fanDemandPercent, 70)
        coordinator.processTick(rules: [curveRule(percent: 30), curveRule(percent: 70), auto], snapshot: hotSnapshot())
        XCTAssertNil(coordinator.fanDemandPercent)
    }

    @MainActor
    func testNoTemperatureNoDemand() {
        let coordinator = RuleCoordinator()
        let rule = RuleDefinition(
            name: "Curve on CPU", metric: .cpuUsage, op: .above, threshold: 50, durationSeconds: 0,
            action: .setFanCurve, fanCurve: [FanCurvePoint(temperatureCelsius: 50, rpmPercent: 40)]
        )
        var snap = TelemetrySnapshot()
        snap.cpu.totalPercent = 90
        coordinator.processTick(rules: [rule], snapshot: snap)
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.contains(rule.id))
        XCTAssertNil(coordinator.fanDemandPercent)

        coordinator.processTick(rules: [rule], snapshot: hotSnapshot())
        XCTAssertEqual(coordinator.fanDemandPercent, 40)
    }

    @MainActor
    func testNoSustainedCurveNoDemand() {
        let coordinator = RuleCoordinator()
        var rule = curveRule(percent: 50)
        rule.threshold = 90
        coordinator.processTick(rules: [rule], snapshot: hotSnapshot())
        XCTAssertNil(coordinator.fanDemandPercent)
    }

    // MARK: - Unavailable values

    private func gpuSnapshot(_ watts: Double?) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.gpu.powerWatts = watts
        return snap
    }

    /// No GPU power reading (IOReport not primed yet, or gone) is a skip: the timer and sustained state survive.
    func testGPUPowerWithoutDataKeepsTimerAndSustainedState() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(name: "GPU", metric: .gpuPowerWatts, op: .above, threshold: 0.3, durationSeconds: 5, cooldownSeconds: 60)
        _ = evaluator.evaluate(rules: [rule], snapshot: gpuSnapshot(1.0), now: t0)
        _ = evaluator.evaluate(rules: [rule], snapshot: gpuSnapshot(1.0), now: t0.addingTimeInterval(6))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))

        for offset in [7.0, 8.0] {
            XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: gpuSnapshot(nil), now: t0.addingTimeInterval(offset)).isEmpty)
            XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
            XCTAssertFalse(evaluator.skippedRuleIDs.contains(rule.id))
        }

        // Original start time kept: still sustained straight away once power is back.
        _ = evaluator.evaluate(rules: [rule], snapshot: gpuSnapshot(1.0), now: t0.addingTimeInterval(9))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    func testSSDRuleWithoutDataKeepsTimerAndSustainedState() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(name: "SSD", metric: .ssdTemperatureCelsius, op: .above, threshold: 50, durationSeconds: 5, cooldownSeconds: 60)
        var withData = TelemetrySnapshot()
        withData.disk.smartDisks = [SMARTDiskStatus(id: "a", deviceName: "A", temperatureCelsius: 60, hasHealthData: true)]
        var noData = TelemetrySnapshot()
        noData.disk.smartDisks = [SMARTDiskStatus(id: "a", deviceName: "A", temperatureCelsius: 60, hasHealthData: false)]

        _ = evaluator.evaluate(rules: [rule], snapshot: withData, now: t0)
        _ = evaluator.evaluate(rules: [rule], snapshot: withData, now: t0.addingTimeInterval(6))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))

        for (offset, snap) in [(7.0, noData), (8.0, TelemetrySnapshot())] {
            _ = evaluator.evaluate(rules: [rule], snapshot: snap, now: t0.addingTimeInterval(offset))
            XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
            XCTAssertFalse(evaluator.skippedRuleIDs.contains(rule.id))
        }

        _ = evaluator.evaluate(rules: [rule], snapshot: withData, now: t0.addingTimeInterval(9))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    /// A rule that never had data does not become sustained while there is none.
    func testGPUPowerWithoutDataNeverStartsATimer() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(name: "GPU", metric: .gpuPowerWatts, op: .below, threshold: 100, durationSeconds: 0, cooldownSeconds: 0)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: gpuSnapshot(nil), now: t0).isEmpty)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    // MARK: - Stale state, .changed duration, missing temperature, fan curve hysteresis

    private func snapshot(temperature: Double?, fresh: Set<ModuleID>? = nil) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        if let temperature {
            snap.sensors = SensorsSample(sensors: [
                SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: temperature)
            ])
        }
        snap.freshModules = fresh
        return snap
    }

    /// A rule that was disabled and enabled again must serve its duration from scratch.
    func testReenabledRuleRestartsItsDuration() {
        let evaluator = RuleEvaluator()
        let rule = cpuRule()
        makeSustained(evaluator, rules: [rule])
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))

        var disabled = rule
        disabled.enabled = false
        _ = evaluator.evaluate(rules: [disabled], snapshot: hotSnapshot(), now: t0.addingTimeInterval(7))

        let events = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0.addingTimeInterval(8))
        XCTAssertTrue(events.isEmpty)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
        _ = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0.addingTimeInterval(14))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    func testDeletedRuleThenSameIDRestartsItsDuration() {
        let evaluator = RuleEvaluator()
        let rule = cpuRule()
        makeSustained(evaluator, rules: [rule])
        _ = evaluator.evaluate(rules: [], snapshot: hotSnapshot(), now: t0.addingTimeInterval(7))
        _ = evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0.addingTimeInterval(8))
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    func testReenabledRuleForgetsItsCooldown() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(name: "CPU", metric: .cpuUsage, op: .above, threshold: 80, durationSeconds: 0, cooldownSeconds: 600)
        XCTAssertEqual(evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0).count, 1)
        var disabled = rule
        disabled.enabled = false
        _ = evaluator.evaluate(rules: [disabled], snapshot: hotSnapshot(), now: t0.addingTimeInterval(1))
        XCTAssertEqual(evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0.addingTimeInterval(2)).count, 1)
    }

    @MainActor
    func testReenabledFanCurveRuleRestartsItsDuration() {
        let coordinator = RuleCoordinator()
        var rule = curveRule(percent: 50)
        rule.durationSeconds = 5
        _ = coordinator.evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0)
        _ = coordinator.evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0.addingTimeInterval(6))
        XCTAssertTrue(coordinator.evaluator.sustainedRuleIDs.contains(rule.id))

        var disabled = rule
        disabled.enabled = false
        _ = coordinator.evaluator.evaluate(rules: [disabled], snapshot: hotSnapshot(), now: t0.addingTimeInterval(7))
        _ = coordinator.evaluator.evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0.addingTimeInterval(8))
        XCTAssertFalse(coordinator.evaluator.sustainedRuleIDs.contains(rule.id))
    }

    /// A "changed" match lasts one tick, so a leftover duration must not stop it from firing.
    func testChangedRuleIgnoresDuration() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(
            name: "SSID", metric: .wifiSSIDChanged, op: .changed, durationSeconds: 5, cooldownSeconds: 0
        )
        var home = TelemetrySnapshot()
        home.network.wifiSSID = "Home"
        var cafe = TelemetrySnapshot()
        cafe.network.wifiSSID = "Cafe"
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: home, now: t0).isEmpty)
        XCTAssertEqual(evaluator.evaluate(rules: [rule], snapshot: cafe, now: t0.addingTimeInterval(1)).count, 1)
    }

    /// No temperature reading is "no value", not 0 degrees: a "below" rule must stay quiet.
    func testBelowRuleDoesNotFireWithoutTemperature() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(name: "Cold", metric: .maxTemperatureCelsius, op: .below, threshold: 10, durationSeconds: 0, cooldownSeconds: 0)
        let none = snapshot(temperature: nil, fresh: [.sensors])
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: none, now: t0).isEmpty)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
        XCTAssertEqual(
            evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 5, fresh: [.sensors]), now: t0.addingTimeInterval(1)).count, 1
        )
    }

    func testMissingTemperatureKeepsSustainedState() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(name: "Hot", metric: .maxTemperatureCelsius, op: .above, threshold: 70, durationSeconds: 0, cooldownSeconds: 60)
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 85), now: t0)
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: nil), now: t0.addingTimeInterval(1))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    /// An active fan curve rule holds until the temperature is 3 degrees under its threshold.
    func testFanCurveRuleHoldsUntilThreeDegreesBelowThreshold() {
        let evaluator = RuleEvaluator()
        let rule = curveRule(percent: 50) // above 60, no duration
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 59), now: t0)
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id), "A rule that has not triggered yet gets no margin")

        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 65), now: t0.addingTimeInterval(1))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 58), now: t0.addingTimeInterval(2))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 57.5), now: t0.addingTimeInterval(3))
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 56.9), now: t0.addingTimeInterval(4))
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))

        // Off again: the margin is gone, so 59 does not switch it back on.
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 59), now: t0.addingTimeInterval(5))
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
    }

    /// Other actions keep the exact threshold.
    func testNonFanRuleHasNoHysteresis() {
        let evaluator = RuleEvaluator()
        let rule = sensorsRule(durationSeconds: 0)
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 75), now: t0)
        XCTAssertTrue(evaluator.sustainedRuleIDs.contains(rule.id))
        _ = evaluator.evaluate(rules: [rule], snapshot: snapshot(temperature: 69), now: t0.addingTimeInterval(1))
        XCTAssertFalse(evaluator.sustainedRuleIDs.contains(rule.id))
    }
}
