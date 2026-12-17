@testable import AtoCore
@testable import MenuUI
@testable import RulesKit
import AtoDemo
import SettingsKit
import SMCKit
import SwiftUI
import XCTest

final class ChargingCardLogicTests: XCTestCase {
    private static let limits = [80, 85, 90, 95, 100]
    private static let hardware = BatteryHardware(canDischarge: true, hasLED: true)
    private static let apple = BatteryCapabilities.resolve(hasBattery: true, appleLimits: limits, hardware: hardware)
    private static let direct = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [], hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true, hasLED: true)
    )
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Control is on at a limit of 80, the battery is at 88% and nothing is in the way.
    private func state(_ change: (inout BatteryControlState) -> Void = { _ in }) -> BatteryControlState {
        var state = BatteryControlState()
        state.availability = .on
        state.capabilities = Self.apple
        state.helper = .current
        state.hasReading = true
        state.percent = 88
        state.limitChoices = Self.limits
        state.status = .holding(at: 88)
        state.isLimitConfirmed = true
        change(&state)
        return state
    }

    private func headline(_ status: BatteryStatus, _ change: (inout BatteryControlState) -> Void = { _ in }) -> String? {
        ChargingCardLogic.headline(state { $0.status = status; change(&$0) })
    }

    private func detail(_ status: BatteryStatus, _ change: (inout BatteryControlState) -> Void = { _ in }) -> String? {
        ChargingCardLogic.detail(state { $0.status = status; change(&$0) })
    }

    private func button(_ action: ChargingAction, _ state: BatteryControlState) throws -> ChargingButton {
        try XCTUnwrap(ChargingCardLogic.buttons(state).first { $0.action == action }, "\(action)")
    }

    private func calibration(_ phase: CalibrationPhase) -> BatteryActivity {
        .calibration(phase: phase, startedAt: start, holdUntil: nil)
    }

    // MARK: Off, unsupported, untested

    func testOffOffersOnlyEnable() {
        let off = state { $0.availability = .off }
        XCTAssertEqual(ChargingCardLogic.headline(off), "Off")
        XCTAssertEqual(ChargingCardLogic.detail(off), "Limit charging to protect the battery")
        XCTAssertEqual(ChargingCardLogic.buttons(off).map(\.action), [.enable])
        XCTAssertNil(ChargingCardLogic.light(off))
    }

    func testUnsupportedSaysSoAndOffersNothing() {
        let none = state { $0.availability = .unsupported }
        XCTAssertNil(ChargingCardLogic.headline(none))
        XCTAssertEqual(ChargingCardLogic.detail(none), "This Mac does not offer a charge limit.")
        XCTAssertEqual(ChargingCardLogic.buttons(none), [])
        XCTAssertNil(ChargingCardLogic.light(none))
    }

    func testCheckingSaysNothing() {
        let checking = BatteryControlState()
        XCTAssertNil(ChargingCardLogic.headline(checking))
        XCTAssertNil(ChargingCardLogic.detail(checking))
        XCTAssertEqual(ChargingCardLogic.buttons(checking), [])
    }

    // MARK: Headlines

    func testHeadlines() {
        XCTAssertEqual(headline(.holding(at: 80)), "Holding at 80%")
        XCTAssertEqual(headline(.charging(to: 80)) { $0.percent = 64 }, "Charging to 80%")
        XCTAssertEqual(headline(.waitingToCharge(to: 80)), "Waiting to charge to 80%")
        XCTAssertEqual(headline(.sailing(from: 90, to: 80)), "Sailing 80–90%")
        XCTAssertEqual(headline(.topUp) { $0.activity = .topUp }, "Topping up")
        XCTAssertEqual(headline(.fullUntilUnplugged), "Full until you unplug")
        XCTAssertEqual(headline(.unplugged), "Not plugged in")
        XCTAssertEqual(headline(.unknown) { $0.percent = nil }, "Battery not readable")
        XCTAssertEqual(headline(.calibrating(.hold, paused: nil)) { $0.activity = self.calibration(.hold) }, "Calibrating")
    }

    func testTheCardSaysWhenOptimizedBatteryChargingHoldsTheBattery() {
        // 07:00 today, whatever the system's own clock setting is.
        let until = Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_800_000_000))!
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: until)) { $0.percent = 70 },
            "macOS Optimized Battery Charging holds the battery until 07:00",
            "in AtoBar's own time format, 24-hour by default"
        )
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: until)) { $0.percent = 70; $0.usesTwelveHourClock = true },
            "macOS Optimized Battery Charging holds the battery until 7:00 AM"
        )
        let evening = Calendar.current.date(bySettingHour: 19, minute: 5, second: 0, of: until)!
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: evening)) { $0.percent = 70; $0.usesTwelveHourClock = true },
            "macOS Optimized Battery Charging holds the battery until 7:05 PM"
        )
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: nil)) { $0.percent = 70 },
            "macOS Optimized Battery Charging holds the battery", "without a deadline there is no \"until\""
        )
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: nil)) { $0.percent = 70; $0.isLimitConfirmed = false },
            "Checking the limit…", "no claim before the limit is confirmed"
        )
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: nil)) { $0.percent = 70; $0.isAdapterPaused = true },
            "Switching the charger back on…"
        )
        // Top Up started: macOS holds, and the card says so rather than "Starting Top Up…".
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: nil)) { $0.percent = 70; $0.activity = .topUp },
            "macOS Optimized Battery Charging holds the battery"
        )
        XCTAssertEqual(
            headline(.heldByOptimizedCharging(until: nil)) { $0.percent = 70; $0.activity = self.calibration(.chargeFull) },
            "macOS Optimized Battery Charging holds the battery"
        )
    }

    func testTheCardOffersToTurnOffOptimizedChargingOnlyWhileItHolds() {
        let held = BatteryStatus.heldByOptimizedCharging(until: nil)
        func offer(_ status: BatteryStatus, enabled: Bool? = true, _ change: (inout BatteryControlState) -> Void = { _ in }) -> ChargingButton? {
            ChargingCardLogic.turnOffOptimizedCharging(state { $0.status = status; $0.optimizedChargingEnabled = enabled; change(&$0) })
        }
        let button = offer(held)
        XCTAssertEqual(button?.action, .turnOffOptimizedCharging)
        XCTAssertEqual(button?.title, "Turn Off Optimized Charging")
        XCTAssertEqual(button?.isEnabled, true)
        XCTAssertNotNil(offer(held) { $0.activity = .topUp }, "also while a Top Up waits")
        XCTAssertNil(offer(.holding(at: 80)))
        XCTAssertNil(offer(.waitingToCharge(to: 80)))
        XCTAssertNil(offer(.topUp))
        XCTAssertNil(offer(held, enabled: nil), "no calls on this macOS")
        XCTAssertNil(offer(held, enabled: false), "already off")
        XCTAssertNil(offer(held) { $0.availability = .off })
        XCTAssertNil(offer(held) { $0.isLimitConfirmed = false }, "the card claims nothing yet")
    }

    func testTheOptimizedChargingButtonDoesOnlyWhatItSays() {
        var calls: [String] = []
        let actions = ChargingCardActions(
            enable: {}, topUp: { calls.append("topUp") }, discharge: {}, calibrate: {}, stop: {},
            setLimit: { _ in }, setLED: { _ in }, setRunOnCharger: { _ in }, turnOffOptimizedCharging: { calls.append("off") },
            installHelper: { _ in }, openSettings: {}
        )
        actions.perform(.turnOffOptimizedCharging)
        XCTAssertEqual(calls, ["off"])
        XCTAssertFalse(ChargingCardLogic.buttons(state { $0.status = .heldByOptimizedCharging(until: nil) }).map(\.action).contains(.turnOffOptimizedCharging), "it is not one of the three")
    }

    func testARefusedChargeNowIsNotedWithWhatToDo() {
        XCTAssertEqual(
            ChargingCardLogic.failureText(.chargeNowRefused),
            "macOS did not let AtoBar charge now. If the battery does not charge, turn off Optimized Battery Charging in System Settings › Battery."
        )
    }

    func testTheDetailDoesNotRepeatTheButton() {
        let held = BatteryStatus.heldByOptimizedCharging(until: nil)
        XCTAssertEqual(
            detail(held) { $0.percent = 70; $0.optimizedChargingEnabled = true }, "Top Up charges now.",
            "the button says how to turn it off"
        )
        XCTAssertEqual(
            detail(held) { $0.percent = 70; $0.optimizedChargingEnabled = nil },
            "Top Up charges now. To stop this, turn off Optimized Battery Charging in System Settings › Battery.",
            "without the button the text says where"
        )
    }

    func testARefusedSwitchIsNotedWithWhatToDo() {
        XCTAssertEqual(
            ChargingCardLogic.failureText(.optimizedChargingNotTurnedOn),
            "macOS did not turn on Optimized Battery Charging. Turn it on in System Settings › Battery."
        )
        XCTAssertEqual(
            ChargingCardLogic.failureText(.optimizedChargingNotChanged),
            "macOS did not turn off Optimized Battery Charging. Turn it off in System Settings › Battery."
        )
    }

    func testTheCardTellsWhatToDoAboutOptimizedBatteryCharging() {
        XCTAssertEqual(
            detail(.heldByOptimizedCharging(until: nil)) { $0.percent = 70 },
            "Top Up charges now. To stop this, turn off Optimized Battery Charging in System Settings › Battery."
        )
        XCTAssertEqual(
            detail(.heldByOptimizedCharging(until: nil)) { $0.percent = 70; $0.activity = .topUp },
            "Charges to 100% once. The 80% limit applies again after that.", "a running Top Up has its own line"
        )
        XCTAssertNil(
            detail(.heldByOptimizedCharging(until: nil)) { $0.percent = 70; $0.isLimitConfirmed = false },
            "nothing is promised before the limit is confirmed"
        )
    }

    func testTheCardSaysWhenMacOSRunsTheMacFromTheBattery() throws {
        XCTAssertEqual(headline(.comingDown(to: 85)) { $0.percent = 100; $0.limit = 85 }, "Running on the battery down to 85%")
        XCTAssertEqual(
            headline(.comingDown(to: 85)) { $0.percent = 100; $0.limit = 85; $0.isLimitConfirmed = false },
            "Checking the limit…", "no claim before the limit is confirmed"
        )
        // macOS's drain is not AtoBar's discharge: the button stays available, and only AtoBar's own is "already".
        let draining = state { $0.percent = 100; $0.limit = 85; $0.status = .comingDown(to: 85) }
        let button = try button(.discharge, draining)
        XCTAssertTrue(button.isEnabled)
        XCTAssertNil(draining.nothingToDischarge)
        let own = state { $0.percent = 100; $0.limit = 85; $0.status = .discharging(to: 85) }
        XCTAssertEqual(own.nothingToDischarge, .alreadyDischarging)
        XCTAssertFalse(try self.button(.discharge, own).isEnabled)
    }

    func testDischargingIsSaidOnlyOnceTheAdapterIsOff() {
        for activity in [BatteryActivity.discharge, .none] {
            XCTAssertEqual(
                headline(.discharging(to: 80)) { $0.activity = activity; $0.isAdapterPaused = true }, "Discharging to 80%"
            )
            XCTAssertEqual(headline(.discharging(to: 80)) { $0.activity = activity }, "Starting to discharge…")
        }
        let phase = CalibrationPhase.dischargeLow
        XCTAssertEqual(
            detail(.calibrating(phase, paused: nil)) { $0.activity = self.calibration(phase) }, "Starting to discharge…"
        )
        XCTAssertNil(
            detail(.calibrating(phase, paused: nil)) { $0.activity = self.calibration(phase); $0.isAdapterPaused = true }
        )
    }

    /// The state carries the new activity before the next check has looked at it, and loses it just as early.
    func testHeadlineBetweenAClickAndTheNextCheck() {
        XCTAssertEqual(headline(.holding(at: 88)) { $0.activity = .discharge }, "Starting to discharge…")
        XCTAssertEqual(headline(.holding(at: 88)) { $0.activity = .topUp }, "Starting Top Up…")
        XCTAssertEqual(headline(.holding(at: 88)) { $0.activity = self.calibration(.chargeFull) }, "Starting calibration…")
        XCTAssertEqual(headline(.topUp), "Stopping…")
        XCTAssertEqual(headline(.calibrating(.chargeFull, paused: nil)), "Stopping…")
    }

    func testAnAdapterThatIsStillOffIsNotCalledHolding() {
        for status in [BatteryStatus.holding(at: 84), .charging(to: 80), .waitingToCharge(to: 80), .fullUntilUnplugged] {
            XCTAssertEqual(headline(status) { $0.isAdapterPaused = true }, "Switching the charger back on…")
        }
    }

    func testAChargePastTheLimitIsNotCalledChargingToIt() {
        XCTAssertEqual(headline(.charging(to: 80)) { $0.percent = 84 }, "Stopping the charge…")
        XCTAssertEqual(headline(.charging(to: 100)) { $0.percent = 100; $0.limit = 100 }, "Charging to 100%")
    }

    /// Control is on before the battery was read for the first time.
    func testTheFirstReadingIsWaitedForAndIsNotAFault() {
        let early = state {
            $0.hasReading = false
            $0.isLimitConfirmed = false
            $0.percent = nil
            $0.status = .unknown
        }
        XCTAssertEqual(ChargingCardLogic.headline(early), "Reading the battery…")
        XCTAssertEqual(ChargingCardLogic.headlineColor(early, tint: .green), .secondary)
        XCTAssertNil(ChargingCardLogic.detail(early))
        let buttons = ChargingCardLogic.buttons(early)
        XCTAssertEqual(buttons.count, 3)
        for button in buttons {
            XCTAssertFalse(button.isEnabled)
            XCTAssertEqual(button.hint, "The battery level is not known yet")
        }
    }

    // MARK: Not confirmed

    private static let failures: [BatteryControlState.Failure] = [
        .limitNotSet, .helperStopped, .helperBusy, .recoveryIncomplete
    ]

    /// Whatever failed, and however the card finds out, the limit is not claimed.
    func testALimitThatIsNotInForceIsNotClaimed() {
        let statuses: [BatteryStatus] = [
            .holding(at: 80), .charging(to: 80), .waitingToCharge(to: 80), .sailing(from: 90, to: 80)
        ]
        for status in statuses {
            for failure in Self.failures {
                XCTAssertEqual(headline(status) { $0.isLimitConfirmed = false; $0.failure = failure }, "Limit not confirmed")
            }
            XCTAssertEqual(headline(status) { $0.isLimitConfirmed = false }, "Checking the limit…", "on its way")
            XCTAssertNotEqual(headline(status) { $0.failure = .helperBusy }, "Limit not confirmed", "the limit is fine")
        }
        XCTAssertEqual(headline(.holding(at: 80)) { $0.helper = .notInstalled }, "Holding at 80%", "the Apple limit needs none")
        XCTAssertEqual(
            headline(.charging(to: 100)) { $0.capabilities = Self.direct; $0.helper = .notInstalled; $0.limit = 100 },
            "Charging to 100%"
        )
    }

    func testATopUpThatIsNotInForceIsNotClaimed() {
        for failure in Self.failures {
            let refused = state {
                $0.activity = .topUp
                $0.status = .topUp
                $0.isLimitConfirmed = false
                $0.failure = failure
            }
            XCTAssertEqual(ChargingCardLogic.headline(refused), "Top Up not confirmed")
            XCTAssertEqual(ChargingCardLogic.headlineColor(refused, tint: .green), .secondary)
            XCTAssertNil(ChargingCardLogic.detail(refused))
        }
        let starting = state { $0.activity = .topUp; $0.status = .topUp; $0.isLimitConfirmed = false }
        XCTAssertEqual(ChargingCardLogic.headline(starting), "Starting Top Up…")
        XCTAssertEqual(ChargingCardLogic.headlineColor(starting, tint: .green), .secondary)
        XCTAssertNil(ChargingCardLogic.detail(starting))
    }

    func testACalibrationThatCannotChargeIsNotClaimed() {
        for phase in [CalibrationPhase.chargeFull, .chargeAgain, .hold] {
            let starting = state {
                $0.activity = self.calibration(phase)
                $0.status = .calibrating(phase, paused: nil)
                $0.isLimitConfirmed = false
            }
            XCTAssertEqual(ChargingCardLogic.headline(starting), "Starting calibration…")
            XCTAssertEqual(ChargingCardLogic.headlineColor(starting, tint: .green), .secondary)
            var refused = starting
            refused.failure = .limitNotSet
            XCTAssertEqual(ChargingCardLogic.headline(refused), "Calibration not confirmed")
            XCTAssertEqual(ChargingCardLogic.headlineColor(refused, tint: .green), .secondary)
        }
        // These run on the battery, which the adapter has confirmed.
        for phase in [CalibrationPhase.dischargeLow, .dischargeToLimit] {
            let state = state {
                $0.activity = self.calibration(phase)
                $0.status = .calibrating(phase, paused: nil)
                $0.isAdapterPaused = true
                $0.isLimitConfirmed = false
            }
            XCTAssertEqual(ChargingCardLogic.headline(state), "Calibrating")
        }
    }

    /// The helper refuses to turn the charger back on. The limit can be in force all the same, or not.
    func testNothingChargesWhileTheChargerIsOff() {
        let stuck: [(BatteryActivity, BatteryStatus)] = [
            (.topUp, .topUp),
            (calibration(.chargeFull), .calibrating(.chargeFull, paused: nil)),
            (calibration(.chargeAgain), .calibrating(.chargeAgain, paused: nil)),
            (calibration(.hold), .calibrating(.hold, paused: nil))
        ]
        for (activity, status) in stuck {
            for isLimitConfirmed in [true, false] {
                let state = state {
                    $0.activity = activity
                    $0.status = status
                    $0.isAdapterPaused = true
                    $0.isLimitConfirmed = isLimitConfirmed
                    $0.failure = .chargerStuck
                }
                XCTAssertEqual(ChargingCardLogic.headline(state), "Switching the charger back on…", "\(status)")
                XCTAssertEqual(ChargingCardLogic.headlineColor(state, tint: .green), .secondary, "\(status)")
                XCTAssertNil(ChargingCardLogic.detail(state), "\(status)")
            }
        }
        // These want the charger off.
        for phase in [CalibrationPhase.dischargeLow, .dischargeToLimit] {
            let state = state {
                $0.activity = self.calibration(phase)
                $0.status = .calibrating(phase, paused: nil)
                $0.isAdapterPaused = true
            }
            XCTAssertEqual(ChargingCardLogic.headline(state), "Calibrating")
            XCTAssertEqual(ChargingCardLogic.headlineColor(state, tint: .green), .green)
        }
    }

    func testAHotBatteryThatMayStillChargeIsNotCalledStopped() {
        for status in [BatteryStatus.hotStopping, .hotChargingStopped, .hotPowerOff(to: 52)] {
            let refused = state {
                $0.status = status
                $0.activity = .topUp
                $0.isLimitConfirmed = false
                $0.failure = .limitNotSet
            }
            XCTAssertEqual(ChargingCardLogic.headline(refused), "Battery is hot, stop not confirmed")
            XCTAssertEqual(ChargingCardLogic.headlineColor(refused, tint: .green), .secondary)
            XCTAssertNotEqual(ChargingCardLogic.detail(refused), "Top Up is waiting: the battery is hot")
            XCTAssertEqual(headline(status) { $0.isLimitConfirmed = false }, "Battery is hot, stopping the charge")
        }
        let isOff = state { $0.status = .hotPowerOff(to: 52); $0.isAdapterPaused = true; $0.isLimitConfirmed = false }
        XCTAssertEqual(ChargingCardLogic.headline(isOff), "Charger paused: battery is hot", "the adapter is confirmed")
        XCTAssertEqual(ChargingCardLogic.headlineColor(isOff, tint: .green), .orange)
        XCTAssertEqual(
            ChargingCardLogic.headlineColor(state { $0.status = .hotCannotPause; $0.isLimitConfirmed = false }, tint: .green),
            .orange, "it claims nothing"
        )
    }

    func testOnlyWhatIsConfirmedIsColoured() {
        func color(_ change: (inout BatteryControlState) -> Void) -> Color {
            ChargingCardLogic.headlineColor(state(change), tint: .green)
        }
        XCTAssertEqual(color { _ in }, .secondary)
        XCTAssertEqual(color { $0.activity = .topUp; $0.status = .topUp }, .green)
        XCTAssertEqual(color { $0.activity = .topUp }, .secondary, "starting")
        XCTAssertEqual(color { $0.activity = .discharge; $0.status = .discharging(to: 80) }, .secondary, "starting")
        XCTAssertEqual(color { $0.activity = .discharge; $0.status = .discharging(to: 80); $0.isAdapterPaused = true }, .green)
        XCTAssertEqual(color { $0.activity = .discharge; $0.status = .paused(.lidClosed) }, .secondary)
        XCTAssertEqual(color { $0.status = .hotCannotPause }, .orange)
        XCTAssertEqual(color { $0.availability = .off; $0.status = .hotCannotPause }, .secondary)
    }

    // MARK: Heat

    func testHotHeadlines() {
        XCTAssertEqual(headline(.hotChargingStopped), "Paused: battery is hot")
        XCTAssertEqual(headline(.hotStopping), "Battery is hot, stopping the charge")
        XCTAssertEqual(headline(.hotPowerOff(to: 52)) { $0.isAdapterPaused = true }, "Charger paused: battery is hot")
        XCTAssertEqual(
            headline(.hotPowerOff(to: 52)), "Battery is hot, stopping the charge", "the helper has not confirmed it"
        )
        XCTAssertEqual(headline(.hotCannotPause), "Battery is hot")
    }

    func testOnlyTheAppleLimitBlamesTheMacForHeat() {
        XCTAssertEqual(detail(.hotCannotPause) { $0.percent = 70 }, "This Mac cannot pause charging below 80%.")
        XCTAssertEqual(
            detail(.hotCannotPause) { $0.percent = 70; $0.capabilities = Self.direct }, "Charging could not be paused."
        )
        // Above the lowest limit the Mac could pause, and something else went wrong.
        XCTAssertEqual(detail(.hotCannotPause), "Charging could not be paused.")
    }

    func testHeatSaysHowLongTheChargerStaysOff() {
        XCTAssertEqual(
            detail(.hotPowerOff(to: 52)) { $0.isAdapterPaused = true },
            "Your Mac runs on the battery until it cools down or reaches 52%."
        )
        XCTAssertNil(detail(.hotPowerOff(to: 52)))
    }

    func testHeatDuringAnActivitySaysThatItWaits() {
        XCTAssertEqual(detail(.hotChargingStopped) { $0.activity = .topUp }, "Top Up is waiting: the battery is hot")
        XCTAssertEqual(detail(.hotStopping) { $0.activity = .discharge }, "Discharge is waiting: the battery is hot")
        XCTAssertEqual(
            detail(.hotCannotPause) { $0.activity = .topUp; $0.percent = 70 }, "This Mac cannot pause charging below 80%.",
            "it goes on charging, so it does not wait"
        )
    }

    // MARK: Activities

    func testAnActivityOffersOnlyStop() {
        for activity in [BatteryActivity.topUp, .discharge, calibration(.hold)] {
            let buttons = ChargingCardLogic.buttons(state { $0.activity = activity })
            XCTAssertEqual(buttons.map(\.action), [.stop])
            XCTAssertTrue(buttons.allSatisfy(\.isEnabled))
        }
    }

    func testActivitiesSayWhereTheyGo() {
        XCTAssertEqual(
            detail(.topUp) { $0.activity = .topUp }, "Charges to 100% once. The 80% limit applies again after that."
        )
        XCTAssertEqual(detail(.topUp) { $0.activity = .topUp; $0.limit = 100 }, "Charges to 100% once.")
        XCTAssertEqual(
            detail(.discharging(to: 80)) { $0.activity = .discharge; $0.isAdapterPaused = true },
            "Your Mac runs on the battery until it reaches 80%."
        )
        XCTAssertEqual(detail(.discharging(to: 80)) { $0.activity = .discharge }, "The helper is switching the charger off.")
    }

    func testCalibrationSteps() {
        let steps = CalibrationPhase.allCases.map { phase in ChargingCardLogic.step(state { $0.activity = self.calibration(phase) }) }
        XCTAssertEqual(steps, [
            "Step 1 of 5: charge to 100%",
            "Step 2 of 5: run down to 15%",
            "Step 3 of 5: charge to 100% again",
            "Step 4 of 5: wait an hour when full",
            "Step 5 of 5: run down to 80%"
        ])
        XCTAssertNil(ChargingCardLogic.step(state { $0.activity = .topUp }))
    }

    func testAPausedCalibrationWaitsAndDoesNotClaimThatChargingStopped() {
        let reasons: [(BatteryPauseReason, String)] = [
            (.unplugged, "the charger is not connected"), (.hot, "the battery is hot"), (.lidClosed, "the lid is closed"),
            (.noTemperature, "the battery temperature cannot be read"), (.helper, "the AtoBar helper is not ready")
        ]
        for (reason, text) in reasons {
            let status = BatteryStatus.calibrating(.chargeFull, paused: reason)
            XCTAssertEqual(headline(status) { $0.activity = self.calibration(.chargeFull) }, "Waiting")
            XCTAssertEqual(
                detail(status) { $0.activity = self.calibration(.chargeFull) }, "Calibration is waiting: \(text)"
            )
            XCTAssertEqual(headline(.paused(reason)) { $0.activity = .discharge }, "Waiting")
            XCTAssertEqual(detail(.paused(reason)) { $0.activity = .discharge }, "Discharge is waiting: \(text)")
        }
    }

    /// Step 2 drains the battery, so it says when a pause charges it meanwhile. Without a charger nothing does.
    func testAPausedStep2SaysThatTheBatteryCharges() {
        let step2 = calibration(.dischargeLow)
        for reason in [BatteryPauseReason.hot, .lidClosed, .noTemperature, .helper] {
            let status = BatteryStatus.calibrating(.dischargeLow, paused: reason)
            let waiting = try? XCTUnwrap(detail(status) { $0.activity = step2 })
            XCTAssertEqual(
                detail(status) { $0.activity = step2; $0.isCharging = true },
                "\(waiting ?? ""). The battery charges to your limit meanwhile."
            )
        }
        let unplugged = BatteryStatus.calibrating(.dischargeLow, paused: .unplugged)
        XCTAssertEqual(
            detail(unplugged) { $0.activity = step2; $0.isCharging = true }, "Calibration is waiting: the charger is not connected"
        )
        // The other steps charge anyway.
        let full = BatteryStatus.calibrating(.chargeFull, paused: .lidClosed)
        XCTAssertEqual(
            detail(full) { $0.activity = self.calibration(.chargeFull); $0.isCharging = true },
            "Calibration is waiting: the lid is closed"
        )
    }

    /// The planner decides where step 2 ends, and the texts say the same.
    func testCalibrationTextsGiveThePlannersFloor() {
        let floor = "\(BatteryPlanner.calibrationLowPercent)%"
        XCTAssertTrue(ChargingCardLogic.calibrationQuestion.contains("runs down to \(floor),"))
        XCTAssertEqual(ChargingCardLogic.step(state { $0.activity = self.calibration(.dischargeLow) }), "Step 2 of 5: run down to \(floor)")
    }

    /// As in Settings: the switch was asked for and the controller is on its way.
    func testTheCardFollowsTurningOn() throws {
        let turning = state { $0.availability = .off; $0.isTurningOn = true }
        XCTAssertEqual(ChargingCardLogic.headline(turning), "Turning on…")
        let enable = try button(.enable, turning)
        XCTAssertFalse(enable.isEnabled)
        XCTAssertEqual(ChargingCardLogic.headline(state { $0.availability = .off }), "Off")
        XCTAssertTrue(try button(.enable, state { $0.availability = .off }).isEnabled)
    }

    /// Without a percentage no cut begins, so nothing is being switched off.
    func testAnUnreadableBatteryClaimsNoCut() {
        let unreadable = state { $0.status = .unknown; $0.percent = nil; $0.activity = .discharge }
        XCTAssertNotEqual(ChargingCardLogic.detail(unreadable), "The helper is switching the charger off.")
    }

    /// The heat cut runs the Mac on the battery while the calibration waits for it.
    func testCalibrationPausedByTheHeatCutSaysWhereThePowerComesFrom() {
        let status = BatteryStatus.calibrating(.chargeFull, paused: .hot)
        let paused = detail(status) { $0.activity = self.calibration(.chargeFull); $0.isAdapterPaused = true }
        XCTAssertEqual(paused, "Calibration is waiting: the battery is hot. Your Mac runs on the battery meanwhile.")
        XCTAssertEqual(
            detail(status) { $0.activity = self.calibration(.chargeFull) }, "Calibration is waiting: the battery is hot"
        )
    }

    /// Once the helper is current, an earlier failure to install it is over.
    func testAnInstallErrorShowsOnlyWhileTheHelperIsMissing() {
        XCTAssertFalse(ChargingCardLogic.showsInstallError(state()))
        XCTAssertTrue(ChargingCardLogic.showsInstallError(state { $0.helper = .notInstalled }))
        XCTAssertTrue(ChargingCardLogic.showsInstallError(state { $0.helper = .outdated }))
        XCTAssertFalse(ChargingCardLogic.showsInstallError(state { $0.helper = .notInstalled; $0.availability = .off }))
    }

    func testInterruptedCalibrationNotice() {
        let text = "Calibration stopped because it was interrupted too often. Your charge limit is back in force."
        XCTAssertEqual(BatteryNotice.calibrationInterrupted(nil).message, text)
        XCTAssertEqual(
            BatteryNotice.calibrationInterrupted(.lidClosed).message, text + " Last interruption: the lid is closed."
        )
    }

    // MARK: Buttons

    func testEverythingIsOfferedWhenNothingIsInTheWay() {
        let buttons = ChargingCardLogic.buttons(state())
        XCTAssertEqual(buttons.map(\.action), [.topUp, .discharge, .calibrate])
        XCTAssertEqual(buttons.map(\.title), ["Top Up", "Discharge", "Calibrate…"])
        XCTAssertTrue(buttons.allSatisfy { $0.isEnabled && !$0.needsHelper && $0.hint == nil })
    }

    func testAMacThatCannotDischargeDoesNotOfferIt() {
        let state = state {
            $0.capabilities = BatteryCapabilities.resolve(hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware())
        }
        XCTAssertEqual(ChargingCardLogic.buttons(state).map(\.action), [.topUp])
        XCTAssertNil(ChargingCardLogic.light(state))
    }

    func testABlockedButtonIsDisabledWithItsReason() throws {
        let reasons: [(BatteryPauseReason, String)] = [
            (.unplugged, "Connect the charger first"), (.hot, "The battery is too hot right now"),
            (.lidClosed, "Open the lid first"), (.noTemperature, "The battery temperature cannot be read right now"),
            (.helper, "The AtoBar helper is not ready. Try again in a few minutes")
        ]
        for (reason, text) in reasons {
            let state = state { $0.topUpBlocker = reason; $0.dischargeBlocker = reason; $0.calibrationBlocker = reason }
            for button in ChargingCardLogic.buttons(state) {
                XCTAssertFalse(button.isEnabled, "\(button.action) \(reason)")
                XCTAssertFalse(button.needsHelper, "\(button.action) \(reason)")
                XCTAssertEqual(button.hint, text)
            }
        }
    }

    func testDischargeNeedsSomethingToDo() throws {
        for percent in [80, 62] {
            let button = try button(.discharge, state { $0.percent = percent })
            XCTAssertFalse(button.isEnabled)
            XCTAssertEqual(button.hint, "The battery is already at the limit")
        }
        let full = try button(.discharge, state { $0.limit = 100; $0.percent = 100 })
        XCTAssertFalse(full.isEnabled)
        XCTAssertEqual(full.hint, "Set a limit below 100% first")
        let automatic = try button(.discharge, state { $0.status = .discharging(to: 80); $0.isAdapterPaused = true })
        XCTAssertFalse(automatic.isEnabled)
        XCTAssertEqual(automatic.hint, "The battery is already discharging to the limit")
    }

    /// Nobody should be asked for a password for a discharge that would end at once.
    func testDischargeWithNothingToDoDoesNotInstallTheHelper() throws {
        let button = try button(.discharge, state { $0.percent = 80; $0.helper = .notInstalled; $0.dischargeBlocker = .helper })
        XCTAssertFalse(button.isEnabled)
        XCTAssertFalse(button.needsHelper)
    }

    func testNothingStartsWithoutAPercentage() {
        for button in ChargingCardLogic.buttons(state { $0.percent = nil; $0.status = .unknown }) {
            XCTAssertFalse(button.isEnabled)
            XCTAssertEqual(button.hint, "The battery level cannot be read right now")
        }
    }

    func testAMissingHelperIsInstalledOnClick() throws {
        for helper in [HelperState.notInstalled, .outdated] {
            let state = state { $0.helper = helper; $0.dischargeBlocker = .helper; $0.calibrationBlocker = .helper }
            for action in [ChargingAction.discharge, .calibrate] {
                let button = try button(action, state)
                XCTAssertTrue(button.isEnabled)
                XCTAssertTrue(button.needsHelper)
                XCTAssertEqual(button.hint, "Needs the AtoBar helper")
            }
            XCTAssertFalse(try button(.topUp, state).needsHelper, "macOS does it")
            let light = try XCTUnwrap(ChargingCardLogic.light(state))
            XCTAssertTrue(light.isEnabled && light.needsHelper)
            XCTAssertEqual(light.hint, "Needs the AtoBar helper")
        }
    }

    func testAHelperThatIsNotKnownYetIsNeitherUsedNorInstalled() throws {
        let state = state { $0.helper = nil; $0.dischargeBlocker = .helper; $0.calibrationBlocker = .helper }
        let light = try XCTUnwrap(ChargingCardLogic.light(state))
        for button in try [button(.discharge, state), button(.calibrate, state), light] {
            XCTAssertFalse(button.isEnabled)
            XCTAssertFalse(button.needsHelper)
            XCTAssertEqual(button.hint, "Checking the AtoBar helper…")
        }
        XCTAssertTrue(try button(.topUp, state).isEnabled)
    }

    func testNothingAsksForTheHelperTwiceWhileItIsInstalled() throws {
        let state = state { $0.helper = .notInstalled; $0.dischargeBlocker = .helper; $0.calibrationBlocker = .helper }
        let buttons = ChargingCardLogic.buttons(state, isInstallingHelper: true)
        XCTAssertEqual(buttons.map(\.isEnabled), [true, false, false])
        XCTAssertEqual(buttons.map(\.hint), [nil, "Waiting for the AtoBar helper…", "Waiting for the AtoBar helper…"])
        XCTAssertEqual(ChargingCardLogic.light(state, isInstallingHelper: true)?.isEnabled, false)
    }

    func testWhatWaitedForTheHelperStartsOnlyIfItIsStillPossible() {
        XCTAssertTrue(ChargingCardLogic.canStart(.discharge, state()))
        XCTAssertTrue(ChargingCardLogic.canStart(.light(.green), state()))
        XCTAssertFalse(ChargingCardLogic.canStart(.discharge, state { $0.dischargeBlocker = .unplugged }))
        XCTAssertFalse(ChargingCardLogic.canStart(.discharge, state { $0.percent = 80 }))
        XCTAssertFalse(ChargingCardLogic.canStart(.discharge, state { $0.activity = .topUp }))
        XCTAssertFalse(ChargingCardLogic.canStart(.calibrate, state { $0.helper = .outdated; $0.calibrationBlocker = .helper }))
        XCTAssertFalse(ChargingCardLogic.canStart(.calibrate, state { $0.availability = .off }))
        XCTAssertFalse(ChargingCardLogic.canStart(.light(.green), state { $0.helper = .notInstalled }))
    }

    // MARK: Run on the charger

    func testTheCardSaysItRunsOnTheCharger() {
        XCTAssertEqual(headline(.onCharger(at: 83)), "Running on the charger at 83%")
        XCTAssertEqual(
            headline(.onCharger(at: 83)) { $0.isLimitConfirmed = false }, "Checking the limit…",
            "the hold is a limit too"
        )
        XCTAssertEqual(
            ChargingCardLogic.headlineColor(state { $0.status = .onCharger(at: 83) }, tint: .green), .secondary
        )
    }

    func testTheCardOffersTheSwitchOnlyWhileControlIsOnAndTheMacHasABackend() throws {
        let toggle = try XCTUnwrap(ChargingCardLogic.runOnCharger(state()))
        XCTAssertEqual(toggle.title, "Run on the charger")
        XCTAssertEqual(toggle.action, .runOnCharger(true))
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertFalse(toggle.needsHelper, "macOS does it")
        XCTAssertNotNil(ChargingCardLogic.runOnCharger(state { $0.capabilities = Self.direct }))
        for availability in [BatteryControlState.Availability.checking, .off, .unsupported] {
            XCTAssertNil(ChargingCardLogic.runOnCharger(state { $0.availability = availability }), "\(availability)")
        }
        let plain = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [], hardware: BatteryHardware())
        XCTAssertNil(ChargingCardLogic.runOnCharger(state { $0.capabilities = plain }))
        XCTAssertNil(ChargingCardLogic.runOnCharger(state { $0.capabilities = nil }))
    }

    func testTheSwitchOfADirectMacWaitsForTheHelper() throws {
        for helper in [HelperState.notInstalled, .outdated] {
            let toggle = try XCTUnwrap(ChargingCardLogic.runOnCharger(state { $0.capabilities = Self.direct; $0.helper = helper }))
            XCTAssertTrue(toggle.isEnabled && toggle.needsHelper)
            XCTAssertEqual(toggle.hint, "Needs the AtoBar helper")
            XCTAssertFalse(ChargingCardLogic.runOnCharger(state { $0.helper = helper })?.needsHelper ?? true, "macOS does it")
        }
        let unknown = try XCTUnwrap(ChargingCardLogic.runOnCharger(state { $0.capabilities = Self.direct; $0.helper = nil }))
        XCTAssertFalse(unknown.isEnabled)
        XCTAssertEqual(unknown.hint, "Checking the AtoBar helper…")
        let installing = ChargingCardLogic.runOnCharger(
            state { $0.capabilities = Self.direct; $0.helper = .notInstalled }, isInstallingHelper: true
        )
        XCTAssertEqual(installing?.isEnabled, false)
        XCTAssertTrue(ChargingCardLogic.canStart(.runOnCharger(true), state { $0.capabilities = Self.direct }))
        XCTAssertFalse(ChargingCardLogic.canStart(
            .runOnCharger(true), state { $0.capabilities = Self.direct; $0.helper = .notInstalled }
        ))
        XCTAssertFalse(ChargingCardLogic.canStart(.runOnCharger(true), state { $0.availability = .off }))
    }

    func testOnlyADirectMacNeedsTheHelperForTheLimit() {
        for helper in [HelperState.notInstalled, .outdated] {
            XCTAssertTrue(ChargingCardLogic.limitNeedsHelper(state { $0.capabilities = Self.direct; $0.helper = helper }))
            XCTAssertFalse(ChargingCardLogic.limitNeedsHelper(state { $0.helper = helper }))
        }
        XCTAssertFalse(ChargingCardLogic.limitNeedsHelper(state { $0.capabilities = Self.direct; $0.helper = nil }))
        XCTAssertFalse(ChargingCardLogic.limitNeedsHelper(state { $0.capabilities = Self.direct }))
    }

    // MARK: What needs the helper

    private func helperNote(
        isInstalling: Bool = false, isAsking: Bool = false, canInstall: Bool = true,
        _ change: (inout BatteryControlState) -> Void
    ) -> String? {
        ChargingCardLogic.helperNote(
            state(change), isInstallingHelper: isInstalling, isAskingToCalibrate: isAsking, canInstallHelper: canInstall
        )
    }

    func testTheCardSaysWhatNeedsTheHelperBeforeAClick() {
        let password = " macOS asks for your password once."
        let dischargeOnly = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware(canDischarge: true)
        )
        let lightOnly = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware(hasLED: true)
        )
        for helper in [HelperState.notInstalled, .outdated] {
            XCTAssertEqual(
                helperNote { $0.helper = helper }, "Discharge, calibration and the light need the AtoBar helper." + password
            )
            XCTAssertEqual(
                helperNote { $0.helper = helper; $0.capabilities = dischargeOnly },
                "Discharge and calibration need the AtoBar helper." + password
            )
            XCTAssertEqual(
                helperNote { $0.helper = helper; $0.capabilities = lightOnly }, "The light needs the AtoBar helper." + password
            )
            XCTAssertEqual(
                helperNote { $0.helper = helper; $0.activity = .topUp }, "The light needs the AtoBar helper." + password,
                "only Stop and the light are there"
            )
        }
        XCTAssertNil(helperNote { $0.helper = .notInstalled; $0.capabilities = dischargeOnly; $0.activity = .topUp })
        XCTAssertNil(helperNote { _ in })
        XCTAssertNil(helperNote { $0.helper = nil }, "not known yet")
        XCTAssertNil(helperNote(isInstalling: true) { $0.helper = .notInstalled })
        XCTAssertNil(helperNote { $0.helper = .notInstalled; $0.availability = .off })
        XCTAssertNil(helperNote(isAsking: true) { $0.helper = .notInstalled }, "the question says it")
        XCTAssertEqual(
            helperNote(canInstall: false) { $0.helper = .notInstalled },
            "Discharge, calibration and the light need the AtoBar helper.", "a click opens Settings"
        )
    }

    func testADirectMacSaysOnlyOnceThatItNeedsTheHelper() {
        XCTAssertNil(helperNote { $0.capabilities = Self.direct; $0.helper = .notInstalled })
        XCTAssertEqual(
            helperNote {
                $0.capabilities = Self.direct
                $0.helper = .notInstalled
                $0.limit = 100
                $0.topUpBlocker = .helper
            },
            "Top Up, discharge, calibration and the light need the AtoBar helper. Run on the charger needs it too. macOS asks for your password once."
        )
    }

    /// On a direct Mac the helper holds the level, so the switch is named where it waits for the helper.
    func testTheSwitchIsNamedWhereItNeedsTheHelper() {
        let lightless = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [], hardware: BatteryHardware(canInhibitCharge: true)
        )
        XCTAssertEqual(
            helperNote(canInstall: false) {
                $0.capabilities = lightless; $0.helper = .notInstalled; $0.limit = 100; $0.topUpBlocker = nil
            },
            "Run on the charger needs the AtoBar helper.", "nothing else to name"
        )
        XCTAssertFalse(
            helperNote { $0.helper = .notInstalled; $0.capabilities = Self.apple }?.contains("Run on the charger") ?? false,
            "macOS does it"
        )
        XCTAssertNil(
            helperNote { $0.capabilities = Self.direct; $0.helper = .current; $0.limit = 100 }, "the helper is there"
        )
    }

    /// Without the Apple limit the helper does Top Up as well.
    func testTopUpIsNamedWhereItNeedsTheHelper() {
        func note(_ hardware: BatteryHardware, _ blocker: BatteryPauseReason? = .helper) -> String? {
            helperNote(canInstall: false) {
                $0.capabilities = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [], hardware: hardware)
                $0.helper = .outdated
                $0.limit = 100
                $0.topUpBlocker = blocker
            }
        }
        let switchToo = " Run on the charger needs it too."
        XCTAssertEqual(note(BatteryHardware(canInhibitCharge: true)), "Top Up needs the AtoBar helper." + switchToo)
        XCTAssertEqual(
            note(BatteryHardware(canInhibitCharge: true, hasLED: true)),
            "Top Up and the light need the AtoBar helper." + switchToo
        )
        XCTAssertEqual(
            note(BatteryHardware(canDischarge: true, canInhibitCharge: true)),
            "Top Up, discharge and calibration need the AtoBar helper." + switchToo
        )
        XCTAssertEqual(
            note(BatteryHardware(canInhibitCharge: true), .unplugged),
            "Run on the charger needs the AtoBar helper.", "Top Up is disabled for another reason, the switch is not"
        )
    }

    func testTheCalibrationQuestionSaysThatTheHelperComesFirst() {
        func note(_ change: (inout BatteryControlState) -> Void) throws -> String? {
            let state = state(change)
            return ChargingCardLogic.installNote(try button(.calibrate, state), state)
        }
        XCTAssertEqual(
            try note { $0.helper = .notInstalled; $0.calibrationBlocker = .helper },
            "The AtoBar helper is installed first. macOS asks for your password once."
        )
        XCTAssertEqual(
            try note { $0.helper = .outdated; $0.calibrationBlocker = .helper },
            "The AtoBar helper is updated first. macOS asks for your password once."
        )
        XCTAssertNil(try note { _ in })
        XCTAssertNil(try note { $0.helper = .notInstalled; $0.calibrationBlocker = .unplugged }, "it cannot be confirmed")
    }

    // MARK: Failures

    func testFailuresSayWhatToDo() {
        let keepsTrying = "AtoBar keeps trying. If your Mac still does not charge, run this command in Terminal:"
        XCTAssertEqual(
            ChargingCardLogic.failureText(.recoveryIncomplete),
            "AtoBar could not put everything back yet. " + keepsTrying
        )
        XCTAssertEqual(
            ChargingCardLogic.failureText(.chargerStuck),
            "The helper could not turn the charger back on. " + keepsTrying
        )
        XCTAssertEqual(
            ChargingCardLogic.failureText(.limitNotSet),
            "The charge limit could not be changed. Check it in System Settings > Battery, then try again."
        )
        XCTAssertEqual(
            ChargingCardLogic.failureText(.limitNotSet, isDirect: true),
            "The charge limit could not be changed. AtoBar keeps trying. If this stays, restart AtoBar.",
            "macOS knows nothing of that limit"
        )
        XCTAssertEqual(
            ChargingCardLogic.failureText(.helperBusy),
            "Another copy of AtoBar is using the helper. Quit that copy. AtoBar tries again in a minute."
        )
        XCTAssertEqual(ChargingCardLogic.failureText(.helperStopped), "The AtoBar helper stopped unexpectedly. Try again.")
        XCTAssertEqual(
            ChargingCardLogic.failureText(.helperNotStarted), "The AtoBar helper could not start. Install it again in Settings."
        )
        XCTAssertEqual(ChargingCardLogic.failureText(.cutFailed), "The helper could not switch the charger off. Try again.")
        XCTAssertEqual(
            ChargingCardLogic.failureText(.lightFailed),
            "The helper could not change the MagSafe light. Choose a color again to try once more."
        )
    }

    /// Only the helper can switch the charger back on, so what is missing is the helper and not AtoBar's patience.
    func testAHelperThatIsMissingOrOldIsAskedForNotWaitedFor() throws {
        for failure in [BatteryControlState.Failure.chargerStuck, .recoveryIncomplete] {
            let missing = try XCTUnwrap(ChargingCardLogic.failure(state { $0.failure = failure; $0.helper = .notInstalled }))
            XCTAssertTrue(missing.contains("install the AtoBar helper again in Settings") || missing.contains("Install the AtoBar helper again in Settings"), missing)
            XCTAssertFalse(missing.contains("command"), missing)
            XCTAssertFalse(missing.contains("keeps trying"), missing)

            let outdated = try XCTUnwrap(ChargingCardLogic.failure(state { $0.failure = failure; $0.helper = .outdated }))
            XCTAssertTrue(outdated.hasSuffix("Update the AtoBar helper in Settings to finish."), outdated)
            XCTAssertFalse(outdated.contains("keeps trying"), outdated)
            XCTAssertFalse(outdated.contains("Terminal"), outdated)
        }
        XCTAssertEqual(
            ChargingCardLogic.failure(state { $0.failure = .chargerStuck; $0.helper = .notInstalled }),
            "The helper could not turn the charger back on. Install the AtoBar helper again in Settings. That switches the charger back on."
        )
        XCTAssertEqual(
            ChargingCardLogic.failure(state { $0.failure = .chargerStuck; $0.helper = .outdated }),
            "The helper could not turn the charger back on. Update the AtoBar helper in Settings to finish."
        )
        XCTAssertEqual(
            ChargingCardLogic.failure(state { $0.failure = .recoveryIncomplete; $0.helper = .outdated }),
            "AtoBar could not put everything back yet. Update the AtoBar helper in Settings to finish."
        )
        for helper in [HelperState.current, nil] {
            let text = try XCTUnwrap(ChargingCardLogic.failure(state { $0.failure = .chargerStuck; $0.helper = helper }))
            XCTAssertTrue(text.contains("keeps trying"), text)
        }
    }

    /// The question about ending the activity is a modal alert, which does not belong over a popover. Settings
    /// asks it, and the card only points there.
    func testUpdatingTheHelperOpensSettingsInsteadOfRunningInThePopover() {
        XCTAssertTrue(ChargingCardLogic.helperOfferOpensSettings(state { $0.helper = .outdated }, canInstallHelper: true))
        XCTAssertTrue(ChargingCardLogic.helperOfferOpensSettings(state { $0.helper = .outdated }, canInstallHelper: false))
        XCTAssertFalse(ChargingCardLogic.helperOfferOpensSettings(state { $0.helper = .notInstalled }, canInstallHelper: true))
        XCTAssertTrue(ChargingCardLogic.helperOfferOpensSettings(state { $0.helper = .notInstalled }, canInstallHelper: false))
        XCTAssertEqual(ChargingCardLogic.helperOfferTitle(state { $0.helper = .outdated }, canInstallHelper: true), "Update Helper…")
        XCTAssertEqual(ChargingCardLogic.helperOfferTitle(state { $0.helper = .notInstalled }, canInstallHelper: true), "Install Helper…")
        XCTAssertEqual(ChargingCardLogic.helperOfferTitle(state { $0.helper = .outdated }, canInstallHelper: false), "Settings…")
    }

    /// Taking the charger out and in again does not end a cut, so no text says to. Only the helper's own restore
    /// does, and without the helper installing it again leads to that.
    func testWhatToRunWhenTheChargerStaysOff() {
        let command = "sudo \(FanHelperInstaller.helperPath) battery-restore"
        XCTAssertEqual(ChargingCardLogic.restoreCommand, command)
        for failure in [BatteryControlState.Failure.recoveryIncomplete, .chargerStuck] {
            for helper in [HelperState.current, nil] {
                XCTAssertTrue(ChargingCardLogic.showsRestoreCommand(state { $0.failure = failure; $0.helper = helper }))
            }
            // The update, which the text asks for, restores, and the command would run on the old helper.
            let outdated = state { $0.failure = failure; $0.helper = .outdated }
            XCTAssertFalse(ChargingCardLogic.showsRestoreCommand(outdated), "\(failure)")
        }
        let missing = state { $0.failure = .recoveryIncomplete; $0.helper = .notInstalled }
        XCTAssertFalse(ChargingCardLogic.showsRestoreCommand(missing))
        XCTAssertEqual(
            ChargingCardLogic.failure(missing),
            "AtoBar could not put everything back yet. If your Mac does not charge, install the AtoBar helper again in Settings. That switches the charger back on."
        )
        for failure in Self.failures + [.helperStopped, .helperNotStarted, .cutFailed, .lightFailed, .cutEndedElsewhere] {
            let text = ChargingCardLogic.failureText(failure)
            XCTAssertFalse(text.lowercased().contains("unplug"), text)
            XCTAssertFalse(text.contains("sudo"), text)
            if ![.recoveryIncomplete, .chargerStuck].contains(failure) {
                XCTAssertFalse(ChargingCardLogic.showsRestoreCommand(state { $0.failure = failure }), "\(failure)")
            }
        }
    }

    // MARK: Slider

    func testChoicesNearAPercentage() {
        XCTAssertEqual(ChargeLimitSteps.nearest(to: 12, in: Self.limits), 80)
        XCTAssertEqual(ChargeLimitSteps.nearest(to: 87, in: Self.limits), 85)
        XCTAssertEqual(ChargeLimitSteps.nearest(to: 88, in: Self.limits), 90)
        XCTAssertEqual(ChargeLimitSteps.nearest(to: 130, in: Self.limits), 100)
        XCTAssertNil(ChargeLimitSteps.nearest(to: 50, in: []))
    }

    func testOneStepAtATimeFromTheKeyboard() {
        XCTAssertEqual(ChargeLimitSteps.next(after: 80, by: 1, in: Self.limits), 85)
        XCTAssertEqual(ChargeLimitSteps.next(after: 80, by: -1, in: Self.limits), 80)
        XCTAssertEqual(ChargeLimitSteps.next(after: 100, by: 1, in: Self.limits), 100)
        XCTAssertEqual(ChargeLimitSteps.next(after: 63, by: -1, in: Array(20...100)), 62)
    }

    func testAnOwnValueStaysWhileOlderStatesArrive() {
        var pending = PendingLimit()
        XCTAssertEqual(pending.shown(80), 80)
        XCTAssertTrue(pending.send(90, current: 80))
        XCTAssertEqual(pending.shown(80), 90, "the state has not caught up")
        XCTAssertTrue(pending.send(100, current: 80))
        pending.stateChanged(to: 90)
        XCTAssertEqual(pending.shown(90), 100, "the value before the last one")
        pending.stateChanged(to: 100)
        XCTAssertEqual(pending.shown(100), 100)
        pending.stateChanged(to: 80)
        XCTAssertEqual(pending.shown(80), 80, "changed elsewhere afterwards")
    }

    func testAChangeFromOutsideWins() {
        var pending = PendingLimit()
        XCTAssertTrue(pending.send(90, current: 80))
        pending.stateChanged(to: 95)
        XCTAssertEqual(pending.shown(95), 95)
        pending.stateChanged(to: 80)
        XCTAssertEqual(pending.shown(80), 80)
    }

    func testQuickDragThereAndBackEndsAtTheLastValue() {
        var pending = PendingLimit()
        XCTAssertTrue(pending.send(100, current: 80))
        XCTAssertTrue(pending.send(80, current: 80), "100 is on its way, so this one has to be sent too")
        XCTAssertEqual(pending.shown(80), 80)
        pending.stateChanged(to: 100)
        XCTAssertEqual(pending.shown(100), 80)
        pending.stateChanged(to: 80)
        XCTAssertEqual(pending.shown(80), 80)
    }

    func testAnUnchangedValueIsNotSentAndAnUnansweredOneIsForgotten() {
        var pending = PendingLimit()
        XCTAssertFalse(pending.send(80, current: 80))
        XCTAssertTrue(pending.send(90, current: 80))
        XCTAssertFalse(pending.send(90, current: 80), "already on its way")
        pending.forget()
        XCTAssertEqual(pending.shown(80), 80)
    }
}

/// The closures the app gives the card, with the real controller on a fake battery.
@MainActor
final class ChargingCardActionTests: XCTestCase {
    private final class Helper: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = HelperState.notInstalled
        var state: HelperState {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private var url: URL!
    private var settings: SettingsStore!
    private let helper = Helper()

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("charging-card-\(UUID().uuidString).json")
        settings = SettingsStore(fileURL: url, saveDelay: 60)
        settings.settings.battery.enabled = true
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
    }

    /// The battery is at 88% with a limit of 80 and no helper.
    private func makeCard(
        installs outcome: FanHelperInstallOutcome
    ) async -> (controller: BatteryController, installer: FanHelperInstallController, actions: ChargingCardActions) {
        let helper = helper
        var dependencies = DemoBatteryControl.dependencies(for: .needsHelper)
        dependencies.helperState = { helper.state }
        let controller = BatteryController(
            dependencies: dependencies, settingsStore: settings, timing: .init(checksByItself: false)
        )
        await controller.check()
        XCTAssertEqual(controller.state.dischargeBlocker, .helper)
        let installer = FanHelperInstallController(operations: .init(
            install: { _ in
                if outcome == .succeeded { helper.state = .current }
                return outcome
            },
            uninstall: { _ in .cancelled },
            isHelperPresent: { false },
            helperState: { helper.state },
            refreshFans: { _ in true }
        ))
        installer.follow(controller)
        let telemetry = TelemetryCoordinator(settingsStore: settings, historyStore: nil)
        return (controller, installer, .live(battery: controller, installer: installer, telemetry: telemetry, openSettings: {}))
    }

    private func waitForTheInstall(_ installer: FanHelperInstallController) async {
        let deadline = Date().addingTimeInterval(5)
        while installer.isBusy, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(installer.isBusy)
    }

    /// macOS keeps its limit of 80, whatever is asked. The Holding scene's battery stands at its 85% limit, so the
    /// controller asks for the lowest limit, 80, to hold it there.
    private struct StubbornLimiter: ChargeLimiting {
        func availableLimits() async -> [Int] { [80, 85, 90, 95, 100] }
        func currentLimit() async throws -> Int { 80 }
        func setLimit(_ percent: Int) async throws { if percent != 80 { throw ChargeLimitError.notConfirmed } }
    }

    func testARefusedTopUpIsNotShownAsOne() async {
        var dependencies = DemoBatteryControl.dependencies(for: .holding)
        dependencies.limiter = StubbornLimiter()
        let controller = BatteryController(
            dependencies: dependencies, settingsStore: settings, timing: .init(checksByItself: false)
        )
        await controller.check()
        XCTAssertEqual(ChargingCardLogic.headline(controller.state), "Holding at 85%")
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(controller.state.status, .topUp)
        XCTAssertEqual(ChargingCardLogic.headline(controller.state), "Top Up not confirmed")
        XCTAssertEqual(ChargingCardLogic.headlineColor(controller.state, tint: .green), .secondary)
        controller.stopActivity()
        await controller.check()
        XCTAssertEqual(ChargingCardLogic.headline(controller.state), "Holding at 85%")
    }

    func testAnInstalledHelperStartsWhatWaitedForIt() async {
        let card = await makeCard(installs: .succeeded)
        card.actions.installHelper(.discharge)
        XCTAssertEqual(card.controller.state.activity, .none, "not before the helper is there")
        await waitForTheInstall(card.installer)
        XCTAssertEqual(card.controller.state.activity, .discharge)

        card.actions.stop()
        XCTAssertEqual(card.controller.state.activity, .none)
    }

    func testAnInstallThatDidNotHappenStartsNothing() async {
        for outcome in [FanHelperInstallOutcome.cancelled, .failed("no")] {
            let card = await makeCard(installs: outcome)
            card.actions.installHelper(.discharge)
            await waitForTheInstall(card.installer)
            XCTAssertEqual(card.controller.state.activity, .none)
        }
    }

    func testWhatIsNoLongerPossibleDoesNotStart() async {
        let card = await makeCard(installs: .succeeded)
        card.actions.installHelper(.discharge)
        settings.settings.battery.limit = 100
        await waitForTheInstall(card.installer)
        XCTAssertEqual(card.controller.state.activity, .none)
    }

    func testTheLightIsStoredOnlyOnceTheHelperIsThere() async {
        let card = await makeCard(installs: .succeeded)
        card.actions.installHelper(.light(.green))
        XCTAssertEqual(settings.settings.battery.led, .system)
        await waitForTheInstall(card.installer)
        XCTAssertEqual(settings.settings.battery.led, .green)
    }

    func testInstallingWithNothingToFollow() async {
        let card = await makeCard(installs: .succeeded)
        card.actions.installHelper(nil)
        await waitForTheInstall(card.installer)
        XCTAssertEqual(card.controller.state.helper, .current)
        XCTAssertEqual(card.controller.state.activity, .none)
    }

    func testTheRunOnChargerSwitchReachesTheSettings() async {
        let card = await makeCard(installs: .cancelled)
        XCTAssertFalse(settings.settings.battery.runOnCharger)
        card.actions.setRunOnCharger(true)
        XCTAssertTrue(settings.settings.battery.runOnCharger)
        card.actions.perform(.runOnCharger(false))
        XCTAssertFalse(settings.settings.battery.runOnCharger)
    }

    func testTheRunOnChargerSwitchIsStoredOnlyOnceTheHelperIsThere() async {
        let card = await makeCard(installs: .succeeded)
        card.actions.installHelper(.runOnCharger(true))
        XCTAssertFalse(settings.settings.battery.runOnCharger)
        await waitForTheInstall(card.installer)
        XCTAssertTrue(settings.settings.battery.runOnCharger)
    }

    func testLimitReachesTheController() async {
        let card = await makeCard(installs: .cancelled)
        card.actions.setLimit(95)
        XCTAssertEqual(settings.settings.battery.limit, 95)
    }
}
