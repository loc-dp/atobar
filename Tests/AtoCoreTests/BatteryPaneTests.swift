@testable import AtoCore
@testable import MenuUI
@testable import RulesKit
import AtoDemo
import SettingsKit
import SMCKit
import XCTest

final class BatteryPaneLogicTests: XCTestCase {
    private static let limits = [80, 85, 90, 95, 100]
    private static let apple = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: limits, hardware: BatteryHardware(canDischarge: true, hasLED: true)
    )
    private static let direct = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [],
        hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true, hasHardware80: true, hasLED: true)
    )
    private static let none = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [], hardware: BatteryHardware())

    private struct Scene {
        var state = BatteryControlState()
        var settings = BatteryPreferences()
    }

    /// Control is on at a limit of 90 and the helper is there.
    private func logic(
        _ capabilities: BatteryCapabilities = apple, isHelperBusy: Bool = false, canInstallHelper: Bool = true,
        _ change: (inout Scene) -> Void = { _ in }
    ) -> BatteryPaneLogic {
        var scene = Scene()
        scene.settings.enabled = true
        scene.settings.limit = 90
        scene.state.availability = capabilities.backend == .none ? .unsupported : .on
        scene.state.capabilities = capabilities
        scene.state.helper = .current
        scene.state.hasReading = true
        scene.state.percent = 90
        scene.state.status = .holding(at: 90)
        scene.state.isLimitConfirmed = true
        change(&scene)
        return BatteryPaneLogic(
            state: scene.state, settings: scene.settings, isHelperBusy: isHelperBusy, canInstallHelper: canInstallHelper
        )
    }

    private func off(
        _ capabilities: BatteryCapabilities = apple, _ change: (inout Scene) -> Void = { _ in }
    ) -> BatteryPaneLogic {
        logic(capabilities) {
            $0.state.availability = .off
            $0.settings.enabled = false
            change(&$0)
        }
    }

    private static let missing = [HelperState.notInstalled, .outdated]
    private static let helperNote = "Needs the AtoBar helper. macOS asks for your password once."

    // MARK: Optimized Battery Charging

    func testTheSwitchForOptimizedChargingShowsTheRealState() {
        XCTAssertNil(logic().optimizedChargingSwitch, "no calls, no switch")
        XCTAssertEqual(logic { $0.state.optimizedChargingEnabled = true }.optimizedChargingSwitch, true)
        XCTAssertEqual(logic { $0.state.optimizedChargingEnabled = false }.optimizedChargingSwitch, false)
        XCTAssertEqual(logic(Self.direct) { $0.state.optimizedChargingEnabled = true }.optimizedChargingSwitch, true)
        XCTAssertNil(logic(Self.none) { $0.state.optimizedChargingEnabled = true }.optimizedChargingSwitch, "no Advanced here")
        XCTAssertNil(logic { $0.state.availability = .checking; $0.state.optimizedChargingEnabled = true }.optimizedChargingSwitch)
    }

    func testTheSwitchForOptimizedChargingHasItsWords() {
        XCTAssertEqual(BatteryPaneLogic.optimizedChargingTitle, "Let macOS optimize charging")
        XCTAssertEqual(
            logic().optimizedChargingFooter,
            "macOS holds the battery at 80% when it expects you to stay plugged in. With an AtoBar limit you can leave this off."
        )
    }

    // MARK: Sections

    private static let groups: [BatteryPaneSection] = [.control, .charging, .protection, .automation, .advanced]

    func testSectionsOfAnAppleMac() {
        XCTAssertEqual(logic().sections, Self.groups)
        XCTAssertTrue(logic().showsLight)
        XCTAssertEqual(logic().advancedSwitches, [.automaticDischarge, .lidClosed, .disconnectWhenHot])
        XCTAssertTrue(logic().offersDisconnectWhenHot)
    }

    func testSectionsOfADirectMac() {
        XCTAssertEqual(logic(Self.direct).sections, Self.groups)
        XCTAssertTrue(logic(Self.direct).showsLight)
        XCTAssertEqual(logic(Self.direct).advancedSwitches, [.automaticDischarge, .lidClosed, .hold80])
        XCTAssertFalse(logic(Self.direct).offersDisconnectWhenHot, "it pauses the charge at any level")
    }

    func testSectionsWithoutTheHardware() {
        let plain = BatteryCapabilities.resolve(hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware())
        XCTAssertEqual(logic(plain).sections, Self.groups)
        XCTAssertFalse(logic(plain).showsLight)
        XCTAssertEqual(logic(plain).advancedSwitches, [])
        XCTAssertFalse(logic(plain).offersDisconnectWhenHot)
    }

    /// Nothing ever asks for that hold where macOS keeps the limit itself.
    func testTheHoldAfterQuittingIsOnlyForMacsThatLoseTheirLimit() {
        let both = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware(hasHardware80: true)
        )
        XCTAssertFalse(logic(both).advancedSwitches.contains(.hold80))
        XCTAssertTrue(logic(Self.direct).advancedSwitches.contains(.hold80))
        let directWithout = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [], hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true)
        )
        XCTAssertFalse(logic(directWithout).advancedSwitches.contains(.hold80))
    }

    func testTheHelperIsInsideAdvanced() {
        XCTAssertFalse(logic().sections.contains(.helper))
    }

    // MARK: Charge mode

    func testChargeModeReadsTheFlags() {
        XCTAssertEqual(logic().chargeMode, .hold)
        XCTAssertEqual(logic { $0.settings.sailing = true }.chargeMode, .sailing)
        XCTAssertEqual(logic { $0.settings.runOnCharger = true }.chargeMode, .runOnCharger)
        XCTAssertEqual(logic { $0.settings.sailing = true; $0.settings.runOnCharger = true }.chargeMode, .runOnCharger)
        XCTAssertTrue(logic { $0.settings.sailing = true; $0.settings.runOnCharger = true }.modeOption(.runOnCharger).isOn)
        XCTAssertFalse(logic { $0.settings.sailing = true; $0.settings.runOnCharger = true }.modeOption(.sailing).isOn)
    }

    func testChoosingAModeWritesBothFlags() {
        let results: [(BatteryChargeMode, Bool, Bool)] = [(.hold, false, false), (.sailing, true, false), (.runOnCharger, false, true)]
        for (sailing, run) in [(false, false), (true, false), (false, true), (true, true)] {
            var start = BatteryPreferences()
            start.sailing = sailing
            start.runOnCharger = run
            for (mode, wantsSailing, wantsRun) in results {
                let result = BatteryPaneLogic.applying(.mode(mode), to: start)
                XCTAssertEqual(result?.sailing, wantsSailing, "\(mode)")
                XCTAssertEqual(result?.runOnCharger, wantsRun, "\(mode)")
                var untouched = result
                untouched?.sailing = start.sailing
                untouched?.runOnCharger = start.runOnCharger
                XCTAssertEqual(untouched, start, "only the two flags change")
            }
        }
        XCTAssertNil(BatteryPaneLogic.applying(.turn(.sailing, true), to: BatteryPreferences()))
    }

    func testModeOptionsDisableWithTheSameReasonsAsTheToggles() {
        // Sailing with no room below the limit.
        let at80 = logic { $0.settings.limit = 80 }
        XCTAssertFalse(at80.modeOption(.sailing).isEnabled)
        XCTAssertEqual(at80.modeOption(.sailing).note, "Sailing needs a limit of 85% or more on this Mac.")
        XCTAssertEqual(at80.step(for: .mode(.sailing)), .none)
        XCTAssertTrue(at80.modeOption(.hold).isEnabled)
        XCTAssertTrue(at80.modeOption(.runOnCharger).isEnabled)
        let at85 = logic { $0.settings.limit = 85 }
        XCTAssertTrue(at85.modeOption(.sailing).isEnabled)
        XCTAssertEqual(at85.step(for: .mode(.sailing)), .perform)
        // The chosen one can be read even where it cannot run.
        XCTAssertTrue(logic { $0.settings.limit = 80; $0.settings.sailing = true }.modeOption(.sailing).isEnabled)
        // A direct Mac needs the helper for the modes that use it, and holding needs none.
        for helper in Self.missing {
            let direct = logic(Self.direct) { $0.state.helper = helper }
            XCTAssertEqual(direct.step(for: .mode(.runOnCharger)), .installHelper)
            XCTAssertEqual(direct.step(for: .mode(.sailing)), .installHelper)
            XCTAssertEqual(direct.step(for: .mode(.hold)), .perform)
            XCTAssertEqual(direct.modeOption(.runOnCharger).note, Self.helperNote)
            XCTAssertTrue(direct.modeOption(.runOnCharger).isEnabled)
            let apple = logic { $0.state.helper = helper }
            XCTAssertEqual(apple.step(for: .mode(.runOnCharger)), .perform, "macOS does it")
        }
        // A busy or unknown helper waits.
        XCTAssertEqual(logic(Self.direct, isHelperBusy: true).step(for: .mode(.runOnCharger)), .none)
        XCTAssertEqual(logic(Self.direct) { $0.state.helper = nil }.step(for: .mode(.runOnCharger)), .none)
        // Control off disables everything.
        let stopped = off { $0.settings.runOnCharger = true }
        for mode in BatteryChargeMode.allCases {
            XCTAssertFalse(stopped.modeOption(mode).isEnabled, "\(mode)")
            XCTAssertEqual(stopped.step(for: .mode(mode)), .none, "\(mode)")
        }
        XCTAssertTrue(stopped.modeOption(.runOnCharger).isOn)
    }

    // MARK: Heat choice

    func testHeatChoice() {
        XCTAssertEqual(logic().heatChoices, [nil] + Array(30...45).map { Optional($0) })
        XCTAssertEqual(logic { $0.settings.heatProtection = false }.heatChoice, nil)
        XCTAssertEqual(logic { $0.settings.heatProtection = true; $0.settings.heatThresholdCelsius = 41 }.heatChoice, 41)
        var preferences = BatteryPreferences()
        preferences.heatThresholdCelsius = 41
        let off = BatteryPaneLogic.applying(.heat(nil), to: preferences)
        XCTAssertEqual(off?.heatProtection, false)
        XCTAssertEqual(off?.heatThresholdCelsius, 41, "the threshold is kept")
        let chosen = BatteryPaneLogic.applying(.heat(40), to: off ?? preferences)
        XCTAssertEqual(chosen?.heatProtection, true)
        XCTAssertEqual(chosen?.heatThresholdCelsius, 40)
    }

    func testHeatChoiceGoesThroughTheHelperLikeTheSwitchDid() {
        for helper in Self.missing {
            let direct = logic(Self.direct) { $0.state.helper = helper; $0.settings.heatProtection = false }
            XCTAssertEqual(direct.step(for: .heat(40)), .installHelper)
            XCTAssertEqual(direct.step(for: .heat(nil)), .perform)
            XCTAssertEqual(direct.heatRow.note, Self.helperNote)
        }
        // Changing the threshold while it is on is not turning it on.
        let on = logic(Self.direct) { $0.state.helper = .notInstalled }
        XCTAssertEqual(on.step(for: .heat(40)), .perform)
        XCTAssertEqual(logic { $0.state.helper = .notInstalled; $0.settings.heatProtection = false }.step(for: .heat(40)), .perform)
        // Where choosing a value would go nowhere the picker waits, as the switch did.
        let unknown = logic(Self.direct) { $0.state.helper = nil; $0.settings.heatProtection = false }
        let busy = logic(Self.direct, isHelperBusy: true) { $0.state.helper = .notInstalled; $0.settings.heatProtection = false }
        let noInstall = logic(Self.direct, canInstallHelper: false) { $0.state.helper = .notInstalled; $0.settings.heatProtection = false }
        for waiting in [unknown, busy, noInstall] {
            XCTAssertEqual(waiting.step(for: .heat(40)), .none)
            XCTAssertFalse(waiting.heatRow.isEnabled)
            XCTAssertEqual(waiting.heatRow.isEnabled, waiting.row(.heatProtection).isEnabled)
        }
        // With heat protection on, the threshold can always be changed.
        XCTAssertTrue(logic(Self.direct, isHelperBusy: true) { $0.state.helper = .notInstalled }.heatRow.isEnabled)
        let stopped = off()
        XCTAssertEqual(stopped.step(for: .heat(40)), .none)
        XCTAssertFalse(stopped.heatRow.isEnabled)
        XCTAssertTrue(logic().heatRow.isEnabled)
    }

    // MARK: Schedule summary

    func testScheduleSummary() {
        func summary(_ enabled: [Bool]) -> String {
            logic {
                $0.settings.schedules = enabled.map { BatterySchedule(isEnabled: $0, weekdays: [2], hour: 7, minute: 0, action: .topUp) }
            }.scheduleSummary
        }
        XCTAssertEqual(summary([]), "None")
        XCTAssertEqual(summary([true, true]), "2 on")
        XCTAssertEqual(summary([true, true, false]), "2 on, 1 off")
        XCTAssertEqual(summary([false]), "0 on, 1 off")
    }

    func testAnUnsupportedMacShowsOnlyWhy() {
        let logic = logic(Self.none) { $0.settings.enabled = false }
        XCTAssertEqual(logic.sections, [.control])
        let row = logic.row(.control)
        XCTAssertFalse(row.isOn || row.isEnabled)
        XCTAssertEqual(row.note, "This Mac does not offer a charge limit.")
    }

    /// As when macOS stops offering its limit after an update.
    func testControlCanBeTurnedOffWhereItIsNoLongerOffered() {
        let row = logic(Self.none).row(.control)
        XCTAssertTrue(row.isOn && row.isEnabled)
    }

    func testBeforeTheMacIsKnownNothingIsOfferedOrClaimed() {
        let logic = BatteryPaneLogic(state: BatteryControlState(), settings: BatteryPreferences())
        XCTAssertEqual(logic.sections, [.control])
        XCTAssertEqual(logic.row(.control), BatteryPaneRow(isOn: false, isEnabled: false))
        XCTAssertNil(logic.limitRange)
    }

    /// An unknown name draws nothing, only the coloured square.
    func testTheSymbolsOfTheSettingsAndPopoversExistOnMacOS13() throws {
        let file = "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist"
        guard let list = NSDictionary(contentsOfFile: file), let years = list["symbols"] as? [String: String],
              let releases = list["year_to_release"] as? [String: [String: String]] else {
            throw XCTSkip("this macOS does not list its symbols")
        }
        var battery = BatterySample()
        let header = [false, true].map { isPluggedIn in
            battery.isPluggedIn = isPluggedIn
            return PowerLogic.headerSymbol(battery)
        }
        let symbols = PreferencesPane.allCases.map(\.symbol) + ModuleID.allCases.map(ModuleStyle.symbol(for:)) + header
        for symbol in symbols {
            let release = years[symbol].flatMap { releases[$0]?["macOS"] }.flatMap(Double.init)
            XCTAssertLessThanOrEqual(release ?? 99, 13, symbol)
        }
    }

    // MARK: Limit

    func testLimitRange() {
        XCTAssertEqual(logic().limitRange, "Limits from 80% to 100%, set by macOS")
        XCTAssertEqual(logic(Self.direct).limitRange, "Limits from 20% to 100%")
    }

    func testTheLimitIsTheOneThisMacApplies() {
        XCTAssertEqual(logic { $0.settings.limit = 62 }.limit, 80)
        XCTAssertEqual(logic(Self.direct) { $0.settings.limit = 62 }.limit, 62)
    }

    // MARK: Sailing

    func testSailingNeedsRoomBelowTheLimit() {
        let at80 = logic { $0.settings.limit = 80 }
        XCTAssertFalse(at80.row(.sailing).isEnabled)
        XCTAssertEqual(at80.row(.sailing).note, "Sailing needs a limit of 85% or more on this Mac.")
        XCTAssertNil(at80.sailingLowerBound)
        XCTAssertEqual(at80.step(for: .turn(.sailing, true)), .none)

        let at85 = logic { $0.settings.limit = 85 }
        XCTAssertTrue(at85.row(.sailing).isEnabled)
        XCTAssertNil(at85.row(.sailing).note)
        XCTAssertEqual(at85.sailingLowerBound, 80)
        XCTAssertEqual(at85.step(for: .turn(.sailing, true)), .perform)

        let direct = logic(Self.direct) { $0.settings.limit = 80 }
        XCTAssertTrue(direct.row(.sailing).isEnabled)
        XCTAssertEqual(direct.sailingLowerBound, 70)
        XCTAssertEqual(
            logic(Self.direct) { $0.settings.limit = 20 }.row(.sailing).note, "Sailing needs a limit of 21% or more on this Mac."
        )
    }

    func testSailingCanBeTurnedOffAtALimitWhereItCannotRun() {
        let logic = logic { $0.settings.limit = 80; $0.settings.sailing = true }
        XCTAssertTrue(logic.row(.sailing).isOn && logic.row(.sailing).isEnabled)
        XCTAssertEqual(logic.step(for: .turn(.sailing, false)), .perform)
    }

    /// A larger drop than this Mac can do is shown as what it does.
    func testDropsThatMakeADifference() {
        XCTAssertEqual(logic { $0.settings.limit = 85 }.sailingDrops, [5])
        XCTAssertEqual(logic { $0.settings.limit = 100 }.sailingDrops, [5, 10, 15, 20])
        XCTAssertEqual(logic { $0.settings.limit = 90; $0.settings.sailingDrop = 30 }.sailingDrop, 10)
        XCTAssertEqual(logic(Self.direct).sailingDrops, [5, 10, 15, 20, 25, 30])
        XCTAssertEqual(logic(Self.direct) { $0.settings.limit = 32 }.sailingDrops, [5, 10])
        XCTAssertEqual(logic(Self.direct) { $0.settings.sailingDrop = 12 }.sailingDrop, 12)
        XCTAssertNil(logic { $0.settings.limit = 80 }.sailingDrop)
    }

    /// At limits from 26% to 29% a direct Mac has a drop of 5 and one that stops at 20%, so the stepper works
    /// in the direction where there is a step.
    func testTheDropStepsWhereverThereIsAStep() {
        let at27 = logic(Self.direct) { $0.settings.sailing = true; $0.settings.limit = 27; $0.settings.sailingDrop = 10 }
        XCTAssertEqual(at27.sailingDrop, 7)
        XCTAssertTrue(at27.canStepSailingDrop)
        XCTAssertEqual(at27.nextSailingDrop(up: false), 5)
        XCTAssertNil(at27.nextSailingDrop(up: true))
        let down = logic(Self.direct) { $0.settings.sailing = true; $0.settings.limit = 27; $0.settings.sailingDrop = 5 }
        XCTAssertTrue(down.canStepSailingDrop)
        XCTAssertEqual(down.nextSailingDrop(up: true), 10)
        XCTAssertNil(down.nextSailingDrop(up: false))
    }

    /// The battery stops at 20% on a direct Mac and at 80% with the Apple limit, whatever was chosen.
    func testTheDropCannotBeChangedWhereTheLimitLeavesNoChoice() {
        let at22 = logic(Self.direct) { $0.settings.sailing = true; $0.settings.limit = 22 }
        XCTAssertEqual(at22.sailingDrop, 2)
        XCTAssertFalse(at22.canStepSailingDrop)
        let at85 = logic { $0.settings.sailing = true; $0.settings.limit = 85; $0.settings.sailingDrop = 20 }
        XCTAssertEqual(at85.sailingDrop, 5)
        XCTAssertFalse(at85.canStepSailingDrop)
        for logic in [at22, at85] {
            XCTAssertTrue(logic.canSetSailingDrop, "the row still says what applies")
            XCTAssertNil(logic.nextSailingDrop(up: true))
            XCTAssertNil(logic.nextSailingDrop(up: false))
        }
        XCTAssertTrue(logic { $0.settings.sailing = true }.canStepSailingDrop)
        XCTAssertFalse(logic().canStepSailingDrop, "Sailing is off")
    }

    /// Otherwise the stored drop would be replaced by one that looks the same at this limit.
    func testAStepThatChangesNothingVisibleIsNotSent() {
        func steps(_ limit: Int, _ drop: Int, _ capabilities: BatteryCapabilities = Self.apple) -> [Int?] {
            let logic = logic(capabilities) {
                $0.settings.sailing = true
                $0.settings.limit = limit
                $0.settings.sailingDrop = drop
            }
            return [logic.nextSailingDrop(up: false), logic.nextSailingDrop(up: true)]
        }
        XCTAssertEqual(steps(90, 30), [5, nil])
        XCTAssertEqual(steps(90, 5), [nil, 10])
        XCTAssertEqual(steps(100, 10), [5, 15])
        XCTAssertEqual(steps(90, 7, Self.direct), [5, 10])
        XCTAssertEqual(steps(32, 30, Self.direct), [10, nil], "12 is all there is room for")
        XCTAssertEqual(steps(90, 30, Self.direct), [25, nil])
    }

    // MARK: Heat

    func testHeatChoicesAreInTheUsersUnit() {
        let logic = logic()
        XCTAssertEqual(logic.heatText(nil, in: .celsius), "Off")
        XCTAssertEqual(logic.heatText(38, in: .celsius), "38°C")
        XCTAssertEqual(logic.heatText(38, in: .fahrenheit), "100°F")
        XCTAssertEqual(logic.heatText(38, in: .kelvin), "311 K")
    }

    /// At 100% AtoBar holds nothing, so neither does the Mac after it quits.
    func testHoldFooterSaysWhenNothingIsHeld() {
        let footer = "AtoBar holds your limit only while it runs. With this on, the Mac itself stops charging at 80% after AtoBar quits."
        XCTAssertEqual(logic(Self.direct).hold80Footer, footer)
        XCTAssertEqual(
            logic(Self.direct) { $0.settings.limit = 100 }.hold80Footer,
            footer + " " + "At a limit of 100% nothing is held."
        )
    }

    /// With the lid closed the heat cut waits as well, where there is one.
    func testLidFooterNamesEverythingThatWaits() {
        XCTAssertEqual(
            logic().dischargeFooter,
            "Automatic discharge runs your Mac on the battery until it is back at the limit, even with the charger connected. Discharge, calibration and “Disconnect power when hot” wait while the lid is closed, unless you allow it here."
        )
        XCTAssertEqual(
            logic(Self.direct).dischargeFooter,
            "Automatic discharge runs your Mac on the battery until it is back at the limit, even with the charger connected. Discharge and calibration wait while the lid is closed, unless you allow it here."
        )
    }

    func testHeatFooterGivesTheNumbersOfThePlanner() {
        XCTAssertEqual(
            logic().heatFooter,
            "This Mac can pause charging from 80% up. Below that, “Disconnect power when hot”, under Advanced, runs it on the battery until it cools down or has lost 10 points, never below 30%."
        )
        let plain = BatteryCapabilities.resolve(hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware())
        XCTAssertEqual(logic(plain).heatFooter, "This Mac can pause charging from 80% up. Below that it keeps charging.")
        XCTAssertEqual(logic(Self.direct).heatFooter, "Charging starts again once the battery has cooled down.")
    }

    func testDisconnectWhenHotBelongsToHeatProtection() {
        let withoutHeat = logic { $0.settings.heatProtection = false }
        XCTAssertFalse(withoutHeat.row(.disconnectWhenHot).isEnabled)
        XCTAssertEqual(withoutHeat.row(.disconnectWhenHot).hint, "Choose a temperature under Protection first.")
        XCTAssertNil(logic { $0.settings.heatProtection = true }.row(.disconnectWhenHot).hint)
    }

    // MARK: The lid

    func testTheLidSwitchAsksFirst() {
        let logic = logic()
        XCTAssertEqual(logic.step(for: .turn(.lidClosed, true)), .askAboutLid)
        XCTAssertEqual(logic.step(for: .turn(.lidClosed, true), isConfirmed: true), .perform)
    }

    func testTurningTheLidSwitchOffDoesNotAsk() {
        for helper in [nil, HelperState.notInstalled, .outdated, .current] {
            let logic = logic { $0.state.helper = helper; $0.settings.allowLidClosed = true }
            XCTAssertEqual(logic.step(for: .turn(.lidClosed, false)), .perform)
            XCTAssertTrue(logic.row(.lidClosed).isEnabled)
        }
    }

    func testTheLidQuestionComesBeforeThePassword() {
        for helper in Self.missing {
            let logic = logic { $0.state.helper = helper }
            XCTAssertEqual(logic.step(for: .turn(.lidClosed, true)), .askAboutLid)
            XCTAssertEqual(logic.step(for: .turn(.lidClosed, true), isConfirmed: true), .installHelper)
        }
        XCTAssertEqual(
            logic { $0.state.helper = .notInstalled }.lidQuestion,
            "The Mac stays awake with the lid closed and can get hot. Do not put it in a bag."
                + " The AtoBar helper is installed first. macOS asks for your password once."
        )
        XCTAssertEqual(
            logic().lidQuestion, "The Mac stays awake with the lid closed and can get hot. Do not put it in a bag."
        )
    }

    // MARK: What needs the helper

    private static let helperChanges: [BatteryPaneChange] = [
        .turn(.disconnectWhenHot, true), .turn(.automaticDischarge, true), .light(.green)
    ]

    func testWhatNeedsTheHelperInstallsItFirst() {
        for helper in Self.missing {
            let logic = logic { $0.state.helper = helper }
            for change in Self.helperChanges {
                XCTAssertEqual(logic.step(for: change), .installHelper, "\(change)")
            }
            for item in [BatteryPaneSwitch.disconnectWhenHot, .automaticDischarge, .lidClosed] {
                XCTAssertTrue(logic.row(item).isEnabled, "\(item)")
                XCTAssertEqual(logic.row(item).note, Self.helperNote, "\(item)")
            }
            XCTAssertEqual(logic.light.note, Self.helperNote)
            for item in [BatteryPaneSwitch.sailing, .heatProtection] {
                XCTAssertEqual(logic.step(for: .turn(item, true)), .perform, "macOS does it")
                XCTAssertNil(logic.row(item).note)
            }
        }
        for change in Self.helperChanges { XCTAssertEqual(logic().step(for: change), .perform) }
        XCTAssertNil(logic().row(.automaticDischarge).note)
    }

    func testEverythingOnADirectMacNeedsTheHelper() {
        for helper in Self.missing {
            let logic = logic(Self.direct) { $0.state.helper = helper; $0.settings.heatProtection = false }
            for item in [BatteryPaneSwitch.sailing, .heatProtection, .automaticDischarge, .hold80] {
                XCTAssertEqual(logic.step(for: .turn(item, true)), .installHelper, "\(item)")
                XCTAssertEqual(logic.row(item).note, Self.helperNote, "\(item)")
            }
            XCTAssertTrue(logic.limitNeedsHelper)
        }
        XCTAssertFalse(logic { $0.state.helper = .notInstalled }.limitNeedsHelper)
    }

    func testTurningOffNeverNeedsTheHelper() {
        for capabilities in [Self.apple, Self.direct] {
            for helper in [nil, HelperState.notInstalled, .outdated] {
                for isBusy in [false, true] {
                    let logic = logic(capabilities, isHelperBusy: isBusy, canInstallHelper: false) {
                        $0.state.helper = helper
                        for item in BatteryPaneSwitch.allCases { $0.settings[keyPath: item.setting] = true }
                    }
                    for item in BatteryPaneSwitch.allCases {
                        XCTAssertEqual(logic.step(for: .turn(item, false)), .perform, "\(item)")
                        XCTAssertTrue(logic.row(item).isEnabled, "\(item)")
                    }
                    XCTAssertEqual(logic.step(for: .light(.system)), .perform)
                }
            }
        }
    }

    func testASwitchThatIsOnWithoutTheHelperSaysThatItDoesNothing() {
        let on = { (helper: HelperState?) in
            self.logic { $0.state.helper = helper; $0.settings.automaticDischarge = true }.row(.automaticDischarge).note
        }
        XCTAssertEqual(on(.notInstalled), "Has no effect until the AtoBar helper is installed.")
        XCTAssertEqual(on(.outdated), "Has no effect until the AtoBar helper is updated.")
        XCTAssertNil(on(.current))
        XCTAssertNil(on(nil))
        XCTAssertEqual(
            logic(Self.direct) { $0.state.helper = .notInstalled }.row(.heatProtection).note,
            "Has no effect until the AtoBar helper is installed."
        )
    }

    func testAHelperThatIsNotKnownYetIsNeitherUsedNorInstalled() {
        let logic = logic { $0.state.helper = nil }
        for change in Self.helperChanges { XCTAssertEqual(logic.step(for: change), .none) }
        XCTAssertEqual(logic.step(for: .turn(.lidClosed, true)), .none, "nothing to ask about yet")
        XCTAssertEqual(
            logic.row(.automaticDischarge),
            BatteryPaneRow(isOn: false, isEnabled: false, hint: "Checking the AtoBar helper…")
        )
        XCTAssertFalse(logic.light.isEnabled)
        XCTAssertNil(logic.light.note)
        XCTAssertNil(logic.helperButton)
        XCTAssertFalse(logic.canRemoveHelper || logic.showsHelperCommand)
        XCTAssertEqual(logic.helperText, "Checking…")
        XCTAssertTrue(logic.row(.sailing).isEnabled)
    }

    func testNothingAsksForTheHelperTwice() {
        let logic = logic(isHelperBusy: true) { $0.state.helper = .notInstalled }
        for change in Self.helperChanges { XCTAssertEqual(logic.step(for: change), .none) }
        XCTAssertFalse(logic.row(.automaticDischarge).isEnabled)
        XCTAssertEqual(logic.row(.automaticDischarge).hint, "Waiting for the AtoBar helper…")
        XCTAssertFalse(logic.light.isEnabled)
    }

    func testABuildWithoutTheHelperOffersNoPassword() {
        let logic = logic(canInstallHelper: false) { $0.state.helper = .notInstalled }
        for change in Self.helperChanges { XCTAssertEqual(logic.step(for: change), .none) }
        XCTAssertFalse(logic.row(.automaticDischarge).isEnabled)
        XCTAssertEqual(logic.row(.automaticDischarge).note, "Needs the AtoBar helper")
        XCTAssertNil(logic.helperButton)
        XCTAssertTrue(logic.showsHelperCommand)
    }

    func testWithoutTheHelperTheLightIsTheSystems() {
        XCTAssertEqual(logic { $0.settings.led = .green }.light.mode, .green)
        XCTAssertEqual(logic { $0.state.helper = .notInstalled; $0.settings.led = .green }.light.mode, .system)
        XCTAssertEqual(logic { $0.state.helper = nil; $0.settings.led = .green }.light.mode, .green)
        XCTAssertEqual(logic { $0.settings.led = .automatic }.light.mode, .automatic)
        XCTAssertEqual(logic { $0.state.helper = .notInstalled; $0.settings.led = .automatic }.light.mode, .system)
    }

    func testAutomaticLightExplainsItselfOnlyWhileChosenAndOffered() {
        let text = "Amber while charging, green while holding, off while discharging."
        XCTAssertEqual(logic { $0.settings.led = .automatic }.light.footer, text)
        XCTAssertNil(logic { $0.settings.led = .green }.light.footer)
        XCTAssertNil(logic { $0.state.helper = .notInstalled; $0.settings.led = .automatic }.light.footer)
    }

    func testAutomaticDischargeNeedsALimit() {
        XCTAssertEqual(logic { $0.settings.limit = 100 }.row(.automaticDischarge).note, "Set a limit below 100% first")
        XCTAssertNil(logic { $0.settings.limit = 95 }.row(.automaticDischarge).note)
    }

    // MARK: Schedules and links

    private func schedule(
        _ weekdays: [Int] = [], _ hour: Int, _ minute: Int, _ action: BatterySchedule.Action, isEnabled: Bool = true
    ) -> BatterySchedule {
        BatterySchedule(isEnabled: isEnabled, weekdays: weekdays, hour: hour, minute: minute, action: action)
    }

    func testAScheduleReadsAsADayATimeAndAnAction() {
        let text = { (schedule: BatterySchedule, twelve: Bool) in
            BatteryPaneLogic.scheduleText(schedule, twelveHour: twelve)
        }
        XCTAssertEqual(text(schedule([], 7, 0, .topUp), false), "Every day at 07:00: Top Up")
        XCTAssertEqual(text(schedule([6, 2, 4], 22, 30, .setLimit(80)), false), "Mon, Wed, Fri at 22:30: Set limit to 80%")
        XCTAssertEqual(text(schedule([1], 9, 0, .calibrate), false), "Sun at 09:00: Calibrate")
    }

    func testTheTimeFollowsTheTimeFormat() {
        for (hour, minute, expected) in [(0, 5, "12:05 AM"), (7, 0, "7:00 AM"), (12, 0, "12:00 PM"), (22, 30, "10:30 PM")] {
            XCTAssertEqual(
                BatteryPaneLogic.scheduleText(schedule([], hour, minute, .topUp), twelveHour: true),
                "Every day at \(expected): Top Up"
            )
        }
        XCTAssertEqual(BatteryPaneLogic.hourText(0, twelveHour: true), "12 AM")
        XCTAssertEqual(BatteryPaneLogic.hourText(15, twelveHour: true), "3 PM")
        XCTAssertEqual(BatteryPaneLogic.hourText(15, twelveHour: false), "15")
    }

    func testEveryDayAndAWeekThatIsFullAreTheSame() {
        XCTAssertEqual(BatteryPaneLogic.daysText([]), "Every day")
        XCTAssertEqual(BatteryPaneLogic.daysText([1, 2, 3, 4, 5, 6, 7]), "Every day")
        XCTAssertEqual(BatteryPaneLogic.daysText([1, 7, 7]), "Sat, Sun", "Monday first, once each")
    }

    func testTheEditorOffersCalibrationOnlyWhereTheMacCanDischarge() {
        XCTAssertEqual(logic().scheduleKinds, [.topUp, .setLimit, .calibrate])
        let plain = BatteryCapabilities.resolve(hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware())
        let logic = logic(plain)
        XCTAssertEqual(logic.scheduleKinds, [.topUp, .setLimit])
        XCTAssertFalse(logic.canEnable(schedule([], 7, 0, .calibrate)))
        XCTAssertTrue(logic.canEnable(schedule([], 7, 0, .topUp)))
    }

    func testAStoredCalibrationStaysAChoiceOnAMacThatCannotDischarge() {
        let plain = BatteryCapabilities.resolve(hasBattery: true, appleLimits: Self.limits, hardware: BatteryHardware())
        let logic = logic(plain)
        XCTAssertEqual(logic.scheduleKinds(including: .calibrate), [.topUp, .setLimit, .calibrate],
                       "a picker without its current choice would show nothing")
        XCTAssertEqual(logic.scheduleKinds(including: .setLimit), [.topUp, .setLimit])
        XCTAssertEqual(self.logic().scheduleKinds(including: .topUp), [.topUp, .setLimit, .calibrate])
    }

    func testASheetCanBeSavedOnlyWhileControlIsOnAndTheDraftIsValid() {
        var draft = BatteryScheduleDraft(limit: 80)
        XCTAssertTrue(logic().canSave(draft))
        XCTAssertFalse(off().canSave(draft), "control was switched off while the sheet was open")
        draft.isDaily = false
        draft.days = []
        XCTAssertFalse(logic().canSave(draft))
    }

    func testEditAndRemoveNameTheScheduleTheyBelongTo() {
        let stored = schedule([2, 4], 7, 0, .topUp)
        XCTAssertEqual(BatteryPaneLogic.editLabel(stored, twelveHour: false), "Edit Mon, Wed at 07:00: Top Up")
        XCTAssertEqual(BatteryPaneLogic.removeLabel(stored, twelveHour: true), "Remove Mon, Wed at 7:00 AM: Top Up")
    }

    func testTheLimitOfAScheduleIsOneThatThisMacTakes() {
        XCTAssertEqual(logic().scheduleLimit(near: 87), 85)
        XCTAssertEqual(logic(Self.direct).scheduleLimit(near: 87), 87)
        XCTAssertEqual(logic().limitChoices, Self.limits, "the editor offers the Mac's choices")
        let draft = BatteryScheduleDraft(schedule([], 7, 0, .setLimit(87)), limit: logic().scheduleLimit(near: 87))
        XCTAssertEqual(draft.schedule.action, .setLimit(85))
    }

    func testOnlyAScheduleThatStartsToCalibrateAsksTheQuestion() {
        let calibrate = schedule([], 3, 0, .calibrate)
        var off = calibrate
        off.isEnabled = false
        var later = calibrate
        later.hour = 4
        let ask = BatteryPaneLogic.asksAboutCalibration
        XCTAssertTrue(ask(nil, calibrate), "added")
        XCTAssertTrue(ask(off, calibrate), "turned on")
        XCTAssertTrue(ask(schedule([], 3, 0, .topUp), calibrate), "changed to a calibration")
        XCTAssertFalse(ask(calibrate, later), "a new time is not a new question")
        XCTAssertFalse(ask(calibrate, off), "turning it off")
        XCTAssertFalse(ask(nil, off), "added turned off")
        XCTAssertFalse(ask(nil, schedule([], 3, 0, .topUp)))
        XCTAssertFalse(ask(nil, schedule([], 3, 0, .setLimit(80))))
    }

    func testTheCalibrationQuestionIsTheOneOfTheCalibrateButton() {
        XCTAssertEqual(logic().calibrationQuestion, ChargingCardLogic.calibrationQuestion)
    }

    func testSavingReplacesTheScheduleWithTheSameIdOrAddsIt() {
        let (first, second) = (schedule([], 7, 0, .topUp), schedule([2], 8, 0, .calibrate))
        var changed = first
        changed.hour = 9
        XCTAssertEqual(BatteryPaneLogic.schedules([first], saving: second), [first, second])
        XCTAssertEqual(BatteryPaneLogic.schedules([first, second], saving: changed), [changed, second])
    }

    func testTheEditorKeepsWhatWasChosenAndNeedsADay() {
        var draft = BatteryScheduleDraft(limit: 80)
        XCTAssertEqual(draft.schedule.weekdays, [], "every day to begin with")
        XCTAssertTrue(draft.isValid)
        draft.isDaily = false
        draft.days = []
        XCTAssertFalse(draft.isValid)
        draft.days = [6, 2]
        XCTAssertEqual(draft.schedule.weekdays, [2, 6])
        draft.isDaily = true
        XCTAssertEqual(draft.schedule.weekdays, [])
        let stored = schedule([3, 5], 21, 45, .calibrate, isEnabled: false)
        XCTAssertEqual(BatteryScheduleDraft(stored, limit: 80).schedule, stored)
    }

    func testSchedulesAreEditedOnlyWhileControlIsOn() {
        XCTAssertTrue(logic().canEditSchedules)
        XCTAssertFalse(off().canEditSchedules)
        XCTAssertFalse(off().canEnable(schedule([], 7, 0, .topUp)))
    }

    func testTheLinksSwitchIsOrdinaryAndNeverNeedsTheHelper() {
        for helper in [nil, HelperState.notInstalled, .outdated, .current] {
            for capabilities in [Self.apple, Self.direct] {
                let logic = logic(capabilities) { $0.state.helper = helper }
                XCTAssertEqual(logic.step(for: .turn(.controlLinks, true)), .perform)
                XCTAssertTrue(logic.row(.controlLinks).isEnabled)
                XCTAssertNil(logic.row(.controlLinks).note)
                XCTAssertNil(logic.row(.controlLinks).hint)
            }
        }
        XCTAssertEqual(BatteryPaneSwitch.controlLinks.setting, \BatteryPreferences.controlLinks)
        XCTAssertFalse(logic { $0.settings.controlLinks = false }.row(.controlLinks).isOn)
        XCTAssertTrue(logic { $0.settings.controlLinks = true }.row(.controlLinks).isOn)
    }

    // MARK: Run on the charger

    func testRunOnChargerIsAnOrdinarySwitchWhileControlIsOn() {
        XCTAssertEqual(BatteryPaneSwitch.runOnCharger.setting, \BatteryPreferences.runOnCharger)
        let apple = logic()
        XCTAssertEqual(apple.step(for: .turn(.runOnCharger, true)), .perform, "macOS does it")
        XCTAssertTrue(apple.row(.runOnCharger).isEnabled)
        XCTAssertFalse(apple.row(.runOnCharger).isOn)
        XCTAssertNil(apple.row(.runOnCharger).note)
        XCTAssertTrue(logic { $0.settings.runOnCharger = true }.row(.runOnCharger).isOn)
    }

    func testRunOnChargerNeedsControlToBeOn() {
        let logic = off { $0.settings.runOnCharger = true }
        XCTAssertEqual(logic.step(for: .turn(.runOnCharger, true)), .none)
        XCTAssertFalse(logic.row(.runOnCharger).isEnabled)
        XCTAssertEqual(logic.step(for: .turn(.runOnCharger, false)), .perform)
    }

    func testRunOnChargerOnADirectMacNeedsTheHelper() {
        for helper in Self.missing {
            let logic = logic(Self.direct) { $0.state.helper = helper }
            XCTAssertEqual(logic.step(for: .turn(.runOnCharger, true)), .installHelper)
            XCTAssertEqual(logic.row(.runOnCharger).note, Self.helperNote)
        }
    }

    func testRunOnChargerHint() {
        XCTAssertEqual(
            logic().runOnChargerHint,
            "Holds the battery where it is, or at the next level macOS offers above it, so the Mac runs on the charger. The limit and Sailing wait while it is on. Choose another option to change them."
        )
        XCTAssertEqual(
            logic(Self.direct).runOnChargerHint,
            "Holds the battery where it is so the Mac runs on the charger. The limit and Sailing wait while it is on. Choose another option to change them.",
            "a Mac with its own keys has no next level"
        )
    }

    func testTheLinksFooter() {
        XCTAssertEqual(
            logic().linksFooter,
            "Lets other apps and web pages run battery actions through atobar:// links. Discharge and calibration still ask first."
        )
    }

    // MARK: On and off

    /// Nobody is asked for a password for something that would not take effect.
    func testWhileControlIsOffOnlyItsSwitchCanBeUsed() {
        let logic = off { $0.state.helper = .notInstalled; $0.settings.automaticDischarge = true }
        XCTAssertEqual(logic.sections, Self.groups, "they stay visible")
        XCTAssertFalse(logic.isActive)
        XCTAssertTrue(logic.row(.control).isEnabled)
        for item in BatteryPaneSwitch.allCases where item != .control {
            XCTAssertFalse(logic.row(item).isEnabled, "\(item)")
            XCTAssertEqual(logic.step(for: .turn(item, true)), .none, "\(item)")
        }
        XCTAssertNil(logic.row(.lidClosed).note)
        XCTAssertNil(logic.row(.automaticDischarge).note)
        XCTAssertFalse(logic.light.isEnabled)
        XCTAssertEqual(logic.helperButton, "Install Helper…", "it also serves the fans")
    }

    func testTurningControlOnAndOff() {
        XCTAssertEqual(off().step(for: .turn(.control, true)), .perform)
        XCTAssertEqual(off { $0.state.helper = nil }.step(for: .turn(.control, true)), .perform, "macOS holds the limit")
        XCTAssertEqual(off().row(.control).note, "Limit charging to protect the battery")
        XCTAssertNil(logic().row(.control).note)
        XCTAssertEqual(logic().step(for: .turn(.control, false)), .perform)
    }

    /// The controller says it, so it lasts as long as the request does, also for a pane that was just opened.
    func testTheSwitchIsOnWhileControlIsBeingTurnedOn() {
        for capabilities in [Self.apple, Self.direct] {
            let logic = off(capabilities) { $0.state.isTurningOn = true; $0.state.helper = nil }
            XCTAssertEqual(logic.row(.control), BatteryPaneRow(isOn: true, isEnabled: true, note: "Turning on…"))
            XCTAssertEqual(logic.step(for: .turn(.control, false)), .perform)
            XCTAssertFalse(logic.isActive)
            XCTAssertNil(logic.status)
            XCTAssertFalse(BatteryPaneSwitch.allCases.contains { $0 != .control && logic.row($0).isEnabled })
        }
    }

    func testTheSwitchIsOffOnceTheRequestHasFailed() {
        let logic = off { $0.state.failure = .recoveryIncomplete }
        XCTAssertFalse(logic.row(.control).isOn)
        XCTAssertNotEqual(logic.row(.control).note, "Turning on…")
    }

    func testADirectMacInstallsTheHelperBeforeControlIsTurnedOn() {
        for helper in Self.missing {
            let logic = off(Self.direct) { $0.state.helper = helper }
            XCTAssertEqual(logic.step(for: .turn(.control, true)), .installHelper)
            XCTAssertEqual(logic.row(.control).note, Self.helperNote)
        }
        let unknown = off(Self.direct) { $0.state.helper = nil }
        XCTAssertEqual(unknown.step(for: .turn(.control, true)), .none)
        XCTAssertFalse(unknown.row(.control).isEnabled)
    }

    /// A Mac with its own keys needs the helper before control can turn on.
    func testADirectMacWithoutTheHelperInstallsItBeforeControlTurnsOn() {
        let before = off(Self.direct) { $0.state.helper = .notInstalled }
        XCTAssertEqual(before.step(for: .turn(.control, true)), .installHelper)
        XCTAssertEqual(before.installNote, "The AtoBar helper is installed first. macOS asks for your password once.")
        var ready = before.state
        ready.helper = .current
        let current = BatteryPaneLogic(state: ready, settings: before.settings)
        XCTAssertEqual(current.step(for: .turn(.control, true)), .perform)
        XCTAssertNil(current.installNote)
    }

    // MARK: Status

    func testTheStatusIsTheCardsAndClaimsNoMore() {
        XCTAssertEqual(logic().status?.text, "Holding at 90%")
        XCTAssertEqual(logic { $0.state.hasReading = false }.status?.text, "Reading the battery…")
        XCTAssertEqual(logic { $0.state.isLimitConfirmed = false }.status?.text, "Checking the limit…")
        let failed = logic { $0.state.isLimitConfirmed = false; $0.state.failure = .limitNotSet }
        XCTAssertEqual(failed.status?.text, "Limit not confirmed")
        XCTAssertEqual(
            failed.failure, "The charge limit could not be changed. Check it in System Settings > Battery, then try again."
        )
        XCTAssertNil(off().status, "the switch says it")
        XCTAssertNil(logic(Self.none).status)
        XCTAssertEqual(
            logic { $0.state.status = .hotCannotPause; $0.state.percent = 70 }.status?.details,
            ["This Mac cannot pause charging below 80%."]
        )
    }

    func testAFailureIsShownAlsoWhileControlIsOff() {
        XCTAssertNotNil(off { $0.state.failure = .recoveryIncomplete }.failure)
        XCTAssertNil(
            logic(Self.direct) { $0.state.helper = .notInstalled; $0.state.failure = .limitNotSet }.failure,
            "the line about the helper says why"
        )
    }

    // MARK: Helper

    func testHelperSection() {
        let current = logic()
        XCTAssertEqual(current.helperText, "Installed")
        XCTAssertNil(current.helperButton)
        XCTAssertTrue(current.canRemoveHelper)
        let outdated = logic { $0.state.helper = .outdated }
        XCTAssertEqual(outdated.helperText, "Update available")
        XCTAssertEqual(outdated.helperButton, "Update Helper…")
        XCTAssertTrue(outdated.canRemoveHelper)
        let missing = logic { $0.state.helper = .notInstalled }
        XCTAssertEqual(missing.helperText, "Not installed")
        XCTAssertEqual(missing.helperButton, "Install Helper…")
        XCTAssertFalse(missing.canRemoveHelper)
    }

    func testRemovalSaysWhatStops() {
        let safety = " If charging cannot be put back to normal first, the helper stays and AtoBar says why."
        XCTAssertEqual(
            logic().removalQuestion,
            "This stops working: fan control, discharge, calibration, disconnecting power when hot, the MagSafe light."
                + " The charge limit works without the helper on this Mac." + safety
        )
        XCTAssertEqual(
            logic(Self.direct).removalQuestion, "This stops working: fan control, battery control." + safety
        )
    }

    /// The running activity ends before macOS asks for the password, so the question says so first.
    func testRemovalSaysThatTheActivityEnds() {
        let ends: [(BatteryActivity, String)] = [
            (.discharge, "The discharge that runs now stops."),
            (.topUp, "The Top Up that runs now stops."),
            (.calibration(phase: .dischargeLow, startedAt: Date(), holdUntil: nil), "The calibration that runs now stops.")
        ]
        for (activity, text) in ends {
            let question = logic(Self.direct) { $0.state.activity = activity }.removalQuestion
            XCTAssertTrue(question.hasPrefix(text + " This stops working:"), question)
            XCTAssertEqual(BatteryPaneLogic.activityEnds(activity), text)
        }
        XCTAssertNil(BatteryPaneLogic.activityEnds(.none))
        // Sensors & Fans asks the same, also on a Mac whose battery is not known.
        XCTAssertEqual(BatteryPaneLogic.removalQuestion(logic().state), logic().removalQuestion)
        XCTAssertEqual(BatteryPaneLogic.removalQuestion(BatteryControlState()), "This stops working: fan control.")
    }
}

/// The closures the app gives the pane, with the real controller on a fake battery.
@MainActor
final class BatteryPaneActionTests: XCTestCase {
    private final class Helper: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = HelperState.notInstalled
        var state: HelperState {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private struct Pane {
        let controller: BatteryController
        let installer: FanHelperInstallController
        let actions: BatteryPaneActions
    }

    private static let direct = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [], hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true, hasLED: true)
    )

    private var url: URL!
    private var settings: SettingsStore!
    private let helper = Helper()

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("battery-pane-\(UUID().uuidString).json")
        settings = SettingsStore(fileURL: url, saveDelay: 60)
        settings.settings.battery.enabled = true
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
    }

    private func makePane(
        installs outcome: FanHelperInstallOutcome = .cancelled, removes: FanHelperInstallOutcome = .cancelled,
        on capabilities: BatteryCapabilities? = nil
    ) async -> Pane {
        let helper = helper
        var dependencies = DemoBatteryControl.dependencies(for: .needsHelper)
        dependencies.helperState = { helper.state }
        if let capabilities { dependencies.capabilities = { capabilities } }
        let controller = BatteryController(
            dependencies: dependencies, settingsStore: settings, timing: .init(checksByItself: false)
        )
        controller.askHelper()
        await controller.check()
        let installer = FanHelperInstallController(operations: .init(
            install: { _ in
                if outcome == .succeeded { helper.state = .current }
                return outcome
            },
            uninstall: { _ in
                if removes == .succeeded { helper.state = .notInstalled }
                return removes
            },
            isHelperPresent: { helper.state != .notInstalled },
            helperState: { helper.state },
            refreshFans: { _ in true }
        ))
        installer.follow(controller)
        let telemetry = TelemetryCoordinator(settingsStore: settings, historyStore: nil)
        return Pane(controller: controller, installer: installer, actions: .live(
            battery: controller, settingsStore: settings, installer: installer, telemetry: telemetry, fanMode: nil
        ))
    }

    private func waitForTheInstaller(_ pane: Pane) async {
        let deadline = Date().addingTimeInterval(5)
        while pane.installer.isBusy, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(pane.installer.isBusy)
    }

    private static let waiting: [(BatteryPaneChange, (BatteryPreferences) -> Bool)] = [
        (.turn(.automaticDischarge, true), { $0.automaticDischarge }), (.turn(.lidClosed, true), { $0.allowLidClosed }),
        (.turn(.disconnectWhenHot, true), { $0.disconnectWhenHot }), (.light(.green), { $0.led == .green })
    ]

    func testASettingChangesOnlyAfterTheInstall() async {
        for (change, isSet) in Self.waiting {
            helper.state = .notInstalled
            let pane = await makePane(installs: .succeeded)
            pane.actions.installHelper(change)
            XCTAssertFalse(isSet(settings.settings.battery), "\(change) before the helper is there")
            await waitForTheInstaller(pane)
            XCTAssertTrue(isSet(settings.settings.battery), "\(change)")
        }
    }

    func testACancelledOrFailedInstallLeavesTheSettingOff() async {
        for outcome in [FanHelperInstallOutcome.cancelled, .failed("no")] {
            let before = settings.settings.battery
            for (change, _) in Self.waiting {
                let pane = await makePane(installs: outcome)
                pane.actions.installHelper(change)
                await waitForTheInstaller(pane)
                XCTAssertEqual(settings.settings.battery, before, "\(change)")
            }
        }
    }

    func testASettingIsNotChangedOnceControlWasTurnedOff() async {
        let pane = await makePane(installs: .succeeded)
        pane.actions.installHelper(.turn(.automaticDischarge, true))
        pane.actions.perform(.turn(.control, false))
        await waitForTheInstaller(pane)
        XCTAssertFalse(settings.settings.battery.automaticDischarge)
    }

    func testSettingsThatNeedNoHelper() async {
        let pane = await makePane()
        pane.actions.setLimit(95)
        pane.actions.perform(.turn(.sailing, true))
        pane.actions.setSailingDrop(15)
        pane.actions.perform(.heat(41))
        pane.actions.perform(.heat(nil))
        let battery = settings.settings.battery
        XCTAssertEqual(battery.limit, 95)
        XCTAssertTrue(battery.sailing)
        XCTAssertEqual(battery.sailingDrop, 15)
        XCTAssertEqual(battery.heatThresholdCelsius, 41)
        XCTAssertFalse(battery.heatProtection)
    }

    func testChoosingAModeAndAHeatChoiceThroughTheController() async {
        let pane = await makePane()
        pane.actions.perform(.mode(.sailing))
        XCTAssertTrue(settings.settings.battery.sailing)
        XCTAssertFalse(settings.settings.battery.runOnCharger)
        pane.actions.perform(.mode(.runOnCharger))
        XCTAssertFalse(settings.settings.battery.sailing)
        XCTAssertTrue(settings.settings.battery.runOnCharger)
        pane.actions.perform(.mode(.hold))
        XCTAssertFalse(settings.settings.battery.sailing || settings.settings.battery.runOnCharger)
        pane.actions.perform(.turn(.runOnCharger, true))
        pane.actions.perform(.turn(.sailing, true))
        XCTAssertTrue(settings.settings.battery.sailing)
        XCTAssertFalse(settings.settings.battery.runOnCharger, "the old switch obeys the same rule")
        pane.actions.perform(.heat(nil))
        XCTAssertFalse(settings.settings.battery.heatProtection)
        XCTAssertEqual(settings.settings.battery.heatThresholdCelsius, 38)
        pane.actions.perform(.heat(42))
        XCTAssertTrue(settings.settings.battery.heatProtection)
        XCTAssertEqual(settings.settings.battery.heatThresholdCelsius, 42)
    }

    /// The stored range is only enforced when the file is read.
    func testADropOutsideTheRangeIsNotStored() async {
        let pane = await makePane()
        for (drop, stored) in [(2, 5), (40, 30), (25, 25)] {
            pane.actions.setSailingDrop(drop)
            XCTAssertEqual(settings.settings.battery.sailingDrop, stored)
        }
    }

    func testTheSwitchGoesThroughTheController() async {
        settings.settings.battery.enabled = false
        let pane = await makePane()
        XCTAssertEqual(pane.controller.state.availability, .off)
        pane.actions.perform(.turn(.control, true))
        await pane.controller.check()
        XCTAssertEqual(pane.controller.state.availability, .on)
        pane.actions.perform(.turn(.control, false))
        XCTAssertFalse(settings.settings.battery.enabled)
        await pane.controller.check()
        XCTAssertEqual(pane.controller.state.availability, .off)
    }

    /// Switch, password, control.
    func testADirectMacWithoutTheHelper() async {
        settings.settings.battery.enabled = false
        for (outcome, isOn) in [(FanHelperInstallOutcome.cancelled, false), (.succeeded, true)] {
            let pane = await makePane(installs: outcome, on: Self.direct)
            pane.actions.installHelper(.turn(.control, true))
            XCTAssertFalse(settings.settings.battery.enabled)
            await waitForTheInstaller(pane)
            await pane.controller.check()
            XCTAssertEqual(settings.settings.battery.enabled, isOn)
            XCTAssertEqual(pane.controller.state.availability, isOn ? .on : .off)
            settings.settings.battery.enabled = false
        }
    }

    func testAFailedRemovalKeepsTheHelperAndSaysWhy() async {
        helper.state = .current
        let pane = await makePane(removes: .failed("Charging could not be put back to normal."))
        pane.actions.removeHelper()
        await waitForTheInstaller(pane)
        XCTAssertEqual(pane.controller.state.helper, .current)
        XCTAssertEqual(pane.installer.errorMessage, "Charging could not be put back to normal.")
    }

    func testARemovedHelperIsNoLongerShown() async {
        helper.state = .current
        let pane = await makePane(removes: .succeeded)
        pane.actions.removeHelper()
        await waitForTheInstaller(pane)
        XCTAssertEqual(pane.controller.state.helper, .notInstalled)
    }
}
