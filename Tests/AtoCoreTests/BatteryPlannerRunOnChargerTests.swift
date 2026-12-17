import XCTest
import AtoCore
import SettingsKit
import SMCKit
@testable import RulesKit

/// "Run on the charger": the plan holds the battery where macOS or the keys will not drain it.
final class BatteryPlannerRunOnChargerTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private static let apple = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [80, 85, 90, 95, 100],
        hardware: BatteryHardware(canDischarge: true)
    )
    private static let inhibit = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [],
        hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true)
    )
    private static let cap = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [],
        hardware: BatteryHardware(canCapCharge: true)
    )

    /// Plugged in, cool, lid open and not charging, unless told otherwise. The switch is on.
    private func input(
        _ percent: Int?,
        charging: Bool = false,
        plugged: Bool = true,
        temperature: Double? = 30,
        capabilities: BatteryCapabilities = apple,
        current: Int? = nil,
        after: TimeInterval = 0,
        _ change: (inout BatteryPreferences) -> Void = { _ in }
    ) -> BatteryPlanInput {
        var settings = BatteryPreferences()
        settings.enabled = true
        settings.runOnCharger = true
        change(&settings)
        return BatteryPlanInput(
            reading: BatteryReading(
                percent: percent,
                isCharging: charging,
                isFullyCharged: false,
                externalConnected: plugged,
                cableConnected: plugged,
                temperatureCelsius: temperature,
                isLidClosed: false,
                batteryCurrentMa: current
            ),
            settings: settings,
            capabilities: capabilities,
            canUseHelper: true,
            isAdapterCut: false,
            now: Self.start.addingTimeInterval(after)
        )
    }

    // MARK: Apple limits

    func testAppleHoldsAtLowestLimitAtOrAboveThePercentage() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(83), memory: &memory)
        XCTAssertEqual(plan.ceiling, 85, "80 would make macOS drain 83 to 80")
        XCTAssertEqual(plan.status, .onCharger(at: 83))
        XCTAssertEqual(memory.chargerHold, 85)
        XCTAssertFalse(plan.isPlainLimit)
        XCTAssertNil(plan.dischargeFloor)
    }

    func testAChargingBatteryKeepsTheChargingStatus() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(83, charging: true), memory: &memory)
        XCTAssertEqual(plan.ceiling, 85)
        XCTAssertEqual(plan.status, .charging(to: 85))
    }

    func testAppleAtExactLimitHoldsThatLimit() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(85), memory: &memory).ceiling, 85)
    }

    func testAppleAbove95Holds100() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(97), memory: &memory)
        XCTAssertEqual(plan.ceiling, 100)
        XCTAssertEqual(plan.status, .onCharger(at: 97))
    }

    func testAppleBelowLowestLimitHoldsLowest() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(60), memory: &memory).ceiling, 80)
    }

    func testTheUsersLimitAndSailingAreReplacedWhileItHolds() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(83) { $0.limit = 80; $0.sailing = true }, memory: &memory)
        XCTAssertEqual(plan.ceiling, 85)
        XCTAssertEqual(plan.status, .onCharger(at: 83))
        XCTAssertNil(memory.isSailingDown)
        XCTAssertFalse(memory.holdsFullUntilUnplugged)
    }

    // MARK: Direct backend

    func testDirectHoldsThePercentage() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(63, capabilities: Self.inhibit), memory: &memory)
        XCTAssertEqual(plan.ceiling, 63)
        XCTAssertTrue(plan.isInhibited)
        XCTAssertEqual(plan.status, .onCharger(at: 63))

        var capMemory = BatteryMemory()
        let capPlan = BatteryPlanner.plan(input(63, capabilities: Self.cap), memory: &capMemory)
        XCTAssertEqual(capPlan.ceiling, 63)
        XCTAssertFalse(capPlan.isInhibited, "a Mac without an inhibit key holds with the cap alone")
    }

    func testDirectBelowTheCapRangeHoldsItsLowerBound() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(10, capabilities: Self.inhibit), memory: &memory)
        XCTAssertEqual(plan.ceiling, BatteryCommand.capRange.lowerBound)
    }

    // MARK: The latch

    func testLatchIsKeptWhilePercentageFalls() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(85, after: 0), memory: &memory).ceiling, 85)
        XCTAssertEqual(BatteryPlanner.plan(input(84, after: 10), memory: &memory).ceiling, 85)

        var direct = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(85, capabilities: Self.inhibit), memory: &direct).ceiling, 85)
        let plan = BatteryPlanner.plan(input(84, capabilities: Self.inhibit, after: 10), memory: &direct)
        XCTAssertEqual(plan.ceiling, 85, "latched, so the cap does not follow the battery down")
        XCTAssertTrue(plan.isInhibited)
    }

    /// A point over the limit is what macOS may show while it holds, and costs a 1% drain at most.
    func testAppleLatchKeepsAOnePointOvershootAndRisesFromTwo() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(85), memory: &memory).ceiling, 85)
        XCTAssertEqual(BatteryPlanner.plan(input(86, after: 10), memory: &memory).ceiling, 85)
        XCTAssertEqual(memory.chargerHold, 85)
        let raised = BatteryPlanner.plan(input(87, after: 20), memory: &memory)
        XCTAssertEqual(raised.ceiling, 90, "85 would make macOS drain 87 to 85")
        XCTAssertEqual(memory.chargerHold, 90)
        XCTAssertEqual(BatteryPlanner.plan(input(85, after: 30), memory: &memory).ceiling, 90, "it never falls back")
    }

    func testDirectLatchNeverRises() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(63, capabilities: Self.inhibit), memory: &memory)
        for (index, percent) in [64, 65, 70].enumerated() {
            let plan = BatteryPlanner.plan(
                input(percent, capabilities: Self.inhibit, after: Double(index + 1) * 10), memory: &memory
            )
            XCTAssertEqual(plan.ceiling, 63, "a cap below the percentage stops charging and does not drain")
        }
        XCTAssertEqual(memory.chargerHold, 63)
    }

    func testAppleAt100Holds100() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(100), memory: &memory).ceiling, 100)
    }

    func testAppleLimitsThatEndAt95StillHoldAtOrAboveThePercentage() {
        let short = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [80, 85, 90, 95], hardware: BatteryHardware(canDischarge: true)
        )
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(97, capabilities: short), memory: &memory)
        XCTAssertEqual(plan.ceiling, 100, "a ceiling below the percentage would drain it")
    }

    func testAnUnreadablePercentageKeepsTheHold() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(83), memory: &memory)
        let plan = BatteryPlanner.plan(input(nil, after: 10), memory: &memory)
        XCTAssertEqual(plan.ceiling, 85, "one failed read must not write a lower limit")
        XCTAssertEqual(plan.status, .unknown)
        XCTAssertEqual(memory.chargerHold, 85)

        var noLatch = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(nil) { $0.limit = 90 }, memory: &noLatch).ceiling, 90)

        var off = BatteryMemory()
        _ = BatteryPlanner.plan(input(83), memory: &off)
        let user = BatteryPlanner.plan(input(nil, after: 10) { $0.runOnCharger = false; $0.limit = 80 }, memory: &off)
        XCTAssertEqual(user.ceiling, 80)
    }

    func testTheHoldEndsAnAutomaticDischarge() {
        var memory = BatteryMemory()
        memory.isDischargingAutomatically = true
        _ = BatteryPlanner.plan(input(90), memory: &memory)
        XCTAssertFalse(memory.isDischargingAutomatically)
    }

    func testUnpluggingDropsTheLatch() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(95), memory: &memory)
        XCTAssertEqual(memory.chargerHold, 95)
        let unplugged = BatteryPlanner.plan(input(94, plugged: false, after: 10), memory: &memory)
        XCTAssertNil(memory.chargerHold)
        XCTAssertEqual(unplugged.status, .unplugged)
        XCTAssertEqual(BatteryPlanner.plan(input(70, after: 20), memory: &memory).ceiling, 80)
        XCTAssertEqual(memory.chargerHold, 80)
    }

    func testTopUpDischargeCalibrationAndHeatWinOverTheHold() {
        // Latched at 85, then something else takes over at 91: the hold begins again from 91, not from 83.
        func start(_ prepare: (inout BatteryMemory) -> Void) -> BatteryMemory {
            var memory = BatteryMemory()
            _ = BatteryPlanner.plan(input(83), memory: &memory)
            XCTAssertEqual(memory.chargerHold, 85)
            prepare(&memory)
            return memory
        }

        var topUp = start { $0.activity = .topUp }
        var plan = BatteryPlanner.plan(input(91, after: 10), memory: &topUp)
        XCTAssertEqual(plan.status, .topUp)
        XCTAssertEqual(plan.ceiling, 100)
        XCTAssertNil(topUp.chargerHold)
        topUp.activity = .none
        XCTAssertEqual(BatteryPlanner.plan(input(91, after: 20), memory: &topUp).ceiling, 95)

        var discharge = start { $0.activity = .discharge }
        plan = BatteryPlanner.plan(input(91, after: 10), memory: &discharge)
        XCTAssertEqual(plan.dischargeFloor, 80)
        XCTAssertEqual(plan.status, .discharging(to: 80))
        XCTAssertNil(discharge.chargerHold)
        discharge.activity = .none
        XCTAssertEqual(BatteryPlanner.plan(input(91, after: 20), memory: &discharge).ceiling, 95)

        var calibration = start {
            $0.activity = .calibration(phase: .chargeFull, startedAt: Self.start, holdUntil: nil)
        }
        plan = BatteryPlanner.plan(input(91, after: 10), memory: &calibration)
        XCTAssertEqual(plan.status, .calibrating(.chargeFull, paused: nil))
        XCTAssertNil(calibration.chargerHold)
        calibration.activity = .none
        XCTAssertEqual(BatteryPlanner.plan(input(91, after: 20), memory: &calibration).ceiling, 95)

        var hot = start { _ in }
        plan = BatteryPlanner.plan(input(91, temperature: 44, after: 10), memory: &hot)
        XCTAssertTrue(hot.isHot)
        XCTAssertNotEqual(plan.status, .onCharger(at: 91))
        XCTAssertNil(hot.chargerHold)
        // The end of heat asks for the start-charge step, which is what the ceiling of 100 here is.
        let cooled = BatteryPlanner.plan(input(91, temperature: 30, after: 20), memory: &hot)
        XCTAssertEqual(hot.chargerHold, 95)
        XCTAssertEqual(cooled.status, .waitingToCharge(to: 95))
    }

    // MARK: Off

    func testOffReturnsToTheUsersLimitAndSailing() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(83) { $0.limit = 80; $0.sailing = true }, memory: &memory)
        XCTAssertEqual(memory.chargerHold, 85)

        let off = BatteryPlanner.plan(input(83, current: -1_200, after: 10) { $0.runOnCharger = false; $0.limit = 80 }, memory: &memory)
        XCTAssertNil(memory.chargerHold)
        XCTAssertEqual(off.ceiling, 80)
        XCTAssertEqual(off.status, .comingDown(to: 80), "the Apple limit is below the battery again")
        XCTAssertTrue(off.isPlainLimit)

        var sailing = BatteryMemory()
        _ = BatteryPlanner.plan(input(83) { $0.limit = 90; $0.sailing = true; $0.sailingDrop = 10 }, memory: &sailing)
        let back = BatteryPlanner.plan(
            input(83, after: 10) { $0.runOnCharger = false; $0.limit = 90; $0.sailing = true; $0.sailingDrop = 10 },
            memory: &sailing
        )
        XCTAssertNil(sailing.chargerHold)
        XCTAssertEqual(back.status, .sailing(from: 90, to: 80), "Sailing judges the battery anew")
    }

    func testAMacWithNoLimitBackendHasNoHold() {
        let none = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [], hardware: BatteryHardware())
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(83, capabilities: none), memory: &memory)
        XCTAssertNil(memory.chargerHold)
        XCTAssertEqual(plan.ceiling, 100)
        XCTAssertNotEqual(plan.status, .onCharger(at: 83))
    }
}
