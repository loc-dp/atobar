import XCTest
import AtoCore
import SettingsKit
import SMCKit
@testable import RulesKit

final class BatteryPlannerTests: XCTestCase {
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
    private static let unsupported = BatteryCapabilities.resolve(
        hasBattery: true,
        appleLimits: [],
        hardware: BatteryHardware(canDischarge: true)
    )

    /// Plugged in, cool, lid open and not charging, unless told otherwise. `after` is in seconds.
    private func input(
        _ percent: Int?,
        charging: Bool = false,
        full: Bool = false,
        plugged: Bool = true,
        temperature: Double? = 30,
        lidClosed: Bool = false,
        capabilities: BatteryCapabilities = BatteryPlannerTests.apple,
        canUseHelper: Bool = true,
        adapterCut: Bool = false,
        current: Int? = nil,
        obc: OptimizedCharging? = nil,
        after: TimeInterval = 0,
        _ change: (inout BatteryPreferences) -> Void = { _ in }
    ) -> BatteryPlanInput {
        var settings = BatteryPreferences()
        settings.enabled = true
        change(&settings)
        return BatteryPlanInput(
            reading: BatteryReading(
                percent: percent,
                isCharging: charging,
                isFullyCharged: full,
                externalConnected: plugged,
                cableConnected: plugged,
                temperatureCelsius: temperature,
                isLidClosed: lidClosed,
                batteryCurrentMa: current
            ),
            settings: settings,
            capabilities: capabilities,
            canUseHelper: canUseHelper,
            isAdapterCut: adapterCut,
            now: Self.start.addingTimeInterval(after),
            optimizedCharging: obc
        )
    }

    private static let holding = OptimizedCharging(isEngaged: true, until: start.addingTimeInterval(36_000), canOverride: true)

    /// What the registry says while the battery runs the Mac.
    private static let delivering = -1_200

    private func disconnecting(_ settings: inout BatteryPreferences) {
        settings.disconnectWhenHot = true
    }

    private func sailing(_ limit: Int, _ drop: Int) -> (inout BatteryPreferences) -> Void {
        { $0.sailing = true; $0.limit = limit; $0.sailingDrop = drop }
    }

    // MARK: Limit

    func testPlainLimit() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(80), memory: &memory)
        XCTAssertEqual(plan.ceiling, 80)
        XCTAssertFalse(plan.isInhibited)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertFalse(plan.allowsLidClosed)
        XCTAssertFalse(plan.keepsAwake)
        XCTAssertTrue(plan.isPlainLimit)
        XCTAssertEqual(plan.status, .holding(at: 80))
        XCTAssertEqual(plan.recheckAfter, 10)
        XCTAssertEqual(plan.notices, [])
    }

    func testLimitIsOneThisMacCanApply() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(50, charging: true) { $0.limit = 60 }, memory: &memory).ceiling, 80)
        XCTAssertEqual(BatteryPlanner.plan(input(50, charging: true) { $0.limit = 88 }, memory: &memory).ceiling, 90)
        let direct = BatteryPlanner.plan(input(50, capabilities: Self.cap) { $0.limit = 61 }, memory: &memory)
        XCTAssertEqual(direct.ceiling, 61)
    }

    func testLimitStatusFollowsTheReading() {
        func status(_ percent: Int, charging: Bool) -> BatteryStatus {
            var memory = BatteryMemory()
            return BatteryPlanner.plan(input(percent, charging: charging, current: Self.delivering), memory: &memory).status
        }
        XCTAssertEqual(status(70, charging: true), .charging(to: 80))
        XCTAssertEqual(status(80, charging: true), .charging(to: 80))
        XCTAssertEqual(status(92, charging: false), .comingDown(to: 80), "macOS runs the Mac from the battery")
        XCTAssertEqual(status(81, charging: false), .holding(at: 81), "a point over is what macOS shows while it holds")
        XCTAssertEqual(status(76, charging: false), .holding(at: 76))
        XCTAssertEqual(status(75, charging: false), .waitingToCharge(to: 80))
    }

    /// Finding 1 of the hardware test: with the Apple limit at 85 and the battery at 100%, macOS ran the Mac
    /// from the battery (adapter 0 W) while the card said "Holding at 100%".
    func testAnAppleLimitBelowTheBatteryIsComingDownNotHolding() {
        func status(
            _ percent: Int, limit: Int = 85, capabilities: BatteryCapabilities = BatteryPlannerTests.apple,
            charging: Bool = false, plugged: Bool = true, adapterCut: Bool = false
        ) -> BatteryStatus {
            var memory = BatteryMemory()
            let plan = BatteryPlanner.plan(
                input(
                    percent, charging: charging, plugged: plugged, capabilities: capabilities, adapterCut: adapterCut,
                    current: Self.delivering
                ) {
                    $0.limit = limit
                },
                memory: &memory
            )
            return plan.status
        }
        XCTAssertEqual(status(100), .comingDown(to: 85))
        XCTAssertEqual(status(87), .comingDown(to: 85))
        XCTAssertEqual(status(86), .holding(at: 86))
        XCTAssertEqual(status(85), .holding(at: 85))
        XCTAssertEqual(status(100, limit: 100), .holding(at: 100), "a limit of 100 drains nothing")
        XCTAssertEqual(status(100, charging: true), .charging(to: 85))
        XCTAssertEqual(status(100, plugged: false), .unplugged)
        // A cap or an inhibit below the percentage only stops charging on a direct Mac.
        XCTAssertEqual(status(100, capabilities: Self.inhibit), .holding(at: 100))
        XCTAssertEqual(status(100, capabilities: Self.cap), .holding(at: 100))
    }

    /// Some Macs and versions of macOS only stop charging at the Apple limit. Without a battery that is measured
    /// delivering power nothing is claimed, so the card says what it said before.
    func testTheDrainIsClaimedOnlyWhileTheBatteryIsMeasuredDelivering() {
        func status(_ percent: Int, current: Int?) -> BatteryStatus {
            var memory = BatteryMemory()
            return BatteryPlanner.plan(input(percent, current: current) { $0.limit = 85 }, memory: &memory).status
        }
        XCTAssertEqual(status(95, current: Self.delivering), .comingDown(to: 85))
        XCTAssertEqual(status(95, current: -50), .comingDown(to: 85))
        XCTAssertEqual(status(95, current: nil), .holding(at: 95), "no measurement")
        XCTAssertEqual(status(95, current: 0), .holding(at: 95), "at rest")
        XCTAssertEqual(status(95, current: -20), .holding(at: 95), "noise")
        XCTAssertEqual(status(95, current: 400), .holding(at: 95), "the battery takes power")
        XCTAssertEqual(status(86, current: Self.delivering), .holding(at: 86), "a point over is what macOS shows while it holds")
        XCTAssertEqual(status(70, current: nil), .waitingToCharge(to: 85))
    }

    func testAnAppleLimitDrainIsNotClaimedWhileAtoBarCutsTheAdapter() {
        var memory = BatteryMemory()
        memory.activity = .discharge
        let plan = BatteryPlanner.plan(input(100, adapterCut: true) { $0.limit = 85 }, memory: &memory)
        XCTAssertEqual(plan.status, .discharging(to: 85))
        // A cut that AtoBar does not run as an activity (heat, Run on the charger) is not macOS's drain either.
        var other = BatteryMemory()
        let cut = BatteryPlanner.plan(input(100, adapterCut: true) { $0.limit = 85 }, memory: &other)
        if case .comingDown = cut.status { XCTFail("the adapter is cut by AtoBar: \(cut.status)") }
    }

    // MARK: Optimized Battery Charging

    func testOptimizedChargingHoldingTheBatteryBelowTheLimitIsSaid() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(70, obc: Self.holding), memory: &memory)
        XCTAssertEqual(plan.status, .heldByOptimizedCharging(until: Self.holding.until))
        XCTAssertEqual(plan.ceiling, 80, "only the status changes: the limit is the user's")
        XCTAssertTrue(plan.isPlainLimit)
        var noDeadline = BatteryMemory()
        let open = OptimizedCharging(isEngaged: true, until: nil, canOverride: false)
        XCTAssertEqual(
            BatteryPlanner.plan(input(70, obc: open), memory: &noDeadline).status,
            .heldByOptimizedCharging(until: nil)
        )
    }

    func testADeadlineThatHasPassedIsNotShown() {
        var memory = BatteryMemory()
        let late = OptimizedCharging(isEngaged: true, until: Self.start.addingTimeInterval(-60), canOverride: true)
        XCTAssertEqual(BatteryPlanner.plan(input(70, obc: late), memory: &memory).status, .heldByOptimizedCharging(until: nil))
    }

    func testOptimizedChargingIsNotSaidWhereNothingIsHeldBack() {
        func status(
            _ percent: Int, charging: Bool = false, plugged: Bool = true, adapterCut: Bool = false,
            obc: OptimizedCharging? = BatteryPlannerTests.holding, capabilities: BatteryCapabilities = BatteryPlannerTests.apple
        ) -> BatteryStatus {
            var memory = BatteryMemory()
            return BatteryPlanner.plan(
                input(percent, charging: charging, plugged: plugged, capabilities: capabilities, adapterCut: adapterCut, obc: obc),
                memory: &memory
            ).status
        }
        XCTAssertEqual(status(80), .holding(at: 80), "at the ceiling")
        XCTAssertEqual(status(95), .holding(at: 95), "above it nothing is held back")
        XCTAssertEqual(status(78), .holding(at: 78), "near the limit macOS holds on its own")
        XCTAssertEqual(status(70, charging: true), .charging(to: 80))
        XCTAssertEqual(status(70, plugged: false), .unplugged)
        XCTAssertEqual(status(70, obc: nil), .waitingToCharge(to: 80), "unknown is what it was")
        XCTAssertEqual(
            status(70, obc: OptimizedCharging(isEngaged: false, until: nil, canOverride: true)), .waitingToCharge(to: 80)
        )
        // Only macOS's own limit goes through PowerUI.
        XCTAssertEqual(status(70, capabilities: Self.inhibit), .waitingToCharge(to: 80))
        XCTAssertEqual(status(70, capabilities: Self.cap), .waitingToCharge(to: 80))
        // AtoBar's own cut is not macOS holding anything.
        if case .heldByOptimizedCharging = status(70, adapterCut: true) { XCTFail("the adapter is cut by AtoBar") }
    }

    func testOptimizedChargingHoldsBackTopUpAndTheChargingStepsOfACalibration() {
        var memory = BatteryMemory()
        memory.activity = .topUp
        XCTAssertEqual(
            BatteryPlanner.plan(input(80, obc: Self.holding), memory: &memory).status,
            .heldByOptimizedCharging(until: Self.holding.until),
            "the ceiling of a Top Up is 100"
        )
        for phase in [CalibrationPhase.chargeFull, .chargeAgain] {
            var calibrating = BatteryMemory()
            calibrating.activity = .calibration(phase: phase, startedAt: Self.start, holdUntil: nil)
            XCTAssertEqual(
                BatteryPlanner.plan(input(80, obc: Self.holding), memory: &calibrating).status,
                .heldByOptimizedCharging(until: Self.holding.until), "\(phase)"
            )
        }
        var hold = BatteryMemory()
        hold.activity = .calibration(phase: .hold, startedAt: Self.start, holdUntil: nil)
        XCTAssertEqual(
            BatteryPlanner.plan(input(100, obc: Self.holding), memory: &hold).status,
            .calibrating(.hold, paused: nil), "full, so nothing is held back"
        )
        var low = BatteryMemory()
        low.activity = .calibration(phase: .dischargeLow, startedAt: Self.start, holdUntil: nil)
        XCTAssertEqual(
            BatteryPlanner.plan(input(80, obc: Self.holding), memory: &low).status,
            .calibrating(.dischargeLow, paused: nil), "this step discharges"
        )
        var charging = BatteryMemory()
        charging.activity = .topUp
        XCTAssertEqual(BatteryPlanner.plan(input(80, charging: true, obc: Self.holding), memory: &charging).status, .topUp)
        var full = BatteryMemory()
        full.activity = .topUp
        XCTAssertNotEqual(
            BatteryPlanner.plan(input(100, obc: Self.holding), memory: &full).status,
            .heldByOptimizedCharging(until: Self.holding.until), "a full battery is not held back"
        )
    }

    func testOptimizedChargingDoesNotChangeWhatTheNextCheckDoes() {
        func plan(_ obc: OptimizedCharging?) -> BatteryPlan {
            var memory = BatteryMemory()
            return BatteryPlanner.plan(input(70, obc: obc) { $0.limit = 80 }, memory: &memory)
        }
        var held = plan(Self.holding)
        var plain = plan(nil)
        held.status = .unknown
        plain.status = .unknown
        XCTAssertEqual(held, plain)
    }

    func testInhibitHysteresis() {
        var memory = BatteryMemory()
        func isInhibited(_ percent: Int) -> Bool {
            BatteryPlanner.plan(input(percent, capabilities: Self.inhibit) { $0.limit = 60 }, memory: &memory).isInhibited
        }
        XCTAssertTrue(isInhibited(60))
        XCTAssertTrue(isInhibited(59))
        XCTAssertFalse(isInhibited(58))
        XCTAssertFalse(isInhibited(59))
        XCTAssertTrue(isInhibited(60))
    }

    func testLimitOf100NeverInhibits() {
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(100, capabilities: Self.inhibit) { $0.limit = 100 }, memory: &memory)
        XCTAssertEqual(plan.ceiling, 100)
        XCTAssertFalse(plan.isInhibited)
    }

    func testOnlyAnInhibitKeyInhibits() {
        for capabilities in [Self.apple, Self.cap] {
            var memory = BatteryMemory()
            XCTAssertFalse(BatteryPlanner.plan(input(90, capabilities: capabilities), memory: &memory).isInhibited)
        }
    }

    func testNoBackendPlansNothing() {
        var memory = BatteryMemory()
        memory.isHot = true
        memory.isInhibited = true
        let plan = BatteryPlanner.plan(
            input(70, charging: true, temperature: 44, capabilities: Self.unsupported, disconnecting),
            memory: &memory
        )
        XCTAssertEqual(plan.ceiling, 100)
        XCTAssertFalse(plan.isInhibited)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertFalse(plan.isPlainLimit)
        XCTAssertEqual(plan.status, .charging(to: 100))

        let unreadable = BatteryPlanner.plan(input(nil, capabilities: Self.unsupported), memory: &memory)
        XCTAssertEqual(unreadable.ceiling, 100)
        XCTAssertFalse(unreadable.isInhibited)
        XCTAssertFalse(unreadable.isPlainLimit)
    }

    // MARK: Unreadable and unplugged

    func testUnreadablePercentNeverCuts() {
        var memory = BatteryMemory()
        // It neither starts a cut…
        memory.isHot = true
        var plan = BatteryPlanner.plan(input(nil, temperature: 44, disconnecting), memory: &memory)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertNil(memory.heatCutStart)
        XCTAssertEqual(plan.ceiling, 80)
        XCTAssertEqual(plan.status, .unknown)
        // …nor keeps one, but the points already lost still count afterwards.
        _ = BatteryPlanner.plan(input(70, temperature: 44, disconnecting), memory: &memory)
        plan = BatteryPlanner.plan(input(nil, plugged: false, temperature: 44, adapterCut: true, disconnecting), memory: &memory)
        XCTAssertNil(plan.dischargeFloor)
        plan = BatteryPlanner.plan(input(66, temperature: 44, disconnecting), memory: &memory)
        XCTAssertEqual(plan.dischargeFloor, 60)
    }

    func testUnreadablePercentKeepsMemory() {
        var memory = BatteryMemory()
        memory.activity = .topUp
        memory.startCharge = Self.start
        let before = memory
        // A failed registry read reports no charger either.
        let plan = BatteryPlanner.plan(input(nil, plugged: false), memory: &memory)
        XCTAssertEqual(memory, before)
        XCTAssertFalse(plan.isPlainLimit)
        XCTAssertEqual(BatteryPlanner.plan(input(85, charging: true), memory: &memory).status, .topUp)
    }

    func testUnreadablePercentKeepsChargingInhibited() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(80, capabilities: Self.inhibit), memory: &memory)
        XCTAssertTrue(BatteryPlanner.plan(input(nil, capabilities: Self.inhibit), memory: &memory).isInhibited)
        memory = BatteryMemory()
        XCTAssertFalse(BatteryPlanner.plan(input(nil, capabilities: Self.inhibit), memory: &memory).isInhibited)
        memory.isHot = true
        XCTAssertTrue(BatteryPlanner.plan(input(nil, capabilities: Self.inhibit), memory: &memory).isInhibited)
    }

    func testUnplugClearsWhatNeedsACharger() {
        var memory = BatteryMemory()
        memory.isHot = true
        memory.heatCutStart = 70
        memory.heatCutUsed = true
        memory.heatCeiling = 60
        memory.holdsFullUntilUnplugged = true
        memory.startCharge = Self.start
        memory.idleSince = Self.start
        let plan = BatteryPlanner.plan(input(70, plugged: false, temperature: 44, disconnecting), memory: &memory)
        XCTAssertEqual(plan.status, .unplugged)
        XCTAssertEqual(plan.ceiling, 80)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertEqual(memory, BatteryMemory())
    }

    // MARK: Heat

    func testHeatTripsAt38AndClearsBelow36() {
        var memory = BatteryMemory()
        func isHot(at temperature: Double?) -> Bool {
            _ = BatteryPlanner.plan(input(80, temperature: temperature), memory: &memory)
            return memory.isHot
        }
        XCTAssertFalse(isHot(at: nil))
        XCTAssertFalse(isHot(at: 37.9))
        XCTAssertTrue(isHot(at: 38))
        XCTAssertTrue(isHot(at: 36))
        XCTAssertTrue(isHot(at: nil))
        XCTAssertFalse(isHot(at: 35.9))
        XCTAssertFalse(isHot(at: 37.9))
    }

    func testHeatUsesTheUsersThresholdAndSwitch() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(80, temperature: 41.9) { $0.heatThresholdCelsius = 42 }, memory: &memory)
        XCTAssertFalse(memory.isHot)
        _ = BatteryPlanner.plan(input(80, temperature: 42) { $0.heatThresholdCelsius = 42 }, memory: &memory)
        XCTAssertTrue(memory.isHot)
        let off = BatteryPlanner.plan(input(80, temperature: 42) { $0.heatProtection = false }, memory: &memory)
        XCTAssertFalse(memory.isHot)
        XCTAssertEqual(off.status, .holding(at: 80))
    }

    func testHeatAboveEightyMovesTheLimit() {
        var memory = BatteryMemory()
        let hot = BatteryPlanner.plan(input(80, charging: true, temperature: 40) { $0.limit = 95 }, memory: &memory)
        XCTAssertEqual(hot.ceiling, 80)
        XCTAssertFalse(hot.isPlainLimit)
        XCTAssertNil(hot.dischargeFloor)
        let cool = BatteryPlanner.plan(input(80, temperature: 35) { $0.limit = 95 }, memory: &memory)
        XCTAssertEqual(cool.ceiling, 100, "the end of heat starts the charge again")
        XCTAssertEqual(cool.status, .waitingToCharge(to: 95))
    }

    func testHeatBelowEightyCannotPause() {
        for charging in [true, false] {
            var memory = BatteryMemory()
            let plan = BatteryPlanner.plan(input(79, charging: charging, temperature: 40) { $0.limit = 90 }, memory: &memory)
            XCTAssertEqual(plan.ceiling, 90)
            XCTAssertNil(plan.dischargeFloor)
            XCTAssertEqual(plan.status, .hotCannotPause)
            XCTAssertFalse(plan.isPlainLimit)
        }
    }

    func testHeatStatusNeedsProof() {
        for capabilities in [Self.apple, Self.inhibit, Self.cap] {
            var memory = BatteryMemory()
            let asked = BatteryPlanner.plan(
                input(85, charging: true, temperature: 40, capabilities: capabilities) { $0.limit = 90 },
                memory: &memory
            )
            XCTAssertEqual(asked.status, .hotStopping)
            let stopped = BatteryPlanner.plan(
                input(85, temperature: 40, capabilities: capabilities) { $0.limit = 90 },
                memory: &memory
            )
            XCTAssertEqual(stopped.status, .hotChargingStopped)
        }
    }

    func testHeatOnDirectMacs() {
        var memory = BatteryMemory()
        let inhibited = BatteryPlanner.plan(input(40, charging: true, temperature: 40, capabilities: Self.inhibit), memory: &memory)
        XCTAssertTrue(inhibited.isInhibited)
        XCTAssertEqual(inhibited.ceiling, 80)
        XCTAssertNil(inhibited.dischargeFloor)
        let cool = BatteryPlanner.plan(input(40, temperature: 35, capabilities: Self.inhibit), memory: &memory)
        XCTAssertFalse(cool.isInhibited)

        func capped(_ percent: Int) -> BatteryPlan {
            var memory = BatteryMemory()
            return BatteryPlanner.plan(
                input(percent, charging: true, temperature: 40, capabilities: Self.cap),
                memory: &memory
            )
        }
        XCTAssertEqual(capped(40).ceiling, 40)
        XCTAssertFalse(capped(40).isInhibited)
        XCTAssertEqual(capped(92).ceiling, 80, "heat never raises the user's limit")
        XCTAssertEqual(capped(19).ceiling, 20)
        XCTAssertEqual(capped(19).status, .hotCannotPause, "a cap of 20 does not stop a charge at 19")
    }

    func testHeatCapDoesNotClimbWithTheBattery() {
        var memory = BatteryMemory()
        func check(_ percent: Int?, _ temperature: Double = 40, charging: Bool = true, limit: Int = 80) -> BatteryPlan {
            BatteryPlanner.plan(
                input(percent, charging: charging, temperature: temperature, capabilities: Self.cap) { $0.limit = limit },
                memory: &memory
            )
        }
        for percent in [50, 51, 52, 53] {
            let plan = check(percent)
            XCTAssertEqual(plan.ceiling, 50)
            XCTAssertEqual(plan.status, .hotStopping)
        }
        XCTAssertEqual(check(48).ceiling, 50)
        XCTAssertEqual(check(48).status, .hotCannotPause, "nothing stops this charge before 50")
        XCTAssertEqual(check(50, limit: 45).ceiling, 45)
        XCTAssertEqual(check(50, limit: 80).ceiling, 45, "only ever lowered while hot")
        XCTAssertEqual(check(50, 35).ceiling, 80)
        XCTAssertNil(memory.heatCeiling)
        XCTAssertEqual(check(55).ceiling, 55)
    }

    func testUnreadablePercentKeepsTheHeatCeiling() {
        for (capabilities, expected) in [(Self.apple, 80), (Self.cap, 85)] {
            var memory = BatteryMemory()
            func ceiling(_ percent: Int?, protects: Bool = true) -> Int {
                BatteryPlanner.plan(input(percent, temperature: 40, capabilities: capabilities) {
                    $0.limit = 95
                    $0.heatProtection = protects
                }, memory: &memory).ceiling
            }
            XCTAssertEqual(ceiling(85), expected)
            XCTAssertEqual(ceiling(nil), expected)
            XCTAssertEqual(ceiling(nil, protects: false), 95)
        }
        // Below 80% heat had not lowered anything.
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(85, temperature: 40) { $0.limit = 95 }, memory: &memory)
        _ = BatteryPlanner.plan(input(79, temperature: 40) { $0.limit = 95 }, memory: &memory)
        XCTAssertEqual(BatteryPlanner.plan(input(nil, temperature: 40) { $0.limit = 95 }, memory: &memory).ceiling, 95)
    }

    func testHeatOnDirectMacsWithoutTheHelperClaimsNothing() {
        for charging in [true, false] {
            var memory = BatteryMemory()
            let plan = BatteryPlanner.plan(
                input(50, charging: charging, temperature: 40, capabilities: Self.inhibit, canUseHelper: false),
                memory: &memory
            )
            XCTAssertEqual(plan.status, .hotCannotPause)
        }
    }

    func testHeatCutStopsAfterTenPoints() {
        var memory = BatteryMemory()
        func check(_ percent: Int, _ temperature: Double, cut: Bool) -> BatteryPlan {
            BatteryPlanner.plan(input(percent, temperature: temperature, adapterCut: cut, disconnecting), memory: &memory)
        }
        let first = check(70, 40, cut: false)
        XCTAssertEqual(first.dischargeFloor, 60)
        XCTAssertEqual(first.ceiling, 80)
        XCTAssertFalse(first.isPlainLimit)
        XCTAssertEqual(first.status, .hotStopping, "not confirmed yet")
        let running = check(61, 40, cut: true)
        XCTAssertEqual(running.dischargeFloor, 60)
        XCTAssertEqual(running.status, .hotPowerOff(to: 60))
        let ended = check(60, 40, cut: true)
        XCTAssertNil(ended.dischargeFloor)
        XCTAssertEqual(ended.status, .hotCannotPause)
        XCTAssertNil(check(65, 40, cut: false).dischargeFloor, "no second cut while still hot")
        XCTAssertNil(check(65, 35, cut: false).dischargeFloor)
        XCTAssertEqual(check(65, 40, cut: false).dischargeFloor, 55)
    }

    func testHeatCutNeverBelowThirty() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(35, temperature: 40, disconnecting), memory: &memory).dischargeFloor, 30)
        XCTAssertNil(BatteryPlanner.plan(input(30, temperature: 40, disconnecting), memory: &memory).dischargeFloor)
        memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(30, temperature: 40, disconnecting), memory: &memory)
        XCTAssertNil(plan.dischargeFloor)
        XCTAssertEqual(plan.status, .hotCannotPause)
        XCTAssertFalse(memory.heatCutUsed, "no cut ran, so none was used up")
        XCTAssertEqual(BatteryPlanner.plan(input(38, temperature: 40, disconnecting), memory: &memory).dischargeFloor, 30)
    }

    func testHeatCutNeedsPermissionHelperAndHardware() {
        func floor(_ input: BatteryPlanInput) -> Int? {
            var memory = BatteryMemory()
            return BatteryPlanner.plan(input, memory: &memory).dischargeFloor
        }
        XCTAssertEqual(floor(input(79, temperature: 40, disconnecting)), 69)
        XCTAssertNil(floor(input(79, temperature: 40)))
        XCTAssertNil(floor(input(80, temperature: 40, disconnecting)), "the limit can stop this one")
        XCTAssertNil(floor(input(79, temperature: 40, canUseHelper: false, disconnecting)))
        let noAdapterKey = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [80, 100], hardware: BatteryHardware())
        XCTAssertNil(floor(input(79, temperature: 40, capabilities: noAdapterKey, disconnecting)))
    }

    func testClosedLidPausesTheHeatCut() {
        var memory = BatteryMemory()
        let open = BatteryPlanner.plan(input(70, temperature: 40, disconnecting), memory: &memory)
        XCTAssertFalse(open.allowsLidClosed)
        let closed = BatteryPlanner.plan(input(68, temperature: 40, lidClosed: true, disconnecting), memory: &memory)
        XCTAssertNil(closed.dischargeFloor)
        XCTAssertEqual(closed.status, .hotCannotPause)
        let allowed = BatteryPlanner.plan(input(68, temperature: 40, lidClosed: true) {
            $0.disconnectWhenHot = true
            $0.allowLidClosed = true
        }, memory: &memory)
        XCTAssertEqual(allowed.dischargeFloor, 60, "the ten points count from where the cut began")
        XCTAssertTrue(allowed.allowsLidClosed)
    }

    func testHeatCutDoesNotBeginWithoutATemperature() {
        var memory = BatteryMemory()
        memory.isHot = true
        XCTAssertNil(BatteryPlanner.plan(input(70, temperature: nil, disconnecting), memory: &memory).dischargeFloor)
        XCTAssertEqual(BatteryPlanner.plan(input(70, temperature: 40, disconnecting), memory: &memory).dischargeFloor, 60)
        let running = input(68, temperature: nil, adapterCut: true, disconnecting)
        XCTAssertEqual(BatteryPlanner.plan(running, memory: &memory).dischargeFloor, 60)
    }

    // MARK: Top Up

    func testTopUpEndsWhenFull() {
        for full in [false, true] {
            var memory = BatteryMemory()
            memory.activity = .topUp
            let running = BatteryPlanner.plan(input(99, charging: true), memory: &memory)
            XCTAssertEqual(running.ceiling, 100)
            XCTAssertEqual(running.status, .topUp)
            XCTAssertFalse(running.isPlainLimit)
            // Either macOS says so at 99%, or the percentage does.
            let done = BatteryPlanner.plan(input(full ? 99 : 100, full: full), memory: &memory)
            XCTAssertEqual(memory.activity, .none)
            XCTAssertTrue(memory.holdsFullUntilUnplugged)
            XCTAssertEqual(done.ceiling, 80)
            XCTAssertEqual(done.status, .fullUntilUnplugged)
        }
    }

    func testTopUpEndsOnUnplug() {
        var memory = BatteryMemory()
        memory.activity = .topUp
        let plan = BatteryPlanner.plan(input(90, plugged: false), memory: &memory)
        XCTAssertEqual(memory.activity, .none)
        XCTAssertFalse(memory.holdsFullUntilUnplugged)
        XCTAssertEqual(plan.ceiling, 80)
        XCTAssertEqual(plan.status, .unplugged)
    }

    func testTopUpLiftsTheInhibit() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(80, capabilities: Self.inhibit), memory: &memory)
        memory.activity = .topUp
        let plan = BatteryPlanner.plan(input(80, capabilities: Self.inhibit), memory: &memory)
        XCTAssertFalse(plan.isInhibited)
        XCTAssertEqual(plan.ceiling, 100)
    }

    func testHeatInterruptsTopUpAndKeepsIt() {
        var memory = BatteryMemory()
        memory.activity = .topUp
        let hot = BatteryPlanner.plan(input(90, charging: true, temperature: 40), memory: &memory)
        XCTAssertEqual(hot.ceiling, 80)
        XCTAssertEqual(hot.status, .hotStopping)
        let cool = BatteryPlanner.plan(input(90, temperature: 35), memory: &memory)
        XCTAssertEqual(cool.ceiling, 100)
        XCTAssertEqual(cool.status, .topUp)
    }

    func testFullStaysFullWithAutomaticDischarge() {
        for (limit, sails) in [(90, true), (90, false), (100, true), (100, false)] {
            let settings: (inout BatteryPreferences) -> Void = {
                $0.automaticDischarge = true
                $0.sailing = sails
                $0.limit = limit
            }
            var memory = BatteryMemory()
            memory.activity = .topUp
            for (percent, seconds) in [(100, 0.0), (100, 10), (99, 3_600), (95, 7_200)] {
                let plan = BatteryPlanner.plan(input(percent, after: seconds, settings), memory: &memory)
                XCTAssertNil(plan.dischargeFloor)
                XCTAssertEqual(plan.ceiling, limit, "Sailing's lower bound waits too")
                XCTAssertEqual(plan.status, .fullUntilUnplugged)
                XCTAssertTrue(memory.holdsFullUntilUnplugged)
            }
            let lower = BatteryPlanner.plan(input(94, current: Self.delivering, after: 7_210, settings), memory: &memory)
            XCTAssertEqual(lower.ceiling, limit)
            // Below 95 the hold ends. An Apple limit under the battery then takes it down, which macOS does itself.
            XCTAssertEqual(lower.status, limit < 100 ? .comingDown(to: limit) : .holding(at: 94), "limit \(limit)")
            _ = BatteryPlanner.plan(input(98, plugged: false, settings), memory: &memory)
            XCTAssertFalse(memory.holdsFullUntilUnplugged)
        }
    }

    func testFullIsClaimedOnlyWhileItIsTrue() {
        func status(_ percent: Int, charging: Bool = false) -> BatteryStatus {
            var memory = BatteryMemory()
            memory.holdsFullUntilUnplugged = true
            return BatteryPlanner.plan(input(percent, charging: charging, current: Self.delivering), memory: &memory).status
        }
        XCTAssertEqual(status(95), .fullUntilUnplugged)
        XCTAssertEqual(status(94), .comingDown(to: 80))
        XCTAssertEqual(status(94, charging: true), .charging(to: 80))
        XCTAssertEqual(status(81), .holding(at: 81))
        XCTAssertEqual(status(80), .holding(at: 80))
    }

    /// macOS may call a battery full that it holds at its own limit.
    func testFullyChargedAtTheLimitDoesNotEndTopUp() {
        for (percent, limit) in [(80, 80), (95, 80), (95, 95)] {
            var memory = BatteryMemory()
            memory.activity = .topUp
            let plan = BatteryPlanner.plan(input(percent, full: true) { $0.limit = limit }, memory: &memory)
            XCTAssertEqual(memory.activity, .topUp)
            XCTAssertEqual(plan.ceiling, 100)
            XCTAssertEqual(plan.status, .topUp)
        }
        var memory = BatteryMemory()
        memory.activity = .topUp
        _ = BatteryPlanner.plan(input(96, full: true), memory: &memory)
        XCTAssertEqual(memory.activity, .none)
    }

    // MARK: Sailing

    func testSailingUnavailableAtEightyWithAppleLimit() {
        var settings = BatteryPreferences()
        settings.sailing = true
        XCTAssertNil(BatteryPlanner.sailingLowerBound(settings, Self.apple))
        XCTAssertNil(BatteryPlanner.sailingLowerBound(settings, Self.unsupported))
        var memory = BatteryMemory()
        let plan = BatteryPlanner.plan(input(80, sailing(80, 10)), memory: &memory)
        XCTAssertEqual(plan.status, .holding(at: 80))
        XCTAssertTrue(plan.isPlainLimit)
    }

    func testSailingLowerBoundIsAListedValue() {
        func bound(_ limit: Int, _ drop: Int, _ capabilities: BatteryCapabilities = BatteryPlannerTests.apple) -> Int? {
            var settings = BatteryPreferences()
            sailing(limit, drop)(&settings)
            return BatteryPlanner.sailingLowerBound(settings, capabilities)
        }
        XCTAssertEqual(bound(95, 10), 85)
        XCTAssertEqual(bound(85, 30), 80)
        XCTAssertEqual(bound(100, 7), 95)
        XCTAssertEqual(bound(70, 10, Self.inhibit), 60)
        XCTAssertEqual(bound(30, 30, Self.cap), 20)
        XCTAssertNil(bound(20, 5, Self.cap))
    }

    func testSailingCycle() {
        var memory = BatteryMemory()
        func check(_ percent: Int, charging: Bool = false, after: TimeInterval) -> BatteryPlan {
            BatteryPlanner.plan(input(percent, charging: charging, after: after, sailing(90, 10)), memory: &memory)
        }
        for (percent, seconds) in [(90, 0.0), (85, 10), (81, 20)] {
            let held = check(percent, after: seconds)
            XCTAssertEqual(held.ceiling, 80)
            XCTAssertEqual(held.status, .sailing(from: 90, to: 80))
            XCTAssertFalse(held.isPlainLimit)
        }
        let turn = check(80, after: 30)
        XCTAssertEqual(turn.ceiling, 100)
        XCTAssertEqual(turn.status, .waitingToCharge(to: 90))
        XCTAssertEqual(turn.recheckAfter, 2)
        let charging = check(85, charging: true, after: 40)
        XCTAssertEqual(charging.ceiling, 90)
        XCTAssertEqual(charging.status, .charging(to: 90))
        let stopping = check(90, charging: true, after: 50)
        XCTAssertEqual(stopping.ceiling, 80)
        XCTAssertEqual(stopping.status, .charging(to: 90), "still charging, so not holding yet")
        XCTAssertEqual(check(90, after: 60).status, .sailing(from: 90, to: 80))
    }

    func testSailingOnDirectMacs() {
        var memory = BatteryMemory()
        func check(_ percent: Int) -> BatteryPlan {
            BatteryPlanner.plan(input(percent, capabilities: Self.inhibit, sailing(70, 10)), memory: &memory)
        }
        XCTAssertTrue(check(70).isInhibited)
        XCTAssertTrue(check(61).isInhibited, "two points below the limit is not enough here")
        let turn = check(60)
        XCTAssertFalse(turn.isInhibited)
        XCTAssertEqual(turn.ceiling, 70, "the 100% step is for the Apple limit only")
        XCTAssertEqual(turn.recheckAfter, 10)
        XCTAssertFalse(check(69).isInhibited)
        XCTAssertTrue(check(70).isInhibited)

        memory = BatteryMemory()
        let capped = BatteryPlanner.plan(input(65, capabilities: Self.cap, sailing(70, 10)), memory: &memory)
        XCTAssertEqual(capped.ceiling, 60)
        XCTAssertFalse(capped.isInhibited)
    }

    func testSailingAfterLaunchBetweenBoundsHolds() {
        var memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(85, sailing(90, 10)), memory: &memory).status, .sailing(from: 90, to: 80))
        memory = BatteryMemory()
        XCTAssertEqual(BatteryPlanner.plan(input(80, sailing(90, 10)), memory: &memory).ceiling, 100)
    }

    func testUnreadablePercentKeepsSailingsInhibit() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(65, capabilities: Self.inhibit, sailing(70, 10)), memory: &memory)
        XCTAssertTrue(BatteryPlanner.plan(input(nil, capabilities: Self.inhibit, sailing(70, 10)), memory: &memory).isInhibited)
    }

    func testSailingHoldsAfterTopUpWentPastTheLimit() {
        var memory = BatteryMemory()
        // On its way up from the lower bound when Top Up takes over.
        _ = BatteryPlanner.plan(input(80, charging: true, sailing(90, 10)), memory: &memory)
        memory.activity = .topUp
        _ = BatteryPlanner.plan(input(100, full: true, sailing(90, 10)), memory: &memory)
        _ = BatteryPlanner.plan(input(95, plugged: false, sailing(90, 10)), memory: &memory)
        let back = BatteryPlanner.plan(input(85, sailing(90, 10)), memory: &memory)
        XCTAssertEqual(back.status, .sailing(from: 90, to: 80))
    }

    func testSwitchingSailingOffGoesBackToTheLimit() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(85, sailing(90, 10)), memory: &memory)
        let plan = BatteryPlanner.plan(input(85, charging: true) { $0.limit = 90 }, memory: &memory)
        XCTAssertEqual(plan.ceiling, 90)
        XCTAssertTrue(plan.isPlainLimit)
        XCTAssertNil(memory.isSailingDown)
    }

    func testFailedStartAtTheLowerBoundDoesNotLoop() {
        var memory = BatteryMemory()
        var ceilings: [Int] = []
        for seconds in stride(from: 0.0, through: 300, by: 30) {
            ceilings.append(BatteryPlanner.plan(input(80, after: seconds, sailing(90, 10)), memory: &memory).ceiling)
        }
        XCTAssertEqual(ceilings, [100, 100] + Array(repeating: 90, count: 9))
    }

    // MARK: Start-charge step

    func testStartChargeEndsWhenCharging() {
        var memory = BatteryMemory()
        memory.wantsStartCharge = true
        let step = BatteryPlanner.plan(input(82) { $0.limit = 90 }, memory: &memory)
        XCTAssertEqual(step.ceiling, 100)
        XCTAssertEqual(step.recheckAfter, 2)
        XCTAssertFalse(step.isPlainLimit)
        XCTAssertFalse(memory.wantsStartCharge)
        XCTAssertEqual(memory.startCharge, Self.start)
        let charging = BatteryPlanner.plan(input(82, charging: true, after: 2) { $0.limit = 90 }, memory: &memory)
        XCTAssertEqual(charging.ceiling, 90)
        XCTAssertEqual(charging.recheckAfter, 10)
        XCTAssertTrue(charging.isPlainLimit)
        XCTAssertNil(memory.startCharge)
    }

    func testStartChargeEndsAtTheCeiling() {
        var memory = BatteryMemory()
        memory.wantsStartCharge = true
        _ = BatteryPlanner.plan(input(79), memory: &memory)
        XCTAssertEqual(BatteryPlanner.plan(input(80, after: 2), memory: &memory).ceiling, 80)
        XCTAssertNil(memory.startCharge)
    }

    func testStartChargeGivesUpAfter60Seconds() {
        var memory = BatteryMemory()
        memory.wantsStartCharge = true
        func ceiling(after: TimeInterval) -> Int {
            BatteryPlanner.plan(input(70, after: after), memory: &memory).ceiling
        }
        XCTAssertEqual(ceiling(after: 0), 100)
        XCTAssertEqual(ceiling(after: 59), 100)
        XCTAssertEqual(ceiling(after: 60), 80)
        XCTAssertEqual(ceiling(after: 70), 80)
    }

    func testRequestDuringAStartChargeIsAbsorbed() {
        for raisedAt in [30.0, 60] {
            var memory = BatteryMemory()
            memory.wantsStartCharge = true
            _ = BatteryPlanner.plan(input(70), memory: &memory)
            memory.wantsStartCharge = raisedAt == 30
            _ = BatteryPlanner.plan(input(70, after: 30), memory: &memory)
            memory.wantsStartCharge = raisedAt == 60
            for seconds in [60.0, 70, 80] {
                XCTAssertEqual(BatteryPlanner.plan(input(70, after: seconds), memory: &memory).ceiling, 80)
            }
        }
    }

    func testStartChargeWaitsForTheAdapter() {
        var memory = BatteryMemory()
        memory.wantsStartCharge = true
        let cut = BatteryPlanner.plan(input(70, adapterCut: true), memory: &memory)
        XCTAssertEqual(cut.ceiling, 80)
        XCTAssertNil(memory.startCharge)
        XCTAssertTrue(memory.wantsStartCharge)
        XCTAssertEqual(BatteryPlanner.plan(input(70, after: 10), memory: &memory).ceiling, 100)
        XCTAssertEqual(memory.startCharge, Self.start.addingTimeInterval(10))
    }

    func testStartChargeEndsWhenTheClockMovesBack() {
        var memory = BatteryMemory()
        memory.wantsStartCharge = true
        _ = BatteryPlanner.plan(input(70), memory: &memory)
        XCTAssertEqual(BatteryPlanner.plan(input(70, after: -3_600), memory: &memory).ceiling, 80)
    }

    func testStartChargeIsNotNeeded() {
        for (percent, charging, limit) in [(70, true, 80), (80, false, 80), (70, false, 100)] {
            var memory = BatteryMemory()
            memory.wantsStartCharge = true
            let plan = BatteryPlanner.plan(input(percent, charging: charging) { $0.limit = limit }, memory: &memory)
            XCTAssertEqual(plan.ceiling, limit)
            XCTAssertNil(memory.startCharge)
            XCTAssertFalse(memory.wantsStartCharge)
        }
    }

    func testIdleBelowTheLimitStartsOnceIn30Minutes() {
        var memory = BatteryMemory()
        func ceiling(_ percent: Int = 75, after: TimeInterval) -> Int {
            BatteryPlanner.plan(input(percent, after: after), memory: &memory).ceiling
        }
        XCTAssertEqual(ceiling(after: 0), 80)
        XCTAssertEqual(ceiling(after: 119), 80)
        XCTAssertEqual(ceiling(after: 120), 100)
        XCTAssertEqual(ceiling(after: 180), 80)
        XCTAssertEqual(ceiling(after: 400), 80)
        XCTAssertEqual(ceiling(after: 120 + 1_799), 80)
        XCTAssertEqual(ceiling(after: 120 + 1_800), 100)

        memory = BatteryMemory()
        XCTAssertEqual(ceiling(76, after: 0), 80)
        XCTAssertEqual(ceiling(76, after: 600), 80, "four points below is a normal hold")
    }

    func testNotChargingWhileCutIsNotIdle() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(70, adapterCut: true), memory: &memory)
        XCTAssertNil(memory.idleSince)
    }

    func testNoStartChargeWhileHot() {
        var memory = BatteryMemory()
        memory.wantsStartCharge = true
        _ = BatteryPlanner.plan(input(85) { $0.limit = 95 }, memory: &memory)
        XCTAssertNotNil(memory.startCharge)
        for seconds in [2.0, 200, 4_000] {
            let hot = BatteryPlanner.plan(input(85, temperature: 40, after: seconds) { $0.limit = 95 }, memory: &memory)
            XCTAssertEqual(hot.ceiling, 80)
            XCTAssertEqual(hot.recheckAfter, 10)
            XCTAssertNil(memory.startCharge)
        }
        let cool = BatteryPlanner.plan(input(85, temperature: 35, after: 4_010) { $0.limit = 95 }, memory: &memory)
        XCTAssertEqual(cool.ceiling, 100)
    }

    func testEndOfHeatKeepsSailingsHold() {
        var memory = BatteryMemory()
        _ = BatteryPlanner.plan(input(90, temperature: 40, sailing(95, 10)), memory: &memory)
        let cool = BatteryPlanner.plan(input(90, temperature: 35, sailing(95, 10)), memory: &memory)
        XCTAssertEqual(cool.ceiling, 85)
        XCTAssertEqual(cool.status, .sailing(from: 95, to: 85))
        XCTAssertFalse(memory.wantsStartCharge)
    }

    func testNotPlainWhileTheAdapterIsStillCut() {
        var memory = BatteryMemory()
        XCTAssertFalse(BatteryPlanner.plan(input(80, adapterCut: true), memory: &memory).isPlainLimit)
    }
}
