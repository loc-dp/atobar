import XCTest
import AppKit
@testable import MenubarKit
@testable import SettingsKit
@testable import AtoCore

final class MenubarClockTests: XCTestCase {
    func testPeriodIsOneSecondOnlyWhenSecondsOrFlashingSeparatorsShow() {
        XCTAssertEqual(MenubarClock.period(displayMode: .text, showSeconds: false, flashSeparators: false), 60)
        XCTAssertEqual(MenubarClock.period(displayMode: .text, showSeconds: true, flashSeparators: false), 1)
        XCTAssertEqual(MenubarClock.period(displayMode: .text, showSeconds: false, flashSeparators: true), 1)
        // The analog and fuzzy clocks show neither seconds nor separators.
        XCTAssertEqual(MenubarClock.period(displayMode: .analog, showSeconds: true, flashSeparators: true), 60)
        XCTAssertEqual(MenubarClock.period(displayMode: .fuzzy, showSeconds: true, flashSeparators: true), 60)
    }

    func testNextBoundaryIsTheNextWholeSecondOrMinute() {
        let mid = Date(timeIntervalSinceReferenceDate: 1_000.3)
        XCTAssertEqual(MenubarClock.nextBoundary(after: mid, period: 1).timeIntervalSinceReferenceDate, 1_001)
        XCTAssertEqual(MenubarClock.nextBoundary(after: mid, period: 60).timeIntervalSinceReferenceDate, 1_020)
        // On a boundary, the next one is a full period later, never the same instant.
        let onSecond = Date(timeIntervalSinceReferenceDate: 1_020)
        XCTAssertEqual(MenubarClock.nextBoundary(after: onSecond, period: 1).timeIntervalSinceReferenceDate, 1_021)
        XCTAssertEqual(MenubarClock.nextBoundary(after: onSecond, period: 60).timeIntervalSinceReferenceDate, 1_080)
    }

    func testMinuteBoundaryIsSecondZeroOnTheLocalClock() {
        let now = Date(timeIntervalSinceReferenceDate: 789_012_345.678)
        let next = MenubarClock.nextBoundary(after: now, period: 60)
        XCTAssertGreaterThan(next, now)
        XCTAssertLessThanOrEqual(next.timeIntervalSince(now), 60)
        XCTAssertEqual(Calendar.current.component(.second, from: next), 0)
        XCTAssertEqual(next.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1), 0)
    }
}

/// `update` asks for a redraw exactly when the render key changes, so these check the key.
@MainActor
final class MetricRenderViewRedrawTests: XCTestCase {
    private let theme = ThemePreferences()
    private let units = UnitPreferences()

    private func makeView(_ config: ModuleConfig) -> MetricRenderView {
        MetricRenderView(moduleID: config.id, config: config, theme: theme, units: units)
    }

    /// Runs one update and reports whether its render key differs from the previous one.
    private func redraws(
        _ view: MetricRenderView,
        config: ModuleConfig,
        theme: ThemePreferences? = nil,
        snapshot: TelemetrySnapshot,
        history: [Double] = []
    ) -> Bool {
        let before = view.renderKey
        view.update(config: config, theme: theme ?? self.theme, units: units, snapshot: snapshot, primaryHistory: history)
        XCTAssertNotNil(view.renderKey)
        return view.renderKey != before
    }

    private func gpuSnapshot(_ percent: Double) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.gpu.utilizationPercent = percent
        return snap
    }

    func testSameTextSkipsTheRedraw() {
        let config = ModuleConfig(id: .gpu, order: 0, displayMode: .text)
        let view = makeView(config)
        XCTAssertTrue(redraws(view, config: config, snapshot: gpuSnapshot(42)))
        XCTAssertFalse(redraws(view, config: config, snapshot: gpuSnapshot(42)))
        // 42.2% still reads "42%".
        XCTAssertFalse(redraws(view, config: config, snapshot: gpuSnapshot(42.2)))
        XCTAssertTrue(redraws(view, config: config, snapshot: gpuSnapshot(43)))
    }

    func testSeverityColorChangeRedraws() {
        // CPU text turns orange at 80%; 79.6% and 80.4% both read "80%".
        let config = ModuleConfig(id: .cpu, order: 0, displayMode: .text)
        let view = makeView(config)
        var snap = TelemetrySnapshot()
        snap.cpu.totalPercent = 79.6
        _ = redraws(view, config: config, snapshot: snap)
        snap.cpu.totalPercent = 80.4
        XCTAssertTrue(redraws(view, config: config, snapshot: snap))
    }

    func testConfigOrThemeChangeRedraws() {
        var config = ModuleConfig(id: .gpu, order: 0, displayMode: .text)
        let view = makeView(config)
        _ = redraws(view, config: config, snapshot: gpuSnapshot(42))
        config.showLabels.toggle()
        XCTAssertTrue(redraws(view, config: config, snapshot: gpuSnapshot(42)))

        let narrow = view.intrinsicContentSize.width
        var large = theme
        large.fontSize = .large
        XCTAssertTrue(redraws(view, config: config, theme: large, snapshot: gpuSnapshot(42)))
        XCTAssertGreaterThan(view.intrinsicContentSize.width, narrow)
    }

    func testGraphShiftRedrawsEvenWhenTheNewestValueRepeats() {
        let config = ModuleConfig(id: .gpu, order: 0, displayMode: .sparkline)
        let view = makeView(config)
        let history = (0..<60).map { Double($0 % 7) * 10 }
        _ = redraws(view, config: config, snapshot: gpuSnapshot(30), history: history)
        XCTAssertFalse(redraws(view, config: config, snapshot: gpuSnapshot(30), history: history))
        // One new sample equal to the last one: the line still moves left by one step.
        let shifted = Array(history.dropFirst()) + [history.last!]
        XCTAssertTrue(redraws(view, config: config, snapshot: gpuSnapshot(30), history: shifted))
        // Values older than the graph shows do not count.
        let olderOnly = [99] + Array(shifted.dropFirst())
        XCTAssertFalse(redraws(view, config: config, snapshot: gpuSnapshot(30), history: olderOnly))
    }

    func testNetworkTextAndBarsRedraw() {
        let config = ModuleConfig(id: .network, order: 0, displayMode: .opposed)
        let view = makeView(config)
        var snap = TelemetrySnapshot()
        snap.network.downloadBytesPerSec = 1_000
        let down = Array(repeating: 1_000.0, count: 20)
        view.update(config: config, theme: theme, units: units, snapshot: snap, primaryHistory: down, secondaryHistory: [])
        let first = view.renderKey
        view.update(config: config, theme: theme, units: units, snapshot: snap, primaryHistory: down, secondaryHistory: [])
        XCTAssertEqual(view.renderKey, first)
        // Upload bars appear while the texts stay the same.
        view.update(config: config, theme: theme, units: units, snapshot: snap, primaryHistory: down, secondaryHistory: [0, 200_000])
        XCTAssertNotEqual(view.renderKey, first)
    }

    private func batterySnapshot(_ percent: Double, pluggedIn: Bool = false) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.battery.hasBattery = true
        snap.battery.chargePercent = percent
        snap.battery.isPluggedIn = pluggedIn
        // Plugged in here means charging: a held charge shows no bolt.
        snap.battery.state = pluggedIn ? .charging : .unknown
        return snap
    }

    func testBatteryLevelTextIsTheRoundedPercentWithoutASign() {
        XCTAssertEqual(MetricRenderView.batteryLevelText(86), "86")
        XCTAssertEqual(MetricRenderView.batteryLevelText(85.6), "86")
        XCTAssertEqual(MetricRenderView.batteryLevelText(100), "100")
        XCTAssertEqual(MetricRenderView.batteryLevelText(-3), "0")
        XCTAssertEqual(MetricRenderView.batteryLevelText(140), "100")
    }

    func testBatteryIconHoldsTheNumberSoTheItemIsNoWiderThanTheIcon() {
        let config = ModuleConfig(id: .power, order: 0, displayMode: .text)
        let view = makeView(config)
        view.update(config: config, theme: theme, units: units, snapshot: batterySnapshot(100), primaryHistory: [])
        let full = view.intrinsicContentSize.width
        // Icon (27pt) plus padding on both sides, and no separate "100%" text beside it.
        XCTAssertEqual(full, 33, accuracy: 0.5)
        // Charging or low battery does not change the width, so neighbouring items do not move.
        view.update(config: config, theme: theme, units: units, snapshot: batterySnapshot(7, pluggedIn: true), primaryHistory: [])
        XCTAssertEqual(view.intrinsicContentSize.width, full)
    }

    func testBatteryTimeStaysBesideTheIcon() {
        var config = ModuleConfig(id: .power, order: 0, displayMode: .text)
        config.showBatteryTime = true
        let view = makeView(config)
        var snap = batterySnapshot(64)
        snap.battery.state = .draining
        snap.battery.timeRemainingMinutes = 135
        view.update(config: config, theme: theme, units: units, snapshot: snap, primaryHistory: [])
        XCTAssertGreaterThan(view.intrinsicContentSize.width, 33)
        XCTAssertEqual(view.renderKey?.texts, ["64", MenubarReadout.batteryTimeText(snap.battery)!])
    }

    private func powerSnapshot(watts: Double?, limit: Int? = nil) -> TelemetrySnapshot {
        var snap = batterySnapshot(76)
        snap.battery.batteryWatts = watts
        snap.battery.chargeLimit = limit
        return snap
    }

    private func powerView(_ value: PowerMenubarValue, style: GraphDisplayMode, time: Bool = false, snapshot: TelemetrySnapshot) -> MetricRenderView {
        var config = ModuleConfig(id: .power, order: 0, displayMode: style)
        config.powerValue = value
        config.showBatteryTime = time
        let view = makeView(config)
        view.update(config: config, theme: theme, units: units, snapshot: snapshot, primaryHistory: [])
        return view
    }

    func testPowerValueChangesTheRenderKey() {
        let snap = powerSnapshot(watts: -12.3, limit: 80)
        for style in [GraphDisplayMode.percentage, .text] {
            let percent = powerView(.percent, style: style, snapshot: snap).renderKey
            let watts = powerView(.watts, style: style, snapshot: snap).renderKey
            XCTAssertNotEqual(percent, watts, "\(style)")
        }
        // The texts differ too, not only the config that is part of the key.
        let stacked = powerView(.watts, style: .percentage, snapshot: snap).renderKey
        XCTAssertEqual(stacked?.texts, ["\u{2212}12.3 W"])
    }

    /// The value changes while the config does not: the key must follow the text.
    func testPowerWattsRedrawsOnlyWhenTheTextChanges() {
        for style in [GraphDisplayMode.percentage, .text] {
            var config = ModuleConfig(id: .power, order: 0, displayMode: style)
            config.powerValue = .watts
            let view = makeView(config)
            _ = redraws(view, config: config, snapshot: powerSnapshot(watts: -12.31))
            XCTAssertFalse(redraws(view, config: config, snapshot: powerSnapshot(watts: -12.34)), "\(style)")
            XCTAssertTrue(redraws(view, config: config, snapshot: powerSnapshot(watts: -12.4)), "\(style)")
            XCTAssertTrue(redraws(view, config: config, snapshot: powerSnapshot(watts: nil)), "\(style)")
        }
        var config = ModuleConfig(id: .power, order: 0, displayMode: .percentage)
        config.powerValue = .percentAndLimit
        let view = makeView(config)
        _ = redraws(view, config: config, snapshot: powerSnapshot(watts: nil, limit: 80))
        XCTAssertTrue(redraws(view, config: config, snapshot: powerSnapshot(watts: nil, limit: 90)))
        XCTAssertTrue(redraws(view, config: config, snapshot: powerSnapshot(watts: nil, limit: nil)))
    }

    func testPowerWattsWidthMeasuresTheWidestReadingSoItDoesNotJump() {
        let font = ThemeResolver.font(for: theme)
        let readings: [Double?] = [-12.3, 0, 8.1, nil, -99.9]
        // Stacked: the template is the whole value, so the width is that of "\u{2212}99.9 W" at any reading.
        let stacked = readings.map { powerView(.watts, style: .percentage, snapshot: powerSnapshot(watts: $0)).intrinsicContentSize.width }
        XCTAssertEqual(Set(stacked).count, 1, "\(stacked)")
        XCTAssertEqual(stacked[0], MetricRenderView.padding * 2 + MetricRenderView.measure("\u{2212}99.9 W", font))
        // Beside the icon: the same template beside the icon, then the time's.
        let beside = readings.map { powerView(.watts, style: .text, snapshot: powerSnapshot(watts: $0)).intrinsicContentSize.width }
        XCTAssertEqual(Set(beside).count, 1, "\(beside)")
        XCTAssertGreaterThan(beside[0], 33 + MetricRenderView.measure("\u{2212}99.9 W", font))
    }

    func testPowerPercentAndLimitStackedMeasuresTheWidestPair() {
        let font = ThemeResolver.font(for: theme)
        let withLimit = powerView(.percentAndLimit, style: .percentage, snapshot: powerSnapshot(watts: nil, limit: 80))
        let without = powerView(.percentAndLimit, style: .percentage, snapshot: powerSnapshot(watts: nil))
        // Same width with or without a limit, so the item does not move when control turns on.
        XCTAssertEqual(withLimit.intrinsicContentSize.width, without.intrinsicContentSize.width)
        XCTAssertEqual(withLimit.intrinsicContentSize.width, MetricRenderView.padding * 2 + MetricRenderView.measure("100/100%", font))
        XCTAssertEqual(withLimit.renderKey?.texts, ["76/80%"])
        XCTAssertEqual(without.renderKey?.texts, ["76%"])
    }

    func testPowerValueBesideTheIconKeepsTheNumberInsideIt() {
        let watts = powerView(.watts, style: .text, snapshot: powerSnapshot(watts: -12.3, limit: 80)).renderKey
        XCTAssertEqual(watts?.texts, ["76", "\u{2212}12.3 W"])
        let limit = powerView(.percentAndLimit, style: .text, snapshot: powerSnapshot(watts: -12.3, limit: 80)).renderKey
        XCTAssertEqual(limit?.texts, ["76", "/80%"])
        let noLimit = powerView(.percentAndLimit, style: .text, snapshot: powerSnapshot(watts: -12.3)).renderKey
        XCTAssertEqual(noLimit?.texts, ["76"])
        let percent = powerView(.percent, style: .text, snapshot: powerSnapshot(watts: -12.3, limit: 80)).renderKey
        XCTAssertEqual(percent?.texts, ["76"])
        // The time follows the value.
        var snap = powerSnapshot(watts: -12.3)
        snap.battery.state = .draining
        snap.battery.timeRemainingMinutes = 135
        let both = powerView(.watts, style: .text, time: true, snapshot: snap).renderKey
        XCTAssertEqual(both?.texts, ["76", "\u{2212}12.3 W", "2:15"])
    }

    func testBatteryRedrawsOnChargeAndPlugChanges() {
        let config = ModuleConfig(id: .power, order: 0, displayMode: .text)
        let view = makeView(config)
        _ = redraws(view, config: config, snapshot: batterySnapshot(64))
        XCTAssertFalse(redraws(view, config: config, snapshot: batterySnapshot(64.2)))
        XCTAssertTrue(redraws(view, config: config, snapshot: batterySnapshot(65)))
        XCTAssertTrue(redraws(view, config: config, snapshot: batterySnapshot(65, pluggedIn: true)))
    }

    func testTimeViewIgnoresTelemetryTicks() {
        var config = ModuleConfig(id: .time, order: 0, displayMode: .text)
        let view = makeView(config)
        _ = redraws(view, config: config, snapshot: gpuSnapshot(10))
        XCTAssertFalse(redraws(view, config: config, snapshot: gpuSnapshot(80)))
        config.showSeconds = true
        XCTAssertTrue(redraws(view, config: config, snapshot: gpuSnapshot(80)))
    }
}
