import AppKit
import XCTest
@testable import AtoCore
@testable import MenuUI
@testable import MenubarKit
@testable import RulesKit
@testable import SettingsKit

final class BatteryReadingParseTests: XCTestCase {
    private func parse(_ battery: [String: Any], temperature: Double? = nil, lidClosed: Bool? = nil) -> BatteryReading {
        BatteryReading.parse(battery: battery, temperature: temperature, lidClosed: lidClosed)
    }

    func testPercentIsCurrentOverMaxCapacity() {
        // Apple silicon reports percentages with a maximum of 100.
        XCTAssertEqual(parse(["CurrentCapacity": 64, "MaxCapacity": 100]).percent, 64)
        // Intel reports mAh.
        XCTAssertEqual(parse(["CurrentCapacity": 3000, "MaxCapacity": 6000]).percent, 50)
        XCTAssertEqual(parse(["CurrentCapacity": 5999, "MaxCapacity": 6000]).percent, 100)
    }

    func testPercentIsNilWhenACapacityIsMissingOrUnusable() {
        XCTAssertNil(parse([:]).percent)
        XCTAssertNil(parse(["CurrentCapacity": 64]).percent)
        XCTAssertNil(parse(["MaxCapacity": 100]).percent)
        XCTAssertNil(parse(["CurrentCapacity": 64, "MaxCapacity": 0]).percent)
    }

    func testPercentStaysInRange() {
        XCTAssertEqual(parse(["CurrentCapacity": 130, "MaxCapacity": 100]).percent, 100)
        XCTAssertEqual(parse(["CurrentCapacity": -4, "MaxCapacity": 100]).percent, 0)
    }

    func testCableStateFromRawAdapterDetails() {
        XCTAssertEqual(parse(["AppleRawAdapterDetails": [[String: Any]]()]).cableConnected, false)
        XCTAssertEqual(parse(["AppleRawAdapterDetails": [["Watts": 30]]]).cableConnected, true)
        XCTAssertNil(parse([:]).cableConnected)
    }

    func testFlagsComeFromTheRegistry() {
        let reading = parse(["IsCharging": true, "FullyCharged": false, "ExternalConnected": true])
        XCTAssertTrue(reading.isCharging)
        XCTAssertFalse(reading.isFullyCharged)
        XCTAssertTrue(reading.externalConnected)
        let empty = parse([:])
        XCTAssertFalse(empty.isCharging)
        XCTAssertFalse(empty.isFullyCharged)
        XCTAssertFalse(empty.externalConnected)
    }

    func testRegistryTemperatureIsInHundredthsOfADegree() {
        XCTAssertEqual(parse(["Temperature": 3050]).temperatureCelsius ?? 0, 30.5, accuracy: 0.001)
        XCTAssertNil(parse(["Temperature": 12000]).temperatureCelsius)
        XCTAssertNil(parse(["Temperature": -500]).temperatureCelsius)
        XCTAssertNil(parse([:]).temperatureCelsius)
    }

    func testSMCTemperatureWinsOverTheRegistry() {
        XCTAssertEqual(parse(["Temperature": 3050], temperature: 41.25).temperatureCelsius, 41.25)
        XCTAssertEqual(parse(["Temperature": 3050], temperature: nil).temperatureCelsius ?? 0, 30.5, accuracy: 0.001)
    }

    func testLidDefaultsToOpenWhenUnreadable() {
        XCTAssertFalse(parse([:], lidClosed: nil).isLidClosed)
        XCTAssertFalse(parse([:], lidClosed: false).isLidClosed)
        XCTAssertTrue(parse([:], lidClosed: true).isLidClosed)
    }

    func testParseSaysNothingAboutTheAdapter() {
        // The SMC key is read separately, so parsing alone knows neither yes nor no.
        XCTAssertNil(parse(["ExternalConnected": true]).isAdapterCut)
    }

    /// Reads only. It must not crash on any Mac, with or without a battery or an SMC.
    func testCurrentReadsWithoutCrashing() {
        let first = BatteryReading.current()
        let second = BatteryReading.current()
        if let percent = first.percent { XCTAssertTrue((0...100).contains(percent)) }
        if let temperature = second.temperatureCelsius { XCTAssertTrue((0...90).contains(temperature)) }
    }
}

final class BatterySampleCodingTests: XCTestCase {
    func testSampleWithoutThePausedFieldStillDecodes() throws {
        var sample = BatterySample()
        sample.hasBattery = true
        sample.chargePercent = 42
        sample.isPluggedIn = true
        let encoded = try JSONEncoder().encode(sample)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(object["adapterPausedByAtoBar"])
        object.removeValue(forKey: "adapterPausedByAtoBar")
        let old = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(BatterySample.self, from: old)
        XCTAssertEqual(decoded, sample)
        XCTAssertFalse(decoded.adapterPausedByAtoBar)
    }

    func testPausedFlagRoundTrips() throws {
        var sample = BatterySample()
        sample.adapterPausedByAtoBar = true
        let decoded = try JSONDecoder().decode(BatterySample.self, from: JSONEncoder().encode(sample))
        XCTAssertTrue(decoded.adapterPausedByAtoBar)
    }

    func testExternalPowerIncludesAnAdapterAtoBarPaused() {
        var sample = BatterySample()
        XCTAssertFalse(sample.hasExternalPower)
        sample.isPluggedIn = true
        XCTAssertTrue(sample.hasExternalPower)
        sample.isPluggedIn = false
        sample.adapterPausedByAtoBar = true
        XCTAssertTrue(sample.hasExternalPower)
    }
}

final class PowerSourceObserverTests: XCTestCase {
    private final class Token {}

    private final class Holder: @unchecked Sendable {
        var observer: PowerSourceObserver?
        init(_ observer: PowerSourceObserver?) { self.observer = observer }
    }

    /// Stopping drops the callback, so what it captured is freed, and a second stop does nothing.
    @MainActor
    func testStopReleasesTheCallbackOnce() {
        weak var weakToken: Token?
        var observer: PowerSourceObserver?
        autoreleasepool {
            let token = Token()
            weakToken = token
            observer = PowerSourceObserver(onChange: { _ = token })
        }
        XCTAssertNotNil(weakToken)
        observer?.stop()
        XCTAssertNil(weakToken)
        observer?.stop()
        observer = nil
    }

    /// The last reference can go on any thread, also while the main thread runs a callback.
    @MainActor
    func testDeinitFromAnotherThreadReleasesTheCallback() async {
        weak var weakToken: Token?
        var observer: PowerSourceObserver?
        autoreleasepool {
            let token = Token()
            weakToken = token
            observer = PowerSourceObserver(onChange: { _ = token })
        }
        let holder = Holder(observer.take())
        let done = expectation(description: "released on another thread")
        DispatchQueue.global().async {
            XCTAssertFalse(Thread.isMainThread)
            holder.observer = nil
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        // The context is freed on the main thread, so let it run.
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(weakToken)
    }

    @MainActor
    func testDeinitReleasesTheCallbackWithoutStop() {
        weak var weakToken: Token?
        autoreleasepool {
            let token = Token()
            weakToken = token
            let observer = PowerSourceObserver(onChange: { _ = token })
            _ = observer
        }
        XCTAssertNil(weakToken)
    }
}

final class AdapterPausedByAtoBarTests: XCTestCase {
    private func sample(percent: Double = 80, pluggedIn: Bool, paused: Bool) -> BatterySample {
        var battery = BatterySample()
        battery.hasBattery = true
        battery.chargePercent = percent
        battery.isPluggedIn = pluggedIn
        battery.adapterPausedByAtoBar = paused
        battery.state = pluggedIn ? .charging : .draining
        return battery
    }

    private func snapshot(_ battery: BatterySample) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.battery = battery
        return snap
    }

    func testRuleStaysQuietWhileAtoBarPausesTheAdapter() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(
            name: "Power source", enabled: true, metric: .powerSourceChanged, op: .changed,
            threshold: 0, durationSeconds: 0, cooldownSeconds: 0
        )
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: snapshot(sample(pluggedIn: true, paused: false)), now: t0).isEmpty)
        // The Mac now runs from the battery, but only because AtoBar cut the adapter.
        let paused = snapshot(sample(pluggedIn: false, paused: true))
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: paused, now: t0.addingTimeInterval(10)).isEmpty)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: paused, now: t0.addingTimeInterval(20)).isEmpty)
        // The cut ends and the cable is not there: a real unplug.
        let unplugged = snapshot(sample(pluggedIn: false, paused: false))
        XCTAssertEqual(evaluator.evaluate(rules: [rule], snapshot: unplugged, now: t0.addingTimeInterval(30)).count, 1)
        XCTAssertTrue(evaluator.evaluate(rules: [rule], snapshot: unplugged, now: t0.addingTimeInterval(40)).isEmpty)
    }

    func testHistoryStaysOnAC() {
        let paused = snapshot(sample(pluggedIn: false, paused: true))
        let values = HistoryMetric.values(from: paused, sampled: [.power], pingRecordable: false)
        XCTAssertEqual(values[.onAC], 1)
        let unplugged = snapshot(sample(pluggedIn: false, paused: false))
        XCTAssertEqual(HistoryMetric.values(from: unplugged, sampled: [.power], pingRecordable: false)[.onAC], 0)
    }

    func testPopoverTextWhilePaused() {
        let paused = sample(pluggedIn: false, paused: true)
        XCTAssertEqual(PowerLogic.stateText(paused), "Discharging")
        XCTAssertEqual(PowerLogic.sourceText(paused), "Adapter paused")
        XCTAssertEqual(PowerLogic.remainingCaption(paused), "Remaining")
        XCTAssertFalse(PowerLogic.isLow(sample(percent: 15, pluggedIn: false, paused: true)))
        XCTAssertTrue(PowerLogic.isLow(sample(percent: 15, pluggedIn: false, paused: false)))
        // The cut can show before the registry says unplugged: still no charging text.
        var stale = sample(pluggedIn: true, paused: true)
        stale.state = .charging
        XCTAssertEqual(PowerLogic.stateText(stale), "Discharging")
        XCTAssertEqual(PowerLogic.remainingCaption(stale), "Remaining")
        XCTAssertEqual(PowerLogic.sourceText(stale), "Adapter paused")
        XCTAssertNotEqual(PowerLogic.stateText(paused), "On battery")
    }

    /// macOS keeps a time to full while it holds the charge, and a sample from before a cut still has one.
    func testTimeRemainingRuleReadsOnlyATimeOfNow() {
        let evaluator = RuleEvaluator()
        let rule = RuleDefinition(
            name: "Time", enabled: true, metric: .batteryTimeRemainingMinutes, op: .below,
            threshold: 30, durationSeconds: 0, cooldownSeconds: 0
        )
        let t0 = Date(timeIntervalSince1970: 1000)
        func fires(_ change: (inout BatterySample) -> Void, pluggedIn: Bool, paused: Bool, at second: TimeInterval) -> Bool {
            var battery = sample(pluggedIn: pluggedIn, paused: paused)
            battery.timeRemainingMinutes = 10
            change(&battery)
            return !evaluator.evaluate(rules: [rule], snapshot: snapshot(battery), now: t0.addingTimeInterval(second)).isEmpty
        }
        XCTAssertTrue(fires({ _ in }, pluggedIn: false, paused: false, at: 0), "draining")
        XCTAssertTrue(fires({ _ in }, pluggedIn: true, paused: false, at: 10), "charging to full")
        XCTAssertFalse(fires({ $0.state = .paused }, pluggedIn: true, paused: false, at: 20), "held")
        XCTAssertFalse(fires({ $0.state = .charged }, pluggedIn: true, paused: false, at: 30), "full")
        XCTAssertFalse(fires({ _ in }, pluggedIn: true, paused: true, at: 40), "the time to full from before the cut")
        XCTAssertTrue(fires({ $0.state = .draining }, pluggedIn: false, paused: true, at: 50), "the cut drains")
    }

    /// Bolt, green and "Until full" only while the battery charges. Held, it shows its percentage.
    func testHeldChargeShowsNoChargingSigns() {
        var held = sample(pluggedIn: true, paused: false)
        held.state = .paused
        XCTAssertFalse(held.showsChargingSigns)
        XCTAssertEqual(PowerLogic.stateText(held), "Plugged in, not charging")
        XCTAssertEqual(PowerLogic.remainingCaption(held), "Plugged in, not charging")
        XCTAssertEqual(PowerLogic.remainingValue(held), "80%")
        XCTAssertNil(MenubarReadout.batteryTimeText(held))
        XCTAssertEqual(PowerLogic.headerSymbol(held), "powerplug", "the charger powers the Mac")
        let charging = sample(pluggedIn: true, paused: false)
        XCTAssertTrue(charging.showsChargingSigns)
        XCTAssertEqual(PowerLogic.remainingCaption(charging), "Until full")
        XCTAssertEqual(PowerLogic.headerSymbol(charging), "powerplug")
        XCTAssertEqual(PowerLogic.headerSymbol(sample(pluggedIn: false, paused: false)), "battery.75")
        XCTAssertEqual(PowerLogic.headerSymbol(sample(pluggedIn: false, paused: true)), "battery.75")
    }

    /// macOS sets its full flag while it holds the battery at its limit.
    func testFullOnlyFrom95Percent() {
        func state(_ percent: Double, charged: Bool = true, charging: Bool = false, pluggedIn: Bool = true) -> BatteryChargeState {
            BatterySample.chargeState(isCharged: charged, isCharging: charging, isPluggedIn: pluggedIn, percent: percent)
        }
        XCTAssertEqual(state(80), .paused)
        XCTAssertEqual(state(94.9), .paused)
        XCTAssertEqual(state(95), .charged)
        XCTAssertEqual(state(100), .charged)
        XCTAssertEqual(state(80, charging: true), .charging)
        XCTAssertEqual(state(80, charged: false), .paused)
        XCTAssertEqual(state(80, charged: false, pluggedIn: false), .draining)
        XCTAssertEqual(state(100, pluggedIn: false), .charged, "unplugged and full, as macOS says")
    }

    func testNoTimeToFullWhilePaused() {
        for state in [BatteryChargeState.charging, .charged] {
            var battery = sample(percent: 100, pluggedIn: true, paused: true)
            battery.state = state
            battery.timeRemainingMinutes = 25
            XCTAssertNil(MenubarReadout.batteryTimeText(battery), "\(state)")
            XCTAssertEqual(PowerLogic.remainingValue(battery), "--:--", "\(state)")
            XCTAssertEqual(PowerLogic.remainingCaption(battery), "Remaining", "\(state)")
        }
        // The same states without the pause keep their readings.
        var charged = sample(percent: 100, pluggedIn: true, paused: false)
        charged.state = .charged
        XCTAssertEqual(PowerLogic.remainingValue(charged), "100%")
        XCTAssertEqual(PowerLogic.remainingCaption(charged), "Full")
        var charging = sample(pluggedIn: true, paused: false)
        charging.timeRemainingMinutes = 25
        XCTAssertEqual(MenubarReadout.batteryTimeText(charging), "0:25")
    }

    func testTimeToEmptyShowsWhilePausedWhenKnown() {
        var battery = sample(pluggedIn: false, paused: true)
        battery.state = .draining
        battery.timeRemainingMinutes = 95
        XCTAssertEqual(MenubarReadout.batteryTimeText(battery), "1:35")
        XCTAssertEqual(PowerLogic.remainingValue(battery), "1:35")
        battery.timeRemainingMinutes = nil
        XCTAssertNil(MenubarReadout.batteryTimeText(battery))
        XCTAssertEqual(PowerLogic.remainingValue(battery), "--:--")
    }

    func testElectricalStripHidesTheAdapterInputWhilePaused() {
        let sensors = SensorsSample(sensors: [
            SensorReading(id: "PDTR", label: "In", kind: .power, value: 11.2),
            SensorReading(id: "VD0R", label: "V", kind: .voltage, value: 20.1),
            SensorReading(id: "ID0R", label: "A", kind: .amperage, value: 0.55),
            SensorReading(id: "PPBR", label: "Battery", kind: .power, value: -3)
        ])
        XCTAssertEqual(PowerLogic.electricalStrip(sensors), ["11.2 W in", "20.1 V", "0.55 A", "battery -3.0 W"])
        XCTAssertEqual(PowerLogic.electricalStrip(sensors, adapterPaused: true), ["battery -3.0 W"])
    }

    func testPopoverTextIsUnchangedWhenNotPaused() {
        XCTAssertEqual(PowerLogic.sourceText(sample(pluggedIn: true, paused: false)), "Adapter")
        XCTAssertEqual(PowerLogic.sourceText(sample(pluggedIn: false, paused: false)), "Battery")
        XCTAssertEqual(PowerLogic.stateText(sample(pluggedIn: false, paused: false)), "On battery")
    }

    func testPausedStringIsTranslated() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Bundle/Localization/vi.lproj/Localizable.strings")
        let strings = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
        XCTAssertEqual(strings["Adapter paused"], "Đã tạm ngắt nguồn sạc")
        XCTAssertNotNil(strings["Discharging"])
    }
}

@MainActor
final class AdapterPausedMenuBarTests: XCTestCase {
    private let theme = ThemePreferences()
    private let units = UnitPreferences()

    private func snapshot(percent: Double, pluggedIn: Bool, paused: Bool) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.battery.hasBattery = true
        snap.battery.chargePercent = percent
        snap.battery.isPluggedIn = pluggedIn
        snap.battery.adapterPausedByAtoBar = paused
        // The state from before the cut, when there is one: charging.
        snap.battery.state = pluggedIn ? .charging : .draining
        return snap
    }

    private func key(_ config: ModuleConfig, _ snap: TelemetrySnapshot) -> MetricRenderView.RenderKey? {
        let view = MetricRenderView(moduleID: .power, config: config, theme: theme, units: units)
        view.update(config: config, theme: theme, units: units, snapshot: snap, primaryHistory: [])
        return view.renderKey
    }

    private func iconConfig() -> ModuleConfig {
        ModuleConfig(id: .power, order: 0, displayMode: .text)
    }

    func testMenuBarShowsNoBoltWhilePaused() {
        let config = iconConfig()
        let charging = key(config, snapshot(percent: 60, pluggedIn: true, paused: false))
        let pausedAfterCut = key(config, snapshot(percent: 60, pluggedIn: false, paused: true))
        let pausedBeforeRegistryCatchesUp = key(config, snapshot(percent: 60, pluggedIn: true, paused: true))
        let unplugged = key(config, snapshot(percent: 60, pluggedIn: false, paused: false))
        XCTAssertNotEqual(charging, pausedBeforeRegistryCatchesUp)
        // Paused draws the same as plain battery power at a healthy level: no bolt, no green.
        XCTAssertEqual(pausedAfterCut, unplugged)
        XCTAssertEqual(pausedBeforeRegistryCatchesUp, unplugged)
    }

    func testMenuBarIsNotRedAt15PercentWhilePaused() {
        let config = iconConfig()
        let paused = key(config, snapshot(percent: 15, pluggedIn: false, paused: true))
        let unplugged = key(config, snapshot(percent: 15, pluggedIn: false, paused: false))
        XCTAssertNotEqual(paused, unplugged)
        XCTAssertFalse(try XCTUnwrap(paused).colors.contains(.systemRed))
        XCTAssertTrue(try XCTUnwrap(unplugged).colors.contains(.systemRed))
    }

    /// macOS holds the charge at the limit: on the charger, but no bolt and no green.
    func testMenuBarShowsNoBoltWhileTheChargeIsHeld() {
        let config = iconConfig()
        var held = snapshot(percent: 80, pluggedIn: true, paused: false)
        held.battery.state = .paused
        let charging = key(config, snapshot(percent: 80, pluggedIn: true, paused: false))
        let unplugged = key(config, snapshot(percent: 80, pluggedIn: false, paused: false))
        XCTAssertEqual(key(config, held), unplugged)
        XCTAssertNotEqual(charging, unplugged)
        XCTAssertFalse(try XCTUnwrap(key(config, held)).colors.contains(.systemGreen))
    }

    func testRenderKeyChangesWhenOnlyThePausedFlagChanges() {
        let config = iconConfig()
        let view = MetricRenderView(moduleID: .power, config: config, theme: theme, units: units)
        view.update(config: config, theme: theme, units: units, snapshot: snapshot(percent: 60, pluggedIn: true, paused: false), primaryHistory: [])
        let before = view.renderKey
        view.update(config: config, theme: theme, units: units, snapshot: snapshot(percent: 60, pluggedIn: true, paused: true), primaryHistory: [])
        XCTAssertNotEqual(view.renderKey, before)
    }

    func testTheReadingCarriesTheBatteryCurrent() {
        // The registry stores a negative current as a wrapped unsigned number.
        let wrapped = NSNumber(value: UInt64(bitPattern: Int64(-1_250)))
        XCTAssertEqual(BatteryReading.parse(battery: ["InstantAmperage": wrapped], temperature: nil, lidClosed: nil).batteryCurrentMa, -1_250)
        XCTAssertEqual(BatteryReading.parse(battery: ["Amperage": NSNumber(value: 300)], temperature: nil, lidClosed: nil).batteryCurrentMa, 300)
        XCTAssertNil(BatteryReading.parse(battery: [:], temperature: nil, lidClosed: nil).batteryCurrentMa)
    }
}
