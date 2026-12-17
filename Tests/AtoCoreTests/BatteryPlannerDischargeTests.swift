import XCTest
import AtoCore
import SettingsKit
import SMCKit
@testable import RulesKit

/// Discharge, calibration and the cable while the adapter is cut.
final class BatteryPlannerDischargeTests: XCTestCase {
    fileprivate static let start = Date(timeIntervalSince1970: 1_800_000_000)

    fileprivate static let apple = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [80, 85, 90, 95, 100],
        hardware: BatteryHardware(canDischarge: true)
    )
    fileprivate static let inhibit = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [],
        hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true)
    )
    fileprivate static let cap = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [],
        hardware: BatteryHardware(canDischarge: true, canCapCharge: true)
    )
    private static let noAdapterKey = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [80, 100],
        hardware: BatteryHardware()
    )

    /// A Mac that does what the last plan said: the adapter is cut on the next check when the plan cut it.
    private struct Bench {
        var memory = BatteryMemory()
        var settings = BatteryPreferences()
        var capabilities = BatteryPlannerDischargeTests.apple
        var canUseHelper = true
        var temperature: Double? = 30
        var isLidClosed = false
        var external = true
        var cable: Bool? = true
        var isCut = false
        var current: Int?
        /// Seconds since the start.
        var time: TimeInterval = 0

        init(_ activity: BatteryActivity = .none, _ change: (inout BatteryPreferences) -> Void = { _ in }) {
            memory.activity = activity
            settings.enabled = true
            change(&settings)
        }

        func input(_ percent: Int?, charging: Bool = false, full: Bool = false) -> BatteryPlanInput {
            BatteryPlanInput(
                reading: BatteryReading(
                    percent: percent,
                    isCharging: charging,
                    isFullyCharged: full,
                    externalConnected: external,
                    cableConnected: cable,
                    temperatureCelsius: temperature,
                    isLidClosed: isLidClosed,
                    batteryCurrentMa: current
                ),
                settings: settings,
                capabilities: capabilities,
                canUseHelper: canUseHelper,
                isAdapterCut: isCut,
                now: BatteryPlannerDischargeTests.start.addingTimeInterval(time)
            )
        }

        mutating func check(
            _ percent: Int?, charging: Bool = false, full: Bool = false, at time: TimeInterval? = nil
        ) -> BatteryPlan {
            self.time = time ?? self.time + 10
            let plan = BatteryPlanner.plan(input(percent, charging: charging, full: full), memory: &memory)
            isCut = plan.dischargeFloor != nil
            return plan
        }

        /// Takes the charger out, or puts it back, as macOS sees it with the adapter on.
        mutating func plug(_ isIn: Bool) {
            external = isIn
            cable = isIn
        }

        var phase: CalibrationPhase? {
            guard case .calibration(let phase, _, _) = memory.activity else { return nil }
            return phase
        }

        var holdUntil: TimeInterval? {
            guard case .calibration(_, _, let date?) = memory.activity else { return nil }
            return date.timeIntervalSince(BatteryPlannerDischargeTests.start)
        }
    }

    private func calibration(_ phase: CalibrationPhase = .chargeFull, holdUntil: TimeInterval? = nil) -> BatteryActivity {
        .calibration(phase: phase, startedAt: Self.start, holdUntil: holdUntil.map(Self.start.addingTimeInterval))
    }

    private func automatic(_ settings: inout BatteryPreferences) {
        settings.automaticDischarge = true
    }

    // MARK: Manual discharge

    func testDischargeStopsAtTheLimit() {
        var bench = Bench(.discharge)
        for percent in [95, 90, 81] {
            let plan = bench.check(percent)
            XCTAssertEqual(plan.dischargeFloor, 80)
            XCTAssertEqual(plan.ceiling, 80, "a lost session must not charge past the limit")
            XCTAssertEqual(plan.status, .discharging(to: 80))
            XCTAssertFalse(plan.isPlainLimit)
            XCTAssertFalse(plan.keepsAwake)
        }
        let done = bench.check(80)
        XCTAssertNil(done.dischargeFloor)
        XCTAssertEqual(done.status, .holding(at: 80))
        XCTAssertEqual(bench.memory.activity, .none)
        XCTAssertNil(bench.check(81).dischargeFloor)
    }

    func testDischargeEndsBelowTheLimitToo() {
        var bench = Bench(.discharge)
        _ = bench.check(82)
        XCTAssertNil(bench.check(78).dischargeFloor)
        XCTAssertEqual(bench.memory.activity, .none)
    }

    func testDischargeThatCannotRunEndsAtOnce() {
        for (percent, limit) in [(100, 100), (80, 80), (60, 80)] {
            var bench = Bench(.discharge) { $0.limit = limit }
            XCTAssertNil(bench.check(percent).dischargeFloor)
            XCTAssertEqual(bench.memory.activity, .none)
        }
    }

    func testFloorSentIsWithinTheHelpersRange() {
        func floor(_ percent: Int, limit: Int, _ activity: BatteryActivity) -> Int? {
            var bench = Bench(activity) { $0.limit = limit }
            bench.capabilities = Self.inhibit
            return bench.check(percent).dischargeFloor
        }
        XCTAssertEqual(floor(60, limit: 20, .discharge), 20)
        XCTAssertNil(floor(100, limit: 100, .discharge))
        XCTAssertEqual(floor(100, limit: 98, .discharge), 95)
        XCTAssertNil(floor(98, limit: 98, .discharge))
        XCTAssertEqual(floor(60, limit: 20, calibration(.dischargeLow)), 15)
        XCTAssertEqual(floor(60, limit: 100, calibration(.dischargeLow)), 15)
    }

    func testDischargeEndsOnUnplug() {
        var bench = Bench(.discharge)
        _ = bench.check(90)
        bench.cable = false
        _ = bench.check(89)
        let plan = bench.check(89)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertEqual(plan.status, .unplugged)
        XCTAssertEqual(bench.memory.activity, .none)
        bench.plug(true)
        XCTAssertNil(bench.check(88).dischargeFloor)
    }

    func testDischargeKeepsChargingInhibited() {
        var bench = Bench(.discharge) { $0.limit = 60 }
        bench.capabilities = Self.inhibit
        XCTAssertTrue(bench.check(70).isInhibited)
        XCTAssertTrue(bench.check(60).isInhibited)
    }

    func testDischargeLeavesSailingHolding() {
        // Sailing was on its way up when the battery went past the limit.
        var bench = Bench(.discharge) { $0.sailing = true; $0.limit = 90 }
        bench.memory.isSailingDown = false
        bench.memory.wantsStartCharge = true
        bench.memory.startCharge = Self.start
        _ = bench.check(92)
        XCTAssertNil(bench.memory.startCharge)
        let done = bench.check(89)
        XCTAssertEqual(done.ceiling, 80)
        XCTAssertEqual(done.status, .sailing(from: 90, to: 80))
        XCTAssertFalse(bench.memory.wantsStartCharge)
    }

    func testDischargeBelowTheLimitLeavesSailingAlone() {
        var bench = Bench(.discharge) { $0.sailing = true; $0.limit = 90 }
        bench.memory.isSailingDown = false
        XCTAssertEqual(bench.check(85, charging: true).status, .charging(to: 90), "it was on its way up")
    }

    func testDischargeAfterTopUp() {
        var bench = Bench(.topUp, automatic)
        XCTAssertEqual(bench.check(100).status, .fullUntilUnplugged)
        bench.memory.activity = .discharge
        XCTAssertEqual(bench.check(100).dischargeFloor, 80)
        XCTAssertFalse(bench.memory.holdsFullUntilUnplugged)
    }

    // MARK: What a cut needs

    func testClosedLidPausesDischarge() {
        for activity in [BatteryActivity.discharge, .none] {
            var bench = Bench(activity, automatic)
            XCTAssertEqual(bench.check(90).dischargeFloor, 80)
            bench.isLidClosed = true
            let paused = bench.check(90)
            XCTAssertNil(paused.dischargeFloor)
            XCTAssertFalse(paused.allowsLidClosed)
            XCTAssertEqual(paused.status, .paused(.lidClosed))
            XCTAssertEqual(bench.memory.activity, activity)
            bench.settings.allowLidClosed = true
            let allowed = bench.check(90)
            XCTAssertEqual(allowed.dischargeFloor, 80)
            XCTAssertTrue(allowed.allowsLidClosed)
        }
    }

    func testNoTemperatureStartsNothing() {
        for activity in [BatteryActivity.discharge, calibration(.dischargeLow), .none] {
            var bench = Bench(activity, automatic)
            bench.temperature = nil
            let plan = bench.check(90)
            XCTAssertNil(plan.dischargeFloor)
            if bench.phase == nil {
                XCTAssertEqual(plan.status, .paused(.noTemperature))
            } else {
                XCTAssertEqual(plan.status, .calibrating(.dischargeLow, paused: .noTemperature))
            }
            XCTAssertEqual(bench.memory.activity, activity)
        }
    }

    func testAutomaticDischargeNeedsTheAdapterKey() {
        var bench = Bench(.none, automatic)
        bench.capabilities = Self.noAdapterKey
        bench.current = -1_200
        let plan = bench.check(90)
        // No key to cut the adapter, but the Apple limit below the battery runs the Mac from it by itself.
        XCTAssertEqual(plan.status, .comingDown(to: 80))
        XCTAssertTrue(plan.isPlainLimit)
    }

    func testHeatCutDoesNotResumeWithoutATemperature() {
        var bench = Bench { $0.disconnectWhenHot = true }
        bench.temperature = 40
        _ = bench.check(70)
        bench.temperature = nil
        XCTAssertEqual(bench.check(69).dischargeFloor, 60, "one that runs goes on")
        bench.isLidClosed = true
        XCTAssertNil(bench.check(69).dischargeFloor)
        bench.isLidClosed = false
        XCTAssertNil(bench.check(69).dischargeFloor)
        bench.temperature = 40
        XCTAssertEqual(bench.check(69).dischargeFloor, 60)
    }

    func testNoHelperAndNoKeyPauseDischarge() {
        var bench = Bench(.discharge)
        bench.canUseHelper = false
        XCTAssertEqual(bench.check(90).status, .paused(.helper))
        bench.canUseHelper = true
        bench.capabilities = Self.noAdapterKey
        let plan = bench.check(90)
        XCTAssertEqual(plan.status, .paused(.helper))
        XCTAssertNil(plan.dischargeFloor)
    }

    func testUnreadablePercentPausesTheCut() {
        for activity in [BatteryActivity.discharge, calibration(.dischargeLow)] {
            var bench = Bench(activity)
            _ = bench.check(90)
            let plan = bench.check(nil)
            XCTAssertNil(plan.dischargeFloor)
            XCTAssertEqual(plan.status, .unknown)
            XCTAssertEqual(bench.memory.activity, activity)
            XCTAssertNotNil(bench.check(90).dischargeFloor)
        }
    }

    func testHeatPausesDischarge() {
        var bench = Bench(.discharge)
        _ = bench.check(90)
        bench.temperature = 40
        let hot = bench.check(90)
        XCTAssertNil(hot.dischargeFloor)
        XCTAssertEqual(hot.ceiling, 80)
        XCTAssertEqual(hot.status, .paused(.hot))
        XCTAssertEqual(bench.check(90, charging: true).status, .hotStopping, "still charging is not paused")
        bench.temperature = 35
        XCTAssertEqual(bench.check(90).dischargeFloor, 80)
        XCTAssertFalse(bench.memory.wantsStartCharge)
    }

    // MARK: Automatic discharge

    func testAutomaticDischargeStartsTwoAboveTheLimit() {
        for sails in [false, true] {
            var bench = Bench { $0.automaticDischarge = true; $0.sailing = sails; $0.limit = 90 }
            XCTAssertNil(bench.check(91).dischargeFloor)
            let running = bench.check(92)
            XCTAssertEqual(running.dischargeFloor, 90)
            XCTAssertEqual(running.ceiling, 90)
            XCTAssertEqual(running.status, .discharging(to: 90))
            XCTAssertEqual(bench.check(91).dischargeFloor, 90)
            let done = bench.check(90)
            XCTAssertNil(done.dischargeFloor)
            XCTAssertEqual(done.status, sails ? .sailing(from: 90, to: 80) : .holding(at: 90))
            XCTAssertNil(bench.check(91).dischargeFloor)
            XCTAssertNil(bench.check(85).dischargeFloor, "Sailing's own hold is not drained")
        }
        var off = Bench()
        XCTAssertNil(off.check(95).dischargeFloor)
    }

    func testAutomaticDischargeNeverRunsAtALimitOf100() {
        var bench = Bench { $0.automaticDischarge = true; $0.limit = 100 }
        XCTAssertNil(bench.check(100).dischargeFloor)
    }

    func testActivitiesOutrankAutomaticDischarge() {
        var bench = Bench(.none, automatic)
        _ = bench.check(90)
        bench.memory.activity = .topUp
        let topUp = bench.check(90)
        XCTAssertNil(topUp.dischargeFloor)
        XCTAssertEqual(topUp.status, .topUp)
        // Stopped one point above the limit: the old discharge does not go on.
        bench.memory.activity = .none
        XCTAssertNil(bench.check(81).dischargeFloor)
        bench.memory.activity = calibration()
        XCTAssertEqual(bench.check(90).status, .calibrating(.chargeFull, paused: nil))
    }

    // MARK: The helper's own floor

    func testHelperAtItsFloorEndsTheDischarge() {
        for activity in [BatteryActivity.discharge, .none] {
            // Told by the helper, whatever the percentage says.
            var told = Bench(activity, automatic)
            _ = told.check(83)
            told.memory.helperReachedFloor = true
            XCTAssertNil(told.check(81).dischargeFloor)
            XCTAssertEqual(told.memory.activity, .none)
            XCTAssertFalse(told.memory.helperReachedFloor)
            XCTAssertNil(told.check(81).dischargeFloor)

            // Seen: the helper let go by itself one point above.
            var seen = Bench(activity, automatic)
            _ = seen.check(82)
            _ = seen.check(81)
            seen.isCut = false
            XCTAssertNil(seen.check(81).dischargeFloor)
            XCTAssertEqual(seen.memory.activity, .none)
        }
    }

    func testHelperThatLetGoFarAboveTheFloorIsAskedAgain() {
        var bench = Bench(.discharge)
        _ = bench.check(90)
        _ = bench.check(90)
        bench.isCut = false
        XCTAssertEqual(bench.check(90).dischargeFloor, 80)
    }

    func testFloorOfAnEarlierCutDoesNotEndThisOne() {
        var bench = Bench(.discharge)
        bench.capabilities = Self.inhibit
        _ = bench.check(82)
        bench.memory.helperReachedFloor = true
        bench.settings.limit = 78
        XCTAssertEqual(bench.check(82).dischargeFloor, 78)
        XCTAssertFalse(bench.memory.helperReachedFloor)
    }

    /// The helper also says "floor" when it cannot read the battery.
    func testFloorFarFromTheFloorIsHelperTrouble() {
        for activity in [BatteryActivity.discharge, calibration(.dischargeLow), calibration(.dischargeToLimit)] {
            var bench = Bench(activity)
            let floor = bench.check(99, at: 0).dischargeFloor
            XCTAssertNotNil(floor)
            bench.memory.helperReachedFloor = true
            for seconds in [10.0, 20, 309] {
                let plan = bench.check(99, at: seconds)
                XCTAssertNil(plan.dischargeFloor)
                XCTAssertEqual(plan.status, bench.phase.map { .calibrating($0, paused: .helper) } ?? .paused(.helper))
                XCTAssertEqual(bench.memory.activity, activity)
                XCTAssertEqual(BatteryPlanner.blocker(for: .discharge, bench.input(99), memory: bench.memory), .helper)
            }
            // Set back, the clock lets the pause begin anew and no more.
            var earlier = bench
            XCTAssertNil(earlier.check(99, at: -9_000).dischargeFloor)
            XCTAssertNotNil(earlier.check(99, at: -8_700).dischargeFloor)
            XCTAssertEqual(bench.check(99, at: 310).dischargeFloor, floor)
        }
    }

    func testFloorCountsUpToThreePointsAbove() {
        for (percent, isReached) in [(18, true), (19, false)] {
            var bench = Bench(calibration(.dischargeLow))
            _ = bench.check(percent)
            bench.memory.helperReachedFloor = true
            _ = bench.check(percent)
            XCTAssertEqual(bench.phase, isReached ? .chargeAgain : .dischargeLow)
            // Unreadable here too: the last percentage decides, and the answer waits for the next one.
            bench = Bench(calibration(.dischargeLow))
            _ = bench.check(percent)
            bench.memory.helperReachedFloor = true
            XCTAssertEqual(bench.check(nil).status, .unknown)
            _ = bench.check(21)
            XCTAssertEqual(bench.phase, isReached ? .chargeAgain : .dischargeLow)
            XCTAssertNil(bench.check(21).dischargeFloor)
        }
    }

    func testHelperThatAlwaysSaysFloorIsAskedOncePerFiveMinutes() {
        for percent in [82, 83, 90] {
            var bench = Bench(.none, automatic)
            var asked: [TimeInterval] = []
            for seconds in stride(from: 0.0, through: 3_000, by: 10) where bench.check(percent, at: seconds).dischargeFloor != nil {
                asked.append(seconds)
                bench.isCut = false
                bench.memory.helperReachedFloor = true
            }
            XCTAssertGreaterThan(asked.count, 5)
            for (one, next) in zip(asked, asked.dropFirst()) { XCTAssertGreaterThanOrEqual(next - one, 300) }
        }
    }

    func testReachedFloorHoldsBackOnlyItself() {
        var bench = Bench { $0.automaticDischarge = true; $0.limit = 90 }
        _ = bench.check(93, at: 0)
        XCTAssertEqual(bench.check(92, at: 10).dischargeFloor, 90)
        bench.isCut = false
        bench.memory.helperReachedFloor = true
        XCTAssertNil(bench.check(92, at: 20).dischargeFloor)
        bench.settings.limit = 80
        XCTAssertEqual(bench.check(92, at: 30).dischargeFloor, 80)
        // The old floor still waits for its five minutes.
        bench.settings.limit = 90
        XCTAssertNil(bench.check(92, at: 40).dischargeFloor)
        XCTAssertNil(bench.check(92, at: 319).dischargeFloor)
        XCTAssertEqual(bench.check(92, at: 320).dischargeFloor, 90)
    }

    func testHelperTroubleStopsTheHeatCutOnlyForAWhile() {
        var bench = Bench { $0.disconnectWhenHot = true }
        bench.temperature = 40
        _ = bench.check(70, at: 0)
        bench.memory.helperReachedFloor = true
        let plan = bench.check(70, at: 10)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertEqual(plan.status, .hotCannotPause)
        XCTAssertFalse(bench.memory.heatCutUsed)
        XCTAssertEqual(bench.check(70, at: 310).dischargeFloor, 60)
    }

    func testHelperAtItsFloorEndsTheLowPhaseAndTheHeatCut() {
        var bench = Bench(calibration(.dischargeLow))
        _ = bench.check(17)
        _ = bench.check(16)
        bench.isCut = false
        let plan = bench.check(16)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertEqual(bench.phase, .chargeAgain)

        var hot = Bench { $0.disconnectWhenHot = true }
        hot.temperature = 40
        XCTAssertEqual(hot.check(70).dischargeFloor, 60)
        _ = hot.check(61)
        hot.isCut = false
        XCTAssertNil(hot.check(61).dischargeFloor)
        XCTAssertTrue(hot.memory.heatCutUsed)
    }

    // MARK: Cable

    func testOneEmptyCableReadIsNotAnUnplug() {
        var bench = Bench(.discharge)
        _ = bench.check(90)
        for _ in 0..<3 {
            bench.cable = false
            XCTAssertEqual(bench.check(90).dischargeFloor, 80)
            bench.cable = true
            XCTAssertEqual(bench.check(90).dischargeFloor, 80)
        }
        bench.cable = false
        _ = bench.check(90)
        XCTAssertEqual(bench.check(90).status, .unplugged)
    }

    func testExternalConnectedIsIgnoredWhileCut() {
        var bench = Bench(.discharge)
        _ = bench.check(90)
        bench.external = false
        for _ in 0..<5 { XCTAssertEqual(bench.check(88).dischargeFloor, 80) }
        // It can also stay true with the cable out.
        bench.external = true
        bench.cable = false
        _ = bench.check(88)
        XCTAssertEqual(bench.check(88).status, .unplugged)
        bench.external = false
        XCTAssertEqual(bench.check(88, at: bench.time + 1).status, .unplugged)
    }

    func testMissingCableSignalIsCheckedEveryFiveMinutes() {
        var bench = Bench(.discharge) { $0.allowLidClosed = true }
        bench.cable = nil
        _ = bench.check(95, at: 0)
        bench.external = false
        XCTAssertEqual(bench.check(94, at: 299).dischargeFloor, 80)

        let begins = bench.check(94, at: 300)
        XCTAssertNil(begins.dischargeFloor)
        XCTAssertEqual(begins.recheckAfter, 5)
        XCTAssertEqual(begins.status, .discharging(to: 80))
        XCTAssertFalse(begins.isPlainLimit)
        XCTAssertTrue(begins.allowsLidClosed, "a closed Mac must not fall asleep over the check")
        // A notification brings a check too early to tell, whatever macOS says.
        for external in [true, false] {
            bench.external = external
            let early = bench.check(94, at: 302)
            XCTAssertNil(early.dischargeFloor)
            XCTAssertEqual(early.recheckAfter, 3)
        }
        bench.external = true
        let resumed = bench.check(94, at: 305)
        XCTAssertEqual(resumed.dischargeFloor, 80)
        XCTAssertEqual(resumed.recheckAfter, 10)

        XCTAssertEqual(bench.check(93, at: 604).dischargeFloor, 80)
        XCTAssertNil(bench.check(93, at: 605).dischargeFloor)
        bench.external = false
        XCTAssertEqual(bench.check(93, at: 610).status, .unplugged)
        XCTAssertEqual(bench.memory.activity, .none)
    }

    /// Cuts that the helper ends between checks must not put the cable check off.
    func testCableCheckComesAlsoWhenNoCheckSeesTheCut() {
        var bench = Bench(.discharge)
        bench.cable = nil
        for seconds in stride(from: 0.0, to: 300, by: 10) {
            XCTAssertEqual(bench.check(95, at: seconds).dischargeFloor, 80)
            bench.isCut = false
        }
        XCTAssertNil(bench.check(95, at: 300).dischargeFloor)
        bench.external = false
        XCTAssertEqual(bench.check(95, at: 305).status, .unplugged)
    }

    func testCableCheckWaitsForTheAdapter() {
        var bench = Bench(.discharge)
        bench.cable = nil
        _ = bench.check(95, at: 0)
        _ = bench.check(95, at: 300)
        bench.external = false
        bench.isCut = true
        XCTAssertNil(bench.check(95, at: 306).dischargeFloor, "still cut, so macOS says nothing about the cable")
        XCTAssertEqual(bench.memory.activity, .discharge)
        XCTAssertEqual(bench.check(95, at: 311).status, .unplugged)
    }

    func testClockSetBackDuringACableCheck() {
        var bench = Bench(.discharge)
        bench.cable = nil
        _ = bench.check(95, at: 0)
        _ = bench.check(95, at: 300)
        XCTAssertNil(bench.check(95, at: -3_000).dischargeFloor)
        XCTAssertEqual(bench.check(95, at: -2_995).dischargeFloor, 80)
        _ = bench.check(95, at: -9_000)
        XCTAssertEqual(bench.check(95, at: -8_701).dischargeFloor, 80)
        XCTAssertNil(bench.check(95, at: -8_700).dischargeFloor)
    }

    /// macOS needs up to 2 s to see the adapter again after a cut.
    func testAdapterSeenLateAfterAHeatCutIsNotAnUnplug() {
        for cable in [true, nil] as [Bool?] {
            var bench = Bench { $0.disconnectWhenHot = true }
            bench.cable = cable
            bench.temperature = 40
            _ = bench.check(70, at: 0)
            bench.external = false
            XCTAssertEqual(bench.check(66, at: 10).status, .hotPowerOff(to: 60))
            bench.temperature = 35
            XCTAssertNil(bench.check(66, at: 20).dischargeFloor)
            XCTAssertTrue(bench.memory.wantsStartCharge)
            let late = bench.check(66, at: 21)
            XCTAssertEqual(late.status, .waitingToCharge(to: 80))
            XCTAssertEqual(late.ceiling, 100, "the charge that the end of heat asked for")
            XCTAssertLessThanOrEqual(late.recheckAfter, 4)
            bench.external = true
            XCTAssertEqual(bench.check(66, charging: true, at: 25).status, .charging(to: 80))
        }
    }

    func testAdapterSeenLateKeepsTheUsedHeatCutAndTopUp() {
        for cable in [true, nil] as [Bool?] {
            var bench = Bench(.topUp) { $0.disconnectWhenHot = true }
            bench.cable = cable
            bench.temperature = 40
            _ = bench.check(70, at: 0)
            bench.external = false
            _ = bench.check(61, at: 10)
            XCTAssertNil(bench.check(60, at: 20).dischargeFloor)
            let late = bench.check(60, at: 22)
            XCTAssertNotEqual(late.status, .unplugged)
            XCTAssertNil(late.dischargeFloor)
            XCTAssertTrue(bench.memory.heatCutUsed)
            XCTAssertEqual(bench.memory.activity, .topUp)
            bench.external = true
            XCTAssertNil(bench.check(60, at: 25).dischargeFloor, "no second cut while still hot")
        }
    }

    func testUnplugRightAfterACut() {
        // With a cable signal two empty reads are enough.
        var bench = Bench(.topUp)
        bench.isCut = true
        _ = bench.check(90, at: 0)
        bench.plug(false)
        let first = bench.check(90, at: 1)
        XCTAssertEqual(first.status, .topUp)
        XCTAssertEqual(first.recheckAfter, 4)
        XCTAssertEqual(bench.check(90, at: 2).status, .unplugged)

        // Without one the five seconds are waited out.
        bench = Bench(.topUp)
        bench.cable = nil
        bench.isCut = true
        _ = bench.check(90, at: 0)
        bench.external = false
        let waiting = bench.check(90, at: 2)
        XCTAssertEqual(waiting.status, .topUp)
        XCTAssertEqual(waiting.recheckAfter, 3)
        XCTAssertEqual(bench.check(90, at: 5).status, .unplugged)
        XCTAssertEqual(bench.memory.activity, .none)
    }

    /// When the helper ends a cut by itself, the adapter may have come back only just before this check.
    func testCutEndedByTheHelperAlsoGetsTheFiveSeconds() {
        var bench = Bench { $0.disconnectWhenHot = true }
        bench.cable = nil
        bench.temperature = 40
        _ = bench.check(70, at: 0)
        _ = bench.check(62, at: 10)
        bench.isCut = false
        bench.external = false
        bench.memory.helperReachedFloor = true
        XCTAssertNotEqual(bench.check(61, at: 20).status, .unplugged)
        XCTAssertTrue(bench.memory.heatCutUsed)
        XCTAssertEqual(bench.check(61, at: 25).status, .unplugged)
    }

    func testCutThatBeganAndEndedBetweenChecksGetsTheFiveSeconds() {
        // The lid closes right after the cut.
        var bench = Bench(.discharge)
        _ = bench.check(90, at: 0)
        bench.isCut = false
        bench.isLidClosed = true
        bench.external = false
        XCTAssertEqual(bench.check(90, at: 5).status, .paused(.lidClosed))
        XCTAssertEqual(bench.memory.activity, .discharge)

        // A heat cut goes on after a cable check, and the helper ends it four seconds later.
        bench = Bench { $0.disconnectWhenHot = true }
        bench.cable = nil
        bench.temperature = 40
        _ = bench.check(70, at: 0)
        XCTAssertNil(bench.check(61, at: 300).dischargeFloor)
        XCTAssertEqual(bench.check(61, at: 305).dischargeFloor, 60)
        bench.isCut = false
        bench.external = false
        let ended = bench.check(60, at: 309)
        XCTAssertEqual(ended.status, .hotCannotPause)
        XCTAssertTrue(bench.memory.heatCutUsed)
        bench.external = true
        XCTAssertNil(bench.check(60, at: 314).dischargeFloor)
        XCTAssertTrue(bench.memory.heatCutUsed)
    }

    /// A Mac whose cable signal reads empty during a cut, with the cable in.
    private func checkUnreliable(_ bench: inout Bench, _ percent: Int) -> BatteryPlan {
        bench.cable = !bench.isCut
        return bench.check(percent)
    }

    func testUnreliableCableSignalEndsUpInTheFiveMinuteRule() {
        for cable in [true, false] {
            var bench = Bench(.none, automatic)
            var unplugged = 0, off = 0
            bench.time = -10
            for _ in 0..<60 {
                bench.cable = !bench.isCut && cable
                let plan = bench.check(95, at: bench.time + 10)
                if plan.status == .unplugged {
                    unplugged += 1
                    XCTAssertEqual(plan.recheckAfter, 5)
                }
                if plan.dischargeFloor == nil { off += 1 }
            }
            XCTAssertEqual(unplugged, 1)
            XCTAssertTrue(bench.memory.distrustsCableSignal)
            XCTAssertLessThanOrEqual(off, 3, "the false unplug and one cable check")
        }
    }

    func testUnreliableCableSignalGivesOneHeatCut() {
        var bench = Bench { $0.disconnectWhenHot = true }
        bench.temperature = 40
        var floors: Set<Int> = []
        for percent in [70, 70, 69, 68, 67, 66, 65, 64, 63, 62, 61, 60, 60, 60, 59] {
            if let floor = checkUnreliable(&bench, percent).dischargeFloor { floors.insert(floor) }
        }
        XCTAssertEqual(floors, [60])
        XCTAssertTrue(bench.memory.heatCutUsed)
        XCTAssertTrue(bench.memory.distrustsCableSignal)
    }

    func testFalseUnplugForgetsNothingAboutTheHeat() {
        var bench = Bench { $0.disconnectWhenHot = true }
        bench.temperature = 40
        _ = bench.check(70, at: 0)
        _ = bench.check(64, at: 10)
        bench.cable = false
        _ = bench.check(64, at: 20)
        XCTAssertEqual(bench.check(64, at: 30).status, .unplugged)
        // The adapter did not come back at once, and the next empty read finds the heat forgotten.
        bench.isCut = true
        XCTAssertEqual(bench.check(64, at: 40).status, .unplugged)
        bench.external = false
        XCTAssertEqual(bench.check(64, at: 41).status, .unplugged)
        bench.external = true
        bench.temperature = 37
        let plan = bench.check(64, at: 50)
        XCTAssertTrue(bench.memory.distrustsCableSignal)
        XCTAssertTrue(bench.memory.isHot, "hot until two degrees below the threshold")
        XCTAssertEqual(plan.dischargeFloor, 60, "the ten points count from 70")
    }

    func testRealUnplugKeepsTheCableSignal() {
        var bench = Bench(.discharge)
        _ = bench.check(90, at: 0)
        bench.cable = false
        _ = bench.check(90, at: 10)
        XCTAssertEqual(bench.check(90, at: 20).status, .unplugged)
        // Left over from the cut, so it proves nothing yet.
        XCTAssertEqual(bench.check(90, at: 21).status, .unplugged)
        bench.external = false
        XCTAssertEqual(bench.check(90, at: 25).status, .unplugged)
        bench.plug(true)
        _ = bench.check(90, at: 40)
        XCTAssertFalse(bench.memory.distrustsCableSignal)
    }

    /// The cable signal is back before macOS reports the charger.
    func testNoCutBetweenAnUnplugAndTheChargerComingBack() {
        var bench = Bench(.none, automatic)
        for seconds in [0.0, 10, 20] {
            bench.cable = !bench.isCut
            _ = bench.check(90, at: seconds)
        }
        bench.cable = true
        bench.external = false
        let waiting = bench.check(90, at: 21)
        XCTAssertNil(waiting.dischargeFloor)
        XCTAssertEqual(waiting.recheckAfter, 4)
        bench.external = true
        XCTAssertEqual(bench.check(90, at: 22).dischargeFloor, 80)
        XCTAssertTrue(bench.memory.distrustsCableSignal)
    }

    func testNoCutBeginsWhileTheCableIsInDoubt() {
        var bench = Bench(.discharge)
        bench.cable = nil
        _ = bench.check(90)
        _ = bench.check(90)
        bench.isCut = false
        bench.external = false
        let plan = bench.check(90)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertEqual(plan.recheckAfter, 5)
    }

    // MARK: Calibration

    func testCalibrationRunsThroughAllPhases() {
        var bench = Bench(calibration()) { $0.allowLidClosed = true }
        func expect(
            _ plan: BatteryPlan, _ phase: CalibrationPhase, ceiling: Int, floor: Int?, line: UInt = #line
        ) {
            XCTAssertEqual(plan.status, .calibrating(phase, paused: nil), line: line)
            XCTAssertEqual(bench.phase, phase, line: line)
            XCTAssertEqual(plan.ceiling, ceiling, line: line)
            XCTAssertEqual(plan.dischargeFloor, floor, line: line)
            XCTAssertTrue(plan.keepsAwake, line: line)
            XCTAssertTrue(plan.allowsLidClosed, line: line)
            XCTAssertFalse(plan.isPlainLimit, line: line)
            XCTAssertEqual(plan.notices, [], line: line)
        }
        // macOS may call a battery full that it holds at its limit.
        expect(bench.check(80, full: true, at: 0), .chargeFull, ceiling: 100, floor: nil)
        expect(bench.check(99, charging: true, at: 3_000), .chargeFull, ceiling: 100, floor: nil)
        expect(bench.check(100, at: 3_600), .dischargeLow, ceiling: 100, floor: 15)
        expect(bench.check(16, at: 16_000), .dischargeLow, ceiling: 100, floor: 15)
        expect(bench.check(15, at: 16_200), .chargeAgain, ceiling: 100, floor: nil)
        expect(bench.check(98, charging: true, at: 22_000), .chargeAgain, ceiling: 100, floor: nil)
        expect(bench.check(99, full: true, at: 22_600), .hold, ceiling: 100, floor: nil)
        XCTAssertEqual(bench.holdUntil, 26_200)
        expect(bench.check(100, at: 26_199), .hold, ceiling: 100, floor: nil)
        expect(bench.check(100, at: 26_200), .dischargeToLimit, ceiling: 80, floor: 80)
        expect(bench.check(81, at: 30_000), .dischargeToLimit, ceiling: 80, floor: 80)
        let done = bench.check(80, at: 30_200)
        XCTAssertEqual(done.notices, [.calibrationDone])
        XCTAssertEqual(bench.memory.activity, .none)
        XCTAssertEqual(done.ceiling, 80)
        XCTAssertNil(done.dischargeFloor)
        XCTAssertFalse(done.keepsAwake)
        XCTAssertFalse(done.allowsLidClosed)
        XCTAssertEqual(done.status, .holding(at: 80))
        XCTAssertEqual(bench.check(80).notices, [])
    }

    func testCalibrationLiftsTheInhibitUntilTheLastPhase() {
        var bench = Bench { $0.limit = 60 }
        bench.capabilities = Self.inhibit
        XCTAssertTrue(bench.check(60).isInhibited)
        bench.memory.activity = calibration()
        XCTAssertFalse(bench.check(60).isInhibited)
        bench.memory.activity = calibration(.dischargeToLimit)
        XCTAssertTrue(bench.check(90).isInhibited)
    }

    func testLimit100SkipsTheLastPhase() {
        var bench = Bench(calibration(.hold, holdUntil: 100)) { $0.limit = 100 }
        XCTAssertEqual(bench.check(100, at: 99).status, .calibrating(.hold, paused: nil))
        let done = bench.check(100, at: 100)
        XCTAssertEqual(done.notices, [.calibrationDone])
        XCTAssertNil(done.dischargeFloor)
        XCTAssertEqual(done.ceiling, 100)
        XCTAssertEqual(bench.memory.activity, .none)
    }

    /// At a limit of 100 macOS holds at no limit of its own, so its flag means what it says.
    func testFullyChargedCountsAbove95AtALimitOf100() {
        for (percent, isFull) in [(95, false), (96, true)] {
            var bench = Bench(calibration()) { $0.limit = 100 }
            _ = bench.check(percent, full: true)
            XCTAssertEqual(bench.phase, isFull ? .dischargeLow : .chargeFull)
            bench = Bench(.topUp) { $0.limit = 100 }
            _ = bench.check(percent, full: true)
            XCTAssertEqual(bench.memory.activity, isFull ? .none : .topUp)
        }
    }

    func testHeatPausesCalibrationAndKeepsThePhase() {
        for phase in CalibrationPhase.allCases {
            var bench = Bench(calibration(phase, holdUntil: phase == .hold ? 3_000 : nil))
            bench.temperature = 40
            let hot = bench.check(97, at: 10)
            XCTAssertEqual(hot.status, .calibrating(phase, paused: .hot))
            XCTAssertEqual(hot.ceiling, 80, "heat's own ceiling")
            XCTAssertNil(hot.dischargeFloor)
            XCTAssertTrue(hot.keepsAwake)
            XCTAssertEqual(bench.phase, phase)
            XCTAssertNil(bench.holdUntil)
            bench.temperature = 35
            XCTAssertEqual(bench.check(97, at: 20).status, .calibrating(phase, paused: nil))
            XCTAssertFalse(bench.memory.wantsStartCharge)
        }
    }

    func testHeatCutDuringCalibration() {
        var bench = Bench(calibration()) { $0.disconnectWhenHot = true }
        bench.temperature = 40
        let hot = bench.check(70)
        XCTAssertEqual(hot.dischargeFloor, 60)
        XCTAssertEqual(hot.status, .calibrating(.chargeFull, paused: .hot))
        XCTAssertNil(bench.check(60).dischargeFloor)
        XCTAssertNil(bench.check(65).dischargeFloor)
        XCTAssertEqual(bench.phase, .chargeFull)
    }

    func testClosedLidAndHelperPauseCalibration() {
        var bench = Bench(calibration(.dischargeLow))
        bench.isLidClosed = true
        let closed = bench.check(60)
        XCTAssertNil(closed.dischargeFloor)
        XCTAssertFalse(closed.allowsLidClosed)
        XCTAssertEqual(closed.status, .calibrating(.dischargeLow, paused: .lidClosed))
        bench.isLidClosed = false
        bench.canUseHelper = false
        XCTAssertEqual(bench.check(60).status, .calibrating(.dischargeLow, paused: .helper))
        bench.memory.activity = calibration(.chargeAgain)
        XCTAssertEqual(bench.check(60).status, .calibrating(.chargeAgain, paused: nil), "charging needs no helper")
        // A paused phase does not move on.
        bench.isLidClosed = true
        XCTAssertEqual(bench.check(100).status, .calibrating(.chargeAgain, paused: .lidClosed))
    }

    func testHoldRestartsAfterInterruption() {
        func interrupt(_ change: (inout Bench) -> Void, percent: Int = 100) {
            var bench = Bench(calibration(.hold))
            _ = bench.check(100, at: 0)
            XCTAssertEqual(bench.holdUntil, 3_600)
            let before = bench
            change(&bench)
            _ = bench.check(percent, at: 3_000)
            XCTAssertNil(bench.holdUntil)
            XCTAssertEqual(bench.phase, .hold)
            var after = before
            after.memory = bench.memory
            XCTAssertEqual(after.check(100, at: 3_610).phaseStatus, .hold)
            XCTAssertEqual(after.holdUntil, 7_210)
            XCTAssertEqual(after.check(100, at: 7_210).phaseStatus, .dischargeToLimit)
        }
        interrupt { $0.plug(false) }
        interrupt { $0.temperature = 40 }
        interrupt { $0.temperature = nil }
        interrupt { $0.isLidClosed = true }
        interrupt({ _ in }, percent: 94)
    }

    func testHoldToleratesAPercentLostWhilePluggedIn() {
        var bench = Bench(calibration(.hold))
        _ = bench.check(100, at: 0)
        _ = bench.check(97, at: 2_000)
        _ = bench.check(nil, at: 2_010)
        XCTAssertEqual(bench.holdUntil, 3_600)
        // But it begins only when the battery is full.
        bench.memory.activity = calibration(.hold)
        _ = bench.check(97, at: 2_020)
        XCTAssertNil(bench.holdUntil)
    }

    func testCalibrationTimesOutWhilePaused() {
        let day: TimeInterval = 86_400
        func expectTimeout(_ phase: CalibrationPhase, _ percent: Int? = 90, _ change: (inout Bench) -> Void) {
            var bench = Bench(calibration(phase))
            change(&bench)
            XCTAssertEqual(bench.check(percent, at: day - 1).notices, [])
            XCTAssertNotNil(bench.phase)
            let ended = bench.check(percent, at: day)
            XCTAssertEqual(ended.notices, [.calibrationTimedOut])
            XCTAssertNil(ended.dischargeFloor)
            XCTAssertFalse(ended.keepsAwake)
            XCTAssertEqual(ended.ceiling, 80)
            XCTAssertEqual(bench.memory.activity, .none)
            XCTAssertEqual(bench.check(percent).notices, [])
        }
        for phase in CalibrationPhase.allCases {
            expectTimeout(phase) { _ in }
            expectTimeout(phase) { $0.plug(false) }
            expectTimeout(phase) { $0.temperature = 40 }
            expectTimeout(phase) { $0.temperature = nil }
            expectTimeout(phase) { $0.isLidClosed = true }
            expectTimeout(phase, nil) { _ in }
        }
    }

    // MARK: Interrupted step 2

    /// Each way step 2 can pause while the charger is connected, starting from a running cut.
    private static let step2Pauses: [(String, Int, (inout Bench) -> Void)] = [
        ("lid closed", 60, { $0.isLidClosed = true }),
        ("no temperature", 60, { $0.temperature = nil }),
        ("helper trouble", 60, { $0.canUseHelper = false }),
        ("heat below 80%", 60, { $0.temperature = 40 }),
        ("heat above 80%", 90, { $0.temperature = 40 })
    ]

    /// Step 2 drains the battery, so a pause must not charge it to 100 meanwhile.
    func testPausedStep2KeepsTheUserLimit() {
        for capabilities in [Self.apple, Self.inhibit, Self.cap] {
            for (name, percent, pause) in Self.step2Pauses {
                var bench = Bench(calibration(.dischargeLow))
                bench.capabilities = capabilities
                XCTAssertEqual(bench.check(percent).dischargeFloor, 15, name)
                pause(&bench)
                let paused = bench.check(percent)
                XCTAssertNil(paused.dischargeFloor, name)
                XCTAssertEqual(bench.phase, .dischargeLow, name)
                XCTAssertLessThanOrEqual(paused.ceiling, 80, "\(name) \(capabilities.backend)")
                if capabilities == Self.inhibit {
                    // Held by the inhibit key at the limit, as without calibration.
                    XCTAssertTrue(bench.check(80).isInhibited, name)
                    XCTAssertTrue(bench.check(79).isInhibited, name)
                    // Heat holds it anywhere.
                    XCTAssertEqual(bench.check(78).isInhibited, name.hasPrefix("heat"), name)
                }
            }
        }
    }

    /// The other steps go on as before: they charge to 100, and step 5 drains to the limit.
    func testOnlyStep2KeepsTheLimitWhilePaused() {
        for phase in [CalibrationPhase.chargeFull, .chargeAgain, .hold] {
            var bench = Bench(calibration(phase))
            bench.isLidClosed = true
            for _ in 0..<5 {
                let plan = bench.check(60)
                XCTAssertEqual(plan.ceiling, 100, "\(phase)")
                XCTAssertEqual(plan.status, .calibrating(phase, paused: .lidClosed))
                XCTAssertEqual(plan.notices, [])
            }
        }
        var bench = Bench(calibration(.dischargeToLimit))
        for _ in 0..<5 {
            XCTAssertEqual(bench.check(90).dischargeFloor, 80)
            bench.isLidClosed = true
            let paused = bench.check(90)
            XCTAssertEqual(paused.status, .calibrating(.dischargeToLimit, paused: .lidClosed))
            XCTAssertEqual(paused.ceiling, 80)
            XCTAssertEqual(paused.notices, [])
            bench.isLidClosed = false
        }
        XCTAssertEqual(bench.phase, .dischargeToLimit)
    }

    /// The third pause that interrupts a running cut ends the calibration, whatever caused it.
    func testThirdInterruptionEndsTheCalibration() {
        for capabilities in [Self.apple, Self.inhibit] {
            for (name, percent, pause) in Self.step2Pauses {
                var bench = Bench(calibration(.dischargeLow))
                bench.capabilities = capabilities
                for round in 1...3 {
                    XCTAssertEqual(bench.check(percent).dischargeFloor, 15, "\(name) round \(round)")
                    pause(&bench)
                    let paused = bench.check(percent)
                    XCTAssertEqual(paused.notices, [], "\(name) round \(round)")
                    XCTAssertEqual(bench.phase, .dischargeLow, "\(name) round \(round)")
                    if round < 3 {
                        // Waiting longer is no new interruption.
                        for _ in 0..<5 { XCTAssertEqual(bench.check(percent).notices, []) }
                        bench.temperature = 30
                        bench.isLidClosed = false
                        bench.canUseHelper = true
                    }
                }
                let ended = bench.check(percent)
                let reason: BatteryPauseReason = name.hasPrefix("heat") ? .hot
                    : name == "lid closed" ? .lidClosed : name == "no temperature" ? .noTemperature : .helper
                XCTAssertEqual(ended.notices, [.calibrationInterrupted(reason)], name)
                XCTAssertEqual(bench.memory.activity, .none, name)
                XCTAssertNil(ended.dischargeFloor, name)
                XCTAssertFalse(ended.keepsAwake, name)
                XCTAssertLessThanOrEqual(ended.ceiling, 80, name)
                XCTAssertEqual(bench.check(percent).notices, [], "told once")
            }
        }
    }

    /// Without a charger nothing charges, and waiting for one is no interruption.
    func testUnpluggingDoesNotCount() {
        var bench = Bench(calibration(.dischargeLow))
        for _ in 0..<5 {
            XCTAssertEqual(bench.check(60).dischargeFloor, 15)
            bench.plug(false)
            // During a cut macOS needs a moment to tell an unplug from the cut.
            var statuses: [BatteryStatus] = []
            for _ in 0..<5 { statuses.append(bench.check(60, at: bench.time + 30).status) }
            XCTAssertEqual(statuses.last, .calibrating(.dischargeLow, paused: .unplugged))
            bench.plug(true)
            _ = bench.check(60, at: bench.time + 30)
        }
        XCTAssertEqual(bench.check(60).dischargeFloor, 15)
        XCTAssertEqual(bench.phase, .dischargeLow)
    }

    /// A step 2 that never got to drain was not interrupted.
    func testAPauseFromTheStartDoesNotCount() {
        var bench = Bench(calibration(.dischargeLow))
        for _ in 0..<5 {
            bench.isLidClosed = true
            XCTAssertEqual(bench.check(60).status, .calibrating(.dischargeLow, paused: .lidClosed))
            bench.isLidClosed = false
            bench.canUseHelper = false
            XCTAssertEqual(bench.check(60).status, .calibrating(.dischargeLow, paused: .helper))
            bench.canUseHelper = true
        }
        XCTAssertEqual(bench.phase, .dischargeLow)
        XCTAssertEqual(bench.check(60).dischargeFloor, 15)
    }

    /// 20 points charged during the pauses of step 2, in one or in two of them, end the calibration.
    func testGainDuringPausesEndsTheCalibration() {
        for gains in [[20], [12, 8]] {
            var bench = Bench(calibration(.dischargeLow))
            var percent = 40
            for (index, gain) in gains.enumerated() {
                XCTAssertEqual(bench.check(percent).dischargeFloor, 15)
                bench.isLidClosed = true
                for _ in 0...gain {
                    let plan = bench.check(percent, charging: true)
                    XCTAssertEqual(plan.notices, [])
                    XCTAssertEqual(bench.phase, .dischargeLow, "\(gains) pause \(index)")
                    percent += 1
                }
                percent -= 1
                // Some of it drains again, which takes nothing back.
                bench.isLidClosed = false
                percent -= 5
            }
            bench.isLidClosed = true
            let ended = bench.check(percent + 5)
            XCTAssertEqual(ended.notices, [.calibrationInterrupted(.lidClosed)], "\(gains)")
            XCTAssertEqual(bench.memory.activity, .none)
        }
    }

    /// While the heat cut runs, the battery drains as step 2 wants. Only its end is an interruption.
    func testHeatCutInStep2CountsWhenItEnds() {
        var bench = Bench(calibration(.dischargeLow)) { $0.disconnectWhenHot = true }
        XCTAssertEqual(bench.check(70).dischargeFloor, 15)
        bench.temperature = 40
        let cut = bench.check(70)
        XCTAssertEqual(cut.dischargeFloor, 60)
        XCTAssertEqual(cut.status, .calibrating(.dischargeLow, paused: .hot))
        XCTAssertEqual(bench.memory.interruptions?.count ?? 0, 0)
        XCTAssertNil(bench.check(60).dischargeFloor)
        XCTAssertEqual(bench.memory.interruptions?.count, 1)
        for _ in 0..<5 { _ = bench.check(61) }
        XCTAssertEqual(bench.memory.interruptions?.count, 1)
    }

    /// A new calibration starts with nothing counted.
    func testANewCalibrationCountsAnew() {
        var bench = Bench(calibration(.dischargeLow))
        for _ in 1...2 {
            _ = bench.check(60)
            bench.isLidClosed = true
            _ = bench.check(60)
            bench.isLidClosed = false
        }
        XCTAssertEqual(bench.memory.interruptions?.count, 2)
        bench.memory.activity = .calibration(
            phase: .dischargeLow, startedAt: Self.start.addingTimeInterval(bench.time), holdUntil: nil
        )
        _ = bench.check(60)
        bench.isLidClosed = true
        XCTAssertEqual(bench.check(60).notices, [])
        XCTAssertEqual(bench.memory.interruptions?.count, 1)
    }

    /// A crude battery: draining warms it to 41 °C, charging and rest cool it to 33 °C. Before, step 2 drained and
    /// charged the battery all day long. Now it ends, and moves the charge less than 150 points in all.
    func testStep2EndsInAWarmRoom() {
        // How much of the way to its target the temperature goes in 10 s: fast and slow.
        for (capabilities, rate) in [Self.apple, Self.inhibit, Self.cap].flatMap({ mac in [(mac, 0.02), (mac, 0.005)] }) {
            for isCutOn in [false, true] {
                var bench = Bench(calibration(.dischargeLow)) { $0.disconnectWhenHot = isCutOn }
                bench.capabilities = capabilities
                var percent = 100.0
                var temperature = 33.0
                var moved = 0.0
                var steps = 0
                while bench.phase == .dischargeLow, steps < 8_640 {
                    steps += 1
                    bench.temperature = temperature
                    let isCharging = !bench.isCut && percent < 100
                    let plan = bench.check(Int(percent), charging: isCharging)
                    let isCut = plan.dischargeFloor != nil
                    let ceiling = Double(plan.isInhibited ? 0 : plan.ceiling)
                    let before = percent
                    if isCut {
                        percent -= 0.12
                        temperature += (41 - temperature) * rate
                    } else {
                        if percent < ceiling { percent = min(ceiling, percent + 0.1) }
                        temperature += (33 - temperature) * rate
                    }
                    moved += abs(percent - before)
                }
                let name = "\(capabilities.backend) cut \(isCutOn) rate \(rate)"
                XCTAssertNotEqual(bench.phase, .dischargeLow, "\(name): still in step 2 after a day")
                XCTAssertLessThan(moved, 150, name)
            }
        }
    }

    func testCalibrationDoesNotKeepAwakeUnplugged() {
        var bench = Bench(calibration()) { $0.allowLidClosed = true }
        XCTAssertTrue(bench.check(90).keepsAwake)
        bench.plug(false)
        for percent in [90, nil] as [Int?] {
            let plan = bench.check(percent)
            XCTAssertFalse(plan.keepsAwake)
            XCTAssertFalse(plan.allowsLidClosed, "a closed Mac in a bag must sleep")
            XCTAssertEqual(plan.ceiling, 80)
        }
        XCTAssertEqual(bench.check(89).status, .calibrating(.chargeFull, paused: .unplugged))
        bench.plug(true)
        XCTAssertEqual(bench.check(89).ceiling, 100)
        XCTAssertTrue(bench.check(nil).keepsAwake, "one failed read does not let the Mac sleep")
        bench.temperature = 40
        XCTAssertTrue(bench.check(89).keepsAwake)
    }

    func testUnplugDuringTheLowPhaseGoesOnAfterwards() {
        var bench = Bench(calibration(.dischargeLow))
        _ = bench.check(60)
        bench.plug(false)
        _ = bench.check(60)
        let unplugged = bench.check(60)
        XCTAssertEqual(unplugged.status, .calibrating(.dischargeLow, paused: .unplugged))
        XCTAssertNil(unplugged.dischargeFloor)
        bench.plug(true)
        XCTAssertEqual(bench.check(55).dischargeFloor, 15)
    }

    func testClockSetBackDuringCalibration() {
        // The hold never has more than an hour to go.
        var bench = Bench(calibration(.hold))
        _ = bench.check(100, at: 0)
        _ = bench.check(100, at: 1_000)
        XCTAssertEqual(bench.check(100, at: -50_000).phaseStatus, .hold)
        XCTAssertEqual(bench.holdUntil, -46_400)
        XCTAssertEqual(bench.check(100, at: -46_400).phaseStatus, .dischargeToLimit)
        // The day counts from the new time, and a small step back does not end it.
        bench = Bench(calibration())
        bench.plug(false)
        XCTAssertEqual(bench.check(50, at: -5).notices, [])
        XCTAssertEqual(bench.check(50, at: -50_000).notices, [])
        XCTAssertEqual(bench.check(50, at: 36_399).notices, [])
        XCTAssertEqual(bench.check(50, at: 36_400).notices, [.calibrationTimedOut])
    }

    func testEndOfCalibrationAgreesWithSailingAndTheStartStep() {
        var bench = Bench(calibration(.dischargeToLimit)) { $0.sailing = true; $0.limit = 90 }
        bench.memory.isSailingDown = false
        bench.memory.wantsStartCharge = true
        _ = bench.check(91)
        let done = bench.check(89)
        XCTAssertEqual(done.notices, [.calibrationDone])
        XCTAssertEqual(done.status, .sailing(from: 90, to: 80))
        XCTAssertFalse(bench.memory.wantsStartCharge)
        XCTAssertNil(bench.memory.startCharge)

        // Stopped halfway down, the battery is charged again, also with Sailing on.
        bench = Bench(calibration(.dischargeLow)) { $0.sailing = true; $0.limit = 90 }
        bench.memory.isSailingDown = true
        _ = bench.check(40)
        bench.memory.activity = .none
        bench.isCut = false
        let stopped = bench.check(40)
        XCTAssertEqual(stopped.ceiling, 100)
        XCTAssertEqual(stopped.status, .waitingToCharge(to: 90))

        // Between the bounds Sailing holds, whatever it was doing before.
        bench = Bench(calibration(.dischargeLow)) { $0.sailing = true; $0.limit = 90 }
        bench.memory.isSailingDown = false
        _ = bench.check(86)
        bench.memory.activity = .none
        XCTAssertEqual(bench.check(85).status, .sailing(from: 90, to: 80))
    }

    // MARK: Blocker

    func testBlockerReasons() {
        func blocker(_ activity: BatteryActivity, _ change: (inout Bench) -> Void = { _ in }) -> BatteryPauseReason? {
            var bench = Bench()
            change(&bench)
            return BatteryPlanner.blocker(for: activity, bench.input(90), memory: bench.memory)
        }
        for activity in [BatteryActivity.discharge, calibration()] {
            XCTAssertNil(blocker(activity))
            XCTAssertEqual(blocker(activity) { $0.plug(false) }, .unplugged)
            XCTAssertEqual(blocker(activity) { $0.temperature = 38 }, .hot)
            XCTAssertNil(blocker(activity) { $0.temperature = 45; $0.settings.heatProtection = false })
            XCTAssertEqual(blocker(activity) { $0.temperature = nil }, .noTemperature)
            XCTAssertEqual(blocker(activity) { $0.isLidClosed = true }, .lidClosed)
            XCTAssertNil(blocker(activity) { $0.isLidClosed = true; $0.settings.allowLidClosed = true })
            XCTAssertEqual(blocker(activity) { $0.canUseHelper = false }, .helper)
            XCTAssertEqual(blocker(activity) { $0.capabilities = Self.noAdapterKey }, .helper)
            // While the adapter is cut only the cable counts.
            XCTAssertNil(blocker(activity) { $0.isCut = true; $0.external = false })
            XCTAssertNil(blocker(activity) { $0.isCut = true; $0.cable = false }, "one empty read")
            XCTAssertEqual(blocker(activity) { $0.isCut = true; $0.cable = false; $0.memory.emptyCableReads = 2 }, .unplugged)
            // Just after a cut macOS reports no charger, with and without a cable signal.
            for cable in [true, nil] as [Bool?] {
                XCTAssertNil(blocker(activity) {
                    $0.external = false
                    $0.cable = cable
                    $0.memory.lastCutSeen = Self.start
                    $0.time = 4
                })
            }
            // Later macOS decides, whatever the signal says.
            XCTAssertEqual(blocker(activity) { $0.external = false }, .unplugged)
            for seconds in [5.0, 60] {
                XCTAssertEqual(blocker(activity) {
                    $0.external = false
                    $0.memory.distrustsCableSignal = true
                    $0.memory.lastCutSeen = Self.start
                    $0.time = seconds
                }, .unplugged)
            }
            // Still hot from before, two degrees below the threshold.
            XCTAssertEqual(blocker(activity) { $0.temperature = 37; $0.memory.isHot = true }, .hot)
            XCTAssertNil(blocker(activity) { $0.temperature = 35; $0.memory.isHot = true })
        }
        XCTAssertNil(blocker(.topUp) { $0.temperature = nil; $0.isLidClosed = true; $0.canUseHelper = false })
        XCTAssertEqual(blocker(.topUp) { $0.plug(false) }, .unplugged)
        XCTAssertEqual(blocker(.topUp) { $0.temperature = 38 }, .hot)
        XCTAssertEqual(blocker(.topUp) { $0.capabilities = Self.inhibit; $0.canUseHelper = false }, .helper)
        XCTAssertNil(blocker(.none) { $0.plug(false) })
    }

    /// A button that is enabled must do something. With no cut and no doubt about the cable, blocker and plan
    /// see the same.
    func testNoBlockerMeansThatTheDischargeStarts() {
        var starts = 0, blocked = 0
        func compare(_ bench: Bench, _ percent: Int) {
            var bench = bench
            let input = bench.input(percent)
            let blocker = BatteryPlanner.blocker(for: .discharge, input, memory: bench.memory)
            bench.memory.activity = .discharge
            let plan = BatteryPlanner.plan(input, memory: &bench.memory)
            let limit = bench.capabilities.nearestLimit(to: bench.settings.limit) ?? 100
            if percent <= limit || limit == 100 {
                XCTAssertNil(plan.dischargeFloor)
            } else if let blocker {
                blocked += 1
                XCTAssertNil(plan.dischargeFloor, "\(blocker), \(input)")
            } else {
                starts += 1
                XCTAssertNotNil(plan.dischargeFloor, "\(input)")
            }
        }
        var memories = [BatteryMemory()]
        var memory = BatteryMemory()
        memory.isHot = true
        memories.append(memory)
        memory = BatteryMemory()
        memory.isHelperInTrouble = true
        memory.lastHelperFloor = Self.start
        memories.append(memory)
        // A cut and an unplug that are over.
        memory = BatteryMemory()
        memory.lastCutSeen = Self.start
        memory.emptyCableReads = 2
        memory.distrustsCableSignal = true
        memories.append(memory)
        memory.distrustsCableSignal = false
        memory.holdsFullUntilUnplugged = true
        memories.append(memory)

        let unsupported = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [], hardware: BatteryHardware(canDischarge: true)
        )
        for memory in memories {
            for capabilities in [Self.apple, Self.inhibit, Self.cap, Self.noAdapterKey, unsupported] {
                for (external, cable) in [(true, true), (true, false), (true, nil), (false, true), (false, false), (false, nil)]
                    as [(Bool, Bool?)] {
                    for temperature in [nil, 30, 36, 37, 38, 45] as [Double?] {
                        for flags in 0..<16 {
                            var bench = Bench { $0.heatProtection = flags & 1 == 0; $0.allowLidClosed = flags & 2 != 0 }
                            bench.memory = memory
                            bench.capabilities = capabilities
                            bench.external = external
                            bench.cable = cable
                            bench.temperature = temperature
                            bench.isLidClosed = flags & 4 != 0
                            bench.canUseHelper = flags & 8 == 0
                            bench.time = 60
                            for percent in [80, 81, 100] { compare(bench, percent) }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(starts, 100)
        XCTAssertGreaterThan(blocked, 100)
    }

    // MARK: Random walk

    /// SplitMix64, so that every run walks the same way.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func rolls(_ chance: Double) -> Bool { Double.random(in: 0..<1, using: &self) < chance }
    }

    /// Times are real seconds: a clock set back does not shorten them.
    func testRandomWalkKeepsTheInvariants() {
        var cuts = 0, heatCuts = 0, shortCuts = 0, timeouts = 0, done = 0, lateUnplugs = 0, troubles = 0
        var checkedWithoutTrust = 0
        for seed in 1...100 as ClosedRange<UInt64> {
            var dice = Dice(state: seed)
            let machines = [Self.apple, Self.inhibit, Self.cap]
            var bench = Bench()
            bench.capabilities = machines[Int(seed) % machines.count]
            // Some Macs have no cable signal, and on some it is empty during a cut.
            let hasSignal = seed % 4 != 0
            let isWrongWhileCut = hasSignal && seed % 7 == 0
            // Some walks are calm enough to finish a calibration.
            let trouble = seed % 2 == 0 ? 0.03 : 0.002
            // In some, the checks are far apart and whatever pauses a calibration lasts for hours.
            let isSlow = seed % 5 == 0
            let recovers = isSlow ? 0.005 : 0.3
            // Out for long enough to need the cable check.
            let replugs = isWrongWhileCut ? 0.03 : recovers
            let starts = seed % 3 == 0 ? 0.02 : 0.004

            var percent = Double.random(in: 20...100, using: &dice)
            var isPlugged = true
            var sawCut = false
            var floorAsked: Int?
            var recheck: TimeInterval = 10
            var emptyReads = 0
            var falseUnplugs = 0
            var unpluggedFor: TimeInterval = 0, noticeBy: TimeInterval = 0
            var isNoticed = false
            var gaps: [TimeInterval] = []
            var sinceTrouble = TimeInterval.infinity
            var firstHotCut: Int?
            var phase: CalibrationPhase?
            var calibrationTime: TimeInterval = 0, calibrationJumps: TimeInterval = 0

            for step in 0..<500 {
                let place = "seed \(seed), step \(step)"
                var elapsed = [1.0, 5, 10, 10, 10, 60, 300].randomElement(using: &dice)!
                if isSlow || dice.rolls(0.2) { elapsed = 900 }
                if recheck < 10, isWrongWhileCut || dice.rolls(0.7) { elapsed = recheck }
                let jump = dice.rolls(trouble / 3) ? [3.0, 600, 20_000].randomElement(using: &dice)! : 0
                bench.time += elapsed - jump
                gaps = gaps.suffix(2) + [elapsed]
                sinceTrouble += elapsed

                // Since the last check: the battery follows the adapter at up to a point a minute, and the
                // helper ends the cut at its floor, with a reading up to a point lower, or for its own reasons.
                let wasCut = bench.isCut
                let change = elapsed / 60 * Double.random(in: 0.3...1, using: &dice)
                percent = min(max(percent + (wasCut || !isPlugged ? -change : change), 1), 100)
                if wasCut, let floor = floorAsked {
                    let stop = Double(floor + Int.random(in: 0...1, using: &dice))
                    if percent <= stop {
                        percent = stop
                        bench.isCut = false
                        bench.memory.helperReachedFloor = dice.rolls(0.8)
                    } else if dice.rolls(trouble) {
                        bench.isCut = false
                    }
                }
                let hasJustEnded = wasCut && !bench.isCut
                if hasJustEnded && !sawCut { shortCuts += 1 }

                if dice.rolls(isPlugged ? trouble : replugs) { isPlugged.toggle() }
                if dice.rolls(bench.isLidClosed ? recovers : trouble) { bench.isLidClosed.toggle() }
                if dice.rolls(trouble) { bench.settings.allowLidClosed.toggle() }
                if dice.rolls(trouble) { bench.settings.automaticDischarge.toggle() }
                if dice.rolls(trouble) { bench.settings.sailing.toggle() }
                if dice.rolls(trouble) { bench.settings.disconnectWhenHot.toggle() }
                if dice.rolls(trouble) { bench.settings.limit = Int.random(in: 20...100, using: &dice) }
                bench.canUseHelper = !dice.rolls(trouble)
                if dice.rolls(0.1) {
                    let isHot = dice.rolls(trouble * 5)
                    bench.temperature = Double.random(in: isHot ? 36...45 : 25...35, using: &dice)
                }
                let temperature = bench.temperature
                if dice.rolls(trouble) { bench.temperature = nil }
                if dice.rolls(starts) {
                    let now = Self.start.addingTimeInterval(bench.time)
                    let calibration = BatteryActivity.calibration(phase: .chargeFull, startedAt: now, holdUntil: nil)
                    bench.memory.activity = [.none, .topUp, .discharge, calibration, calibration]
                        .randomElement(using: &dice)!
                    phase = nil
                    calibrationTime = 0
                    calibrationJumps = 0
                }

                let isCut = bench.isCut
                let shown = dice.rolls(trouble) ? nil : Int(percent)
                // macOS says nothing reliable during a cut, and for up to 2 s after it.
                let isUnreliable = isCut || hasJustEnded || (sawCut && elapsed <= 2)
                bench.external = isUnreliable ? Bool.random(using: &dice) : isPlugged
                bench.cable = hasSignal ? isPlugged && !(isWrongWhileCut && isCut) : nil
                emptyReads = bench.cable == false ? emptyReads + 1 : 0
                let isCharging = isPlugged && !isCut && dice.rolls(0.5)
                let distrusted = bench.memory.distrustsCableSignal
                let input = bench.input(shown, charging: isCharging, full: percent >= 99)

                let plan = BatteryPlanner.plan(input, memory: &bench.memory)
                let settings = bench.settings
                let limit = bench.capabilities.nearestLimit(to: settings.limit)!
                let isCalibrationUnplugged = bench.phase.map {
                    plan.status == .calibrating($0, paused: .unplugged)
                } ?? false
                let saysUnplugged = plan.status == .unplugged || isCalibrationUnplugged

                // Heat is over for sure below 36 degrees, and the points start anew after an unplug.
                if !isPlugged || (bench.temperature ?? 99) < 36 { firstHotCut = nil }
                if let floor = plan.dischargeFloor {
                    cuts += 1
                    XCTAssertNotNil(shown, place)
                    XCTAssertGreaterThan(shown ?? 0, floor, place)
                    XCTAssertTrue((15...95).contains(floor), place)
                    XCTAssertTrue(bench.canUseHelper, place)
                    XCTAssertTrue(!bench.isLidClosed || settings.allowLidClosed, place)
                    XCTAssertTrue(emptyReads < 2 || bench.memory.distrustsCableSignal, place)
                    XCTAssertTrue(isCut || bench.external || bench.cable == true, place)
                    XCTAssertGreaterThanOrEqual(sinceTrouble, 300, place)
                    if bench.memory.isHot {
                        heatCuts += 1
                        XCTAssertTrue(settings.disconnectWhenHot, place)
                        XCTAssertGreaterThanOrEqual(floor, 30, place)
                        XCTAssertTrue(bench.temperature != nil || isCut, place)
                        firstHotCut = firstHotCut ?? shown
                        XCTAssertGreaterThanOrEqual(floor, firstHotCut! - 10, place)
                    } else {
                        XCTAssertNotNil(bench.temperature, place)
                        XCTAssertLessThan(bench.temperature ?? 99, 38, place)
                        if bench.phase == .dischargeLow {
                            XCTAssertEqual(floor, 15, place)
                        } else {
                            XCTAssertGreaterThanOrEqual(floor, min(limit, 95), place)
                        }
                    }
                }

                // The cable.
                if isPlugged {
                    unpluggedFor = 0
                    isNoticed = false
                    noticeBy = 300
                    if saysUnplugged {
                        XCTAssertTrue(isWrongWhileCut && !distrusted, place)
                        falseUnplugs += 1
                    }
                } else {
                    unpluggedFor += elapsed
                    noticeBy += jump
                    if saysUnplugged {
                        if !hasSignal && !isNoticed && unpluggedFor > 200 { lateUnplugs += 1 }
                        isNoticed = true
                    } else if shown != nil, !hasSignal || distrusted {
                        if distrusted { checkedWithoutTrust += 1 }
                        // A check far from the last one sees it late, and the answer comes with the next.
                        XCTAssertLessThanOrEqual(unpluggedFor, noticeBy + gaps.reduce(0, +), place)
                    }
                }
                if bench.memory.distrustsCableSignal && !distrusted {
                    XCTAssertTrue(isPlugged, place)
                }

                if plan.ceiling >= 100 {
                    XCTAssertTrue(
                        limit == 100 || bench.memory.activity == .topUp || bench.phase != nil
                            || bench.memory.startCharge != nil,
                        place
                    )
                }
                XCTAssertTrue(!plan.allowsLidClosed || settings.allowLidClosed, place)
                XCTAssertTrue(!plan.keepsAwake || bench.phase != nil, place)
                XCTAssertTrue((1...10).contains(plan.recheckAfter), place)

                // A calibration only goes forward. A clock set back may add its jump to the day and no more.
                if let before = phase, let after = bench.phase {
                    XCTAssertGreaterThanOrEqual(after.rawValue, before.rawValue, place)
                }
                if phase != nil {
                    calibrationTime += elapsed
                    calibrationJumps += jump
                    if bench.phase != nil {
                        XCTAssertLessThan(calibrationTime, 86_400 + calibrationJumps, place)
                    }
                }
                phase = bench.phase
                if plan.notices.contains(.calibrationTimedOut) { timeouts += 1 }
                if plan.notices.contains(.calibrationDone) { done += 1 }

                // What the hardware makes of the plan. The helper may refuse, or fail to read the battery.
                bench.temperature = temperature
                sawCut = isCut
                floorAsked = plan.dischargeFloor
                recheck = plan.recheckAfter
                bench.isCut = plan.dischargeFloor != nil && !dice.rolls(trouble)
                if let floor = plan.dischargeFloor, Int(percent) > floor + 25, dice.rolls(trouble) {
                    bench.isCut = false
                    bench.memory.helperReachedFloor = true
                    sinceTrouble = 0
                    troubles += 1
                }
            }
            XCTAssertLessThanOrEqual(falseUnplugs, 3, "seed \(seed)")
        }
        // The walk went where the rules are.
        XCTAssertGreaterThan(cuts, 1_000)
        for count in [heatCuts, shortCuts, done, lateUnplugs, troubles, checkedWithoutTrust] { XCTAssertGreaterThan(count, 10) }
        XCTAssertGreaterThan(timeouts, 0)
    }
}

private extension BatteryPlan {
    var phaseStatus: CalibrationPhase? {
        guard case .calibrating(let phase, nil) = status else { return nil }
        return phase
    }
}
