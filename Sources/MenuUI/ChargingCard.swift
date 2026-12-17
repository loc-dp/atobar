import Foundation
import AtoCore
import RulesKit
import SettingsKit
#if os(macOS)
import SwiftUI

/// The Charging card in the Power popover. Observes the controller and hands its state to the content, which
/// never sees the controller itself.
struct ChargingCard: View {
    @ObservedObject var battery: BatteryController
    @ObservedObject var installer: FanHelperInstallController
    /// The user's choice. The state does not carry it.
    let led: BatteryLEDMode
    /// The user's choice, like `led`.
    let runOnCharger: Bool
    let tint: Color
    let telemetry: TelemetryCoordinator
    let onOpenSettings: () -> Void

    var body: some View {
        let state = battery.state
        if state.availability != .checking {
            ChargingCardContent(
                state: state,
                led: led,
                runOnCharger: runOnCharger,
                tint: tint,
                isInstallingHelper: installer.isBusy,
                installError: installer.errorMessage,
                canInstallHelper: installer.canInstallInApp,
                actions: .live(battery: battery, installer: installer, telemetry: telemetry, openSettings: onOpenSettings)
            )
            .onAppear {
                if state.availability != .unsupported { battery.askHelper() }
            }
        }
    }
}

// MARK: - Actions

/// What a button of the card does.
enum ChargingAction: Hashable {
    case enable
    case topUp, discharge, calibrate, stop
    case light(BatteryLEDMode)
    case runOnCharger(Bool)
    /// Only on the user's click: turns off macOS's Optimized Battery Charging.
    case turnOffOptimizedCharging
}

/// The card's way out, so that the demo and the tests can use it without a controller.
struct ChargingCardActions {
    var enable: () -> Void
    var topUp, discharge, calibrate, stop: () -> Void
    var setLimit: (Int) -> Void
    var setLED: (BatteryLEDMode) -> Void
    var setRunOnCharger: (Bool) -> Void
    var turnOffOptimizedCharging: () -> Void
    /// Also updates an old helper. Afterwards it does what needed the helper, if that is still possible.
    var installHelper: (_ next: ChargingAction?) -> Void
    var openSettings: () -> Void

    func perform(_ action: ChargingAction) {
        switch action {
        case .enable: enable()
        case .topUp: topUp()
        case .discharge: discharge()
        case .calibrate: calibrate()
        case .stop: stop()
        case .light(let mode): setLED(mode)
        case .runOnCharger(let isOn): setRunOnCharger(isOn)
        case .turnOffOptimizedCharging: turnOffOptimizedCharging()
        }
    }

    @MainActor
    static func live(
        battery: BatteryController, installer: FanHelperInstallController, telemetry: TelemetryCoordinator,
        openSettings: @escaping () -> Void
    ) -> ChargingCardActions {
        var actions = ChargingCardActions(
            enable: { battery.setEnabled(true) },
            topUp: { battery.startTopUp() },
            discharge: { battery.startDischarge() },
            calibrate: { battery.startCalibration() },
            stop: { battery.stopActivity() },
            setLimit: { battery.setLimit($0) },
            setLED: { battery.setLED($0) },
            setRunOnCharger: { battery.setRunOnCharger($0) },
            turnOffOptimizedCharging: { Task { await battery.setOptimizedCharging(enabled: false) } },
            installHelper: { _ in },
            openSettings: openSettings
        )
        // The password prompt closes the popover, so nothing here may depend on the view.
        actions.installHelper = { [actions] next in
            installer.install(telemetry: telemetry) { isCurrent in
                guard isCurrent, let next, ChargingCardLogic.canStart(next, battery.state) else { return }
                actions.perform(next)
            }
        }
        return actions
    }
}

// MARK: - Logic

struct ChargingButton: Equatable, Identifiable {
    let action: ChargingAction
    /// An English key.
    let title: String
    var isEnabled = true
    /// A click installs the helper first.
    var needsHelper = false
    /// Why it is disabled, or what it needs.
    var hint: String?

    var id: ChargingAction { action }
}

/// What the card says and offers, apart from the views so it can be tested. Texts are localized here, except
/// the titles of buttons.
enum ChargingCardLogic {
    /// "Charging" is translated as the battery's state, which would be a claim here.
    static var title: String { Bundle.main.localizedString(forKey: "Charging (card title)", value: "Charging", table: nil) }

    // MARK: Headline

    /// Short enough for the right of the title. nil where there is nothing to say.
    static func headline(_ state: BatteryControlState) -> String? {
        switch state.availability {
        case .checking, .unsupported: return nil
        case .off where state.isTurningOn: return L("Turning on…")
        case .off: return L("Off")
        case .on: return state.hasReading ? transition(state) ?? statusText(state) : L("Reading the battery…")
        }
    }

    /// The state has a new activity, or has lost one, before the next check has looked at it.
    private static func transition(_ state: BatteryControlState) -> String? {
        if state.status == .unknown || isHot(state) { return nil }
        switch (state.activity, state.status) {
        case (.topUp, .topUp), (.discharge, .discharging), (.discharge, .paused), (.calibration, .calibrating),
             (.topUp, .heldByOptimizedCharging), (.calibration, .heldByOptimizedCharging):
            return nil
        case (.topUp, _): return L("Starting Top Up…")
        case (.discharge, _): return L("Starting to discharge…")
        case (.calibration, _): return L("Starting calibration…")
        case (.none, .topUp), (.none, .calibrating): return L("Stopping…")
        case (.none, _): return nil
        }
    }

    private static func statusText(_ state: BatteryControlState) -> String {
        switch state.status {
        case .unknown: return L("Battery not readable")
        case .unplugged: return L("Not plugged in")
        case .charging(let limit):
            let isPastLimit = limit < 100 && (state.percent ?? 0) >= limit
            return limitText(state, isPastLimit ? L("Stopping the charge…") : LF("Charging to %d%%", limit))
        case .holding(let percent): return limitText(state, LF("Holding at %d%%", percent))
        case .comingDown(let limit): return limitText(state, LF("Running on the battery down to %d%%", limit))
        case .waitingToCharge(let limit): return limitText(state, LF("Waiting to charge to %d%%", limit))
        case .heldByOptimizedCharging(let until):
            let text = until.map {
                LF(
                    "macOS Optimized Battery Charging holds the battery until %@",
                    BatteryPaneLogic.timeText(of: $0, twelveHour: state.usesTwelveHourClock)
                )
            }
            return limitText(state, text ?? L("macOS Optimized Battery Charging holds the battery"))
        case .sailing(let limit, let lower): return limitText(state, LF("Sailing %d–%d%%", lower, limit))
        case .topUp:
            return adapterText(state)
                ?? unconfirmed(state, starting: L("Starting Top Up…"), failed: L("Top Up not confirmed"))
                ?? L("Topping up")
        case .onCharger(let percent): return limitText(state, LF("Running on the charger at %d%%", percent))
        case .fullUntilUnplugged: return adapterText(state) ?? L("Full until you unplug")
        case .discharging(let limit):
            return state.isAdapterPaused ? LF("Discharging to %d%%", limit) : L("Starting to discharge…")
        case .paused, .calibrating(_, paused: .some): return L("Waiting")
        case .calibrating where needsCharger(state):
            return adapterText(state)
                ?? unconfirmed(state, starting: L("Starting calibration…"), failed: L("Calibration not confirmed"))
                ?? L("Calibrating")
        case .calibrating: return L("Calibrating")
        case .hotPowerOff where state.isAdapterPaused: return L("Charger paused: battery is hot")
        case .hotChargingStopped, .hotStopping, .hotPowerOff:
            let stopping = L("Battery is hot, stopping the charge")
            return unconfirmed(state, starting: stopping, failed: L("Battery is hot, stop not confirmed"))
                ?? (state.status == .hotChargingStopped ? L("Paused: battery is hot") : stopping)
        case .hotCannotPause: return L("Battery is hot")
        }
    }

    /// `text` speaks of the limit, so it needs one that is in force and a charger that is on.
    private static func limitText(_ state: BatteryControlState, _ text: String) -> String {
        adapterText(state)
            ?? unconfirmed(state, starting: L("Checking the limit…"), failed: L("Limit not confirmed"))
            ?? text
    }

    /// nil once the charger does what the status says. Without a failure the answer is only on its way.
    private static func unconfirmed(_ state: BatteryControlState, starting: String, failed: String) -> String? {
        if state.isLimitConfirmed { return nil }
        return state.failure == nil ? starting : failed
    }

    /// Whether the status is only true with the charger set to it. Where the adapter is off, that is confirmed on
    /// its own.
    private static func needsLimit(_ state: BatteryControlState) -> Bool {
        switch state.status {
        case .hotChargingStopped, .hotStopping: return true
        case .hotPowerOff: return !state.isAdapterPaused
        // Held below the ceiling that was asked for, which only counts once that ceiling is in force.
        case .heldByOptimizedCharging: return true
        default: return needsCharger(state)
        }
    }

    /// Top Up and the calibration steps that charge. With the adapter off they get nowhere.
    private static func needsCharger(_ state: BatteryControlState) -> Bool {
        switch state.status {
        case .topUp: return true
        case .calibrating(let phase, paused: nil): return phase != .dischargeLow && phase != .dischargeToLimit
        default: return false
        }
    }

    /// Something that the status needs is missing, so it would claim too much.
    private static func isUnconfirmed(_ state: BatteryControlState) -> Bool {
        (needsLimit(state) && !state.isLimitConfirmed) || (needsCharger(state) && state.isAdapterPaused)
    }

    /// Nothing wants the adapter off any more, but it is.
    private static func adapterText(_ state: BatteryControlState) -> String? {
        state.isAdapterPaused ? L("Switching the charger back on…") : nil
    }

    static func isHot(_ state: BatteryControlState) -> Bool {
        switch state.status {
        case .hotChargingStopped, .hotStopping, .hotPowerOff, .hotCannotPause: return true
        default: return false
        }
    }

    /// Coloured only while something confirmed is going on that the user may want to stop.
    static func headlineColor(_ state: BatteryControlState, tint: Color) -> Color {
        guard state.availability == .on else { return .secondary }
        if isUnconfirmed(state) { return .secondary }
        if isHot(state) { return .orange }
        guard transition(state) == nil else { return .secondary }
        switch state.status {
        case .topUp, .calibrating(_, paused: nil): return tint
        case .discharging: return state.isAdapterPaused ? tint : .secondary
        default: return .secondary
        }
    }

    // MARK: Details

    static var calibrationQuestion: String {
        LF(
            "It charges to 100%%, runs down to %d%%, charges to 100%% again, waits an hour, then returns to your limit. This takes about 8 hours or more. Keep the charger connected.",
            BatteryPlanner.calibrationLowPercent
        )
    }

    /// Which step of a calibration runs, and what it does.
    static func step(_ state: BatteryControlState) -> String? {
        guard case .calibration(let phase, _, _) = state.activity else { return nil }
        let goal: String
        switch phase {
        case .chargeFull: goal = L("charge to 100%")
        case .dischargeLow: goal = LF("run down to %d%%", BatteryPlanner.calibrationLowPercent)
        case .chargeAgain: goal = L("charge to 100% again")
        case .hold: goal = L("wait an hour when full")
        case .dischargeToLimit: goal = LF("run down to %d%%", state.limit)
        }
        return LF("Step %d of %d: %@", phase.rawValue + 1, CalibrationPhase.allCases.count, goal)
    }

    /// What the headline leaves out.
    static func detail(_ state: BatteryControlState) -> String? {
        switch state.availability {
        case .checking: return nil
        case .unsupported: return L("This Mac does not offer a charge limit.")
        case .off: return L("Limit charging to protect the battery")
        case .on: break
        }
        // Where it goes, or that it waits, would be a promise here.
        if isUnconfirmed(state) { return nil }
        switch state.status {
        case .hotCannotPause:
            // At or above the lowest limit something else failed, such as saving what is to be put back.
            guard case .apple(let limits) = state.capabilities?.backend, let lowest = limits.min(),
                  let percent = state.percent, percent < lowest else {
                return L("Charging could not be paused.")
            }
            return LF("This Mac cannot pause charging below %d%%.", lowest)
        case .hotPowerOff(let floor) where state.isAdapterPaused:
            return LF("Your Mac runs on the battery until it cools down or reaches %d%%.", floor)
        case .hotChargingStopped, .hotStopping: return waiting(state.activity, .hot)
        case .paused(let reason): return waiting(.discharge, reason)
        case .calibrating(.dischargeLow, paused: .some(let reason))
            where state.activity != .none && state.isCharging && reason != .unplugged:
            // This step drains the battery, and the pause charges it again, though only to the limit.
            return [waiting(state.activity, reason), L("The battery charges to your limit meanwhile.")]
                .compactMap { $0 }.joined(separator: ". ")
        case .calibrating(_, paused: .hot) where state.activity != .none && state.isAdapterPaused:
            // The heat cut runs while the calibration waits.
            return [waiting(state.activity, .hot), L("Your Mac runs on the battery meanwhile.")]
                .compactMap { $0 }.joined(separator: ". ")
        case .calibrating(_, paused: .some(let reason)) where state.activity != .none: return waiting(state.activity, reason)
        case .calibrating(.dischargeLow, _), .calibrating(.dischargeToLimit, _):
            return state.isAdapterPaused || state.activity == .none ? nil : L("Starting to discharge…")
        case .discharging(let limit) where state.isAdapterPaused:
            return LF("Your Mac runs on the battery until it reaches %d%%.", limit)
        case .heldByOptimizedCharging where state.activity == .none:
            // The button next to it says how to turn it off.
            if turnOffOptimizedCharging(state) != nil { return L("Top Up charges now.") }
            return L("Top Up charges now. To stop this, turn off Optimized Battery Charging in System Settings › Battery.")
        default: break
        }
        switch state.activity {
        case .topUp where state.limit < 100:
            return LF("Charges to 100%% once. The %d%% limit applies again after that.", state.limit)
        case .topUp: return L("Charges to 100% once.")
        // Without a percentage no cut begins.
        case .discharge: return state.status == .unknown ? nil : L("The helper is switching the charger off.")
        case .calibration, .none: return nil
        }
    }

    /// Lower case and without a full stop, to go after a colon.
    static func reasonText(_ reason: BatteryPauseReason) -> String {
        switch reason {
        case .unplugged: return L("the charger is not connected")
        case .hot: return L("the battery is hot")
        case .lidClosed: return L("the lid is closed")
        case .noTemperature: return L("the battery temperature cannot be read")
        case .helper: return L("the AtoBar helper is not ready")
        }
    }

    private static func waiting(_ activity: BatteryActivity, _ reason: BatteryPauseReason) -> String? {
        let text = reasonText(reason)
        switch activity {
        case .none: return nil
        case .topUp: return LF("Top Up is waiting: %@", text)
        case .discharge: return LF("Discharge is waiting: %@", text)
        case .calibration: return LF("Calibration is waiting: %@", text)
        }
    }

    /// Without `isDirect` the limit is macOS's own, which System Settings shows as well. Taking the charger out
    /// and in again does not end a cut, so no text says to: the helper's own restore does, shown after the text
    /// where `showsRestoreCommand` says so. Without the helper, installing it again leads to that restore.
    static func failureText(
        _ failure: BatteryControlState.Failure, isDirect: Bool = false, isHelperMissing: Bool = false,
        isHelperOutdated: Bool = false
    ) -> String {
        let keepsTrying = L("AtoBar keeps trying. If your Mac still does not charge, run this command in Terminal:")
        // An old helper is not retried, so waiting for it would never end. It needs the update, which Settings asks for.
        let updateHelper = L("Update the AtoBar helper in Settings to finish.")
        switch failure {
        case .limitNotSet where isDirect:
            return L("The charge limit could not be changed. AtoBar keeps trying. If this stays, restart AtoBar.")
        case .limitNotSet:
            return L("The charge limit could not be changed. Check it in System Settings > Battery, then try again.")
        case .helperNotStarted:
            return L("The AtoBar helper could not start. Install it again in Settings.")
        case .helperStopped:
            return L("The AtoBar helper stopped unexpectedly. Try again.")
        case .cutFailed:
            return L("The helper could not switch the charger off. Try again.")
        case .chargerStuck where isHelperMissing:
            return L("The helper could not turn the charger back on. Install the AtoBar helper again in Settings. That switches the charger back on.")
        case .chargerStuck where isHelperOutdated:
            return L("The helper could not turn the charger back on.") + " " + updateHelper
        case .chargerStuck:
            return L("The helper could not turn the charger back on.") + " " + keepsTrying
        case .lightFailed:
            return L("The helper could not change the MagSafe light. Choose a color again to try once more.")
        case .helperBusy:
            return L("Another copy of AtoBar is using the helper. Quit that copy. AtoBar tries again in a minute.")
        case .cutEndedElsewhere:
            return L("Something else turned the charger back on, so AtoBar stopped discharging.")
        case .optimizedChargingNotTurnedOn:
            return L("macOS did not turn on Optimized Battery Charging. Turn it on in System Settings › Battery.")
        case .optimizedChargingNotChanged:
            return L("macOS did not turn off Optimized Battery Charging. Turn it off in System Settings › Battery.")
        case .chargeNowRefused:
            return L("macOS did not let AtoBar charge now. If the battery does not charge, turn off Optimized Battery Charging in System Settings › Battery.")
        case .recoveryIncomplete where isHelperMissing:
            return L("AtoBar could not put everything back yet. If your Mac does not charge, install the AtoBar helper again in Settings. That switches the charger back on.")
        case .recoveryIncomplete where isHelperOutdated:
            return L("AtoBar could not put everything back yet.") + " " + updateHelper
        case .recoveryIncomplete:
            return L("AtoBar could not put everything back yet.") + " " + keepsTrying
        }
    }

    /// What to run when the charger stays off, from the installer's own path.
    static let restoreCommand = "sudo \(FanHelperInstaller.helperPath) battery-restore"

    /// The command can only run where the helper is installed, and an outdated one is updated instead: the update
    /// restores, and the command would run on the very helper that is too old.
    static func showsRestoreCommand(_ state: BatteryControlState) -> Bool {
        guard state.helper != .notInstalled, state.helper != .outdated else { return false }
        return state.failure == .recoveryIncomplete || state.failure == .chargerStuck
    }

    // MARK: Buttons

    static func buttons(_ state: BatteryControlState, isInstallingHelper: Bool = false) -> [ChargingButton] {
        switch state.availability {
        case .checking, .unsupported: return []
        case .off where state.isTurningOn:
            return [ChargingButton(action: .enable, title: "Enable").disabled(L("Turning on…"))]
        case .off: return [ChargingButton(action: .enable, title: "Enable")]
        case .on: break
        }
        guard state.activity == .none else { return [ChargingButton(action: .stop, title: "Stop")] }

        func button(_ action: ChargingAction, _ title: String, _ blocker: BatteryPauseReason?) -> ChargingButton {
            let button = ChargingButton(action: action, title: title)
            if !state.hasReading { return button.disabled(L("The battery level is not known yet")) }
            if state.percent == nil { return button.disabled(L("The battery level cannot be read right now")) }
            if action == .discharge, let nothing = state.nothingToDischarge { return button.disabled(nothing.text) }
            switch blocker {
            case nil: return button
            case .helper: return button.withHelper(state, isInstallingHelper)
            case .unplugged: return button.disabled(L("Connect the charger first"))
            case .hot: return button.disabled(L("The battery is too hot right now"))
            case .lidClosed: return button.disabled(L("Open the lid first"))
            case .noTemperature: return button.disabled(L("The battery temperature cannot be read right now"))
            }
        }
        let topUp = button(.topUp, "Top Up", state.topUpBlocker)
        guard state.capabilities?.hardware.canDischarge == true else { return [topUp] }
        return [
            topUp,
            button(.discharge, "Discharge", state.dischargeBlocker),
            button(.calibrate, "Calibrate…", state.calibrationBlocker)
        ]
    }

    /// The menu for the MagSafe light, nil on a Mac without one. Its title and action are not used.
    static func light(_ state: BatteryControlState, isInstallingHelper: Bool = false) -> ChargingButton? {
        guard state.availability == .on, state.capabilities?.hardware.hasLED == true else { return nil }
        let menu = ChargingButton(action: .light(.system), title: "MagSafe light")
        return state.helper == .current && !isInstallingHelper ? menu : menu.withHelper(state, isInstallingHelper)
    }

    /// The switch under the light. Its action is only a template for the state it sets. On a direct Mac the
    /// helper holds the level, so it comes first there; macOS does it with its own limit.
    static func runOnCharger(_ state: BatteryControlState, isInstallingHelper: Bool = false) -> ChargingButton? {
        guard state.availability == .on, let backend = state.capabilities?.backend, backend != .none else { return nil }
        let toggle = ChargingButton(action: .runOnCharger(true), title: "Run on the charger")
        guard backend == .direct, state.helper != .current || isInstallingHelper else { return toggle }
        return toggle.withHelper(state, isInstallingHelper)
    }

    /// While macOS's Optimized Battery Charging holds the battery, and this macOS lets AtoBar turn it off. It runs only
    /// when clicked. Nothing in the card waits for the helper.
    static func turnOffOptimizedCharging(_ state: BatteryControlState) -> ChargingButton? {
        guard state.availability == .on, case .heldByOptimizedCharging = state.status, state.isLimitConfirmed,
              state.optimizedChargingEnabled == true else { return nil }
        return ChargingButton(action: .turnOffOptimizedCharging, title: "Turn Off Optimized Charging")
    }

    /// For what waited until the helper was installed.
    static func canStart(_ action: ChargingAction, _ state: BatteryControlState) -> Bool {
        let button: ChargingButton?
        if case .light = action {
            button = light(state)
        } else if case .runOnCharger = action {
            button = runOnCharger(state)
        } else {
            button = buttons(state).first { $0.action == action }
        }
        return button.map { $0.isEnabled && !$0.needsHelper } ?? false
    }

    /// Which of the controls in sight ask for a password when clicked. nil where something else in the card says
    /// that the helper is needed.
    static func helperNote(
        _ state: BatteryControlState, isInstallingHelper: Bool, isAskingToCalibrate: Bool, canInstallHelper: Bool
    ) -> String? {
        guard state.availability == .on, state.helper == .notInstalled || state.helper == .outdated,
              !isInstallingHelper, !isAskingToCalibrate, !limitNeedsHelper(state),
              let hardware = state.capabilities?.hardware else { return nil }
        // macOS does it where there is the Apple limit.
        let needsTopUp = buttons(state).contains { $0.action == .topUp && $0.needsHelper }
        var text: String
        switch (needsTopUp, hardware.canDischarge && state.activity == .none, hardware.hasLED) {
        case (true, true, true): text = L("Top Up, discharge, calibration and the light need the AtoBar helper.")
        case (true, true, false): text = L("Top Up, discharge and calibration need the AtoBar helper.")
        case (true, false, true): text = L("Top Up and the light need the AtoBar helper.")
        case (true, false, false): text = L("Top Up needs the AtoBar helper.")
        case (false, true, true): text = L("Discharge, calibration and the light need the AtoBar helper.")
        case (false, true, false): text = L("Discharge and calibration need the AtoBar helper.")
        case (false, false, true): text = L("The light needs the AtoBar helper.")
        case (false, false, false): text = ""
        }
        // The helper holds the level on a Mac with its own keys.
        let needsSwitch = runOnCharger(state)?.needsHelper == true
        if text.isEmpty && !needsSwitch { return nil }
        if needsSwitch {
            text = text.isEmpty
                ? L("Run on the charger needs the AtoBar helper.")
                : text + " " + L("Run on the charger needs it too.")
        }
        return canInstallHelper ? text + " " + L("macOS asks for your password once.") : text
    }

    /// For the question, when confirming it installs the helper.
    static func installNote(_ calibrate: ChargingButton, _ state: BatteryControlState) -> String? {
        calibrate.needsHelper ? installNote(helper: state.helper) : nil
    }

    /// An update ends what runs, so it asks first, and that question is an alert, which does not belong over a
    /// popover. Settings > Battery asks it, so the card only leads there.
    static func helperOfferOpensSettings(_ state: BatteryControlState, canInstallHelper: Bool) -> Bool {
        !canInstallHelper || state.helper == .outdated
    }

    /// For the offer's button.
    static func helperOfferTitle(_ state: BatteryControlState, canInstallHelper: Bool) -> String {
        if !canInstallHelper { return L("Settings…") }
        return state.helper == .outdated ? L("Update Helper…") : L("Install Helper…")
    }

    /// Nothing holds the limit of a direct Mac without the helper.
    static func limitNeedsHelper(_ state: BatteryControlState) -> Bool {
        state.availability == .on && state.capabilities?.backend == .direct && state.limit < 100
            && (state.helper == .notInstalled || state.helper == .outdated)
    }
}

private extension ChargingButton {
    func disabled(_ reason: String) -> ChargingButton {
        var button = self
        button.isEnabled = false
        button.hint = reason
        return button
    }

    /// The helper is all that is in the way.
    func withHelper(_ state: BatteryControlState, _ isInstalling: Bool) -> ChargingButton {
        if isInstalling { return disabled(L("Waiting for the AtoBar helper…")) }
        switch state.helper {
        case nil: return disabled(L("Checking the AtoBar helper…"))
        case .current: return disabled(L("The AtoBar helper is not ready. Try again in a few minutes"))
        case .notInstalled, .outdated:
            var button = self
            button.needsHelper = true
            button.hint = L("Needs the AtoBar helper")
            return button
        }
    }
}

// MARK: - Views

struct ChargingCardContent: View {
    let state: BatteryControlState
    let led: BatteryLEDMode
    var runOnCharger = false
    let tint: Color
    var isInstallingHelper = false
    var installError: String?
    /// False in a build without the helper, which is then set up as Settings describes.
    var canInstallHelper = true
    let actions: ChargingCardActions
    @State private var isAskingToCalibrate = false

    private var buttons: [ChargingButton] { ChargingCardLogic.buttons(state, isInstallingHelper: isInstallingHelper) }

    var body: some View {
        PopoverCard(
            title: ChargingCardLogic.title,
            trailing: ChargingCardLogic.headline(state),
            trailingColor: ChargingCardLogic.headlineColor(state, tint: tint)
        ) {
            switch state.availability {
            case .checking: EmptyView()
            case .off, .unsupported: offer
            case .on: controls
            }
            warnings
        }
        .onChange(of: state.activity == .none && state.availability == .on) { _ in isAskingToCalibrate = false }
    }

    // MARK: Off

    private var offer: some View {
        HStack(alignment: .center, spacing: 8) {
            caption(ChargingCardLogic.detail(state))
            Spacer(minLength: 0)
            ForEach(buttons) { button in
                chargingButton(button).buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: On

    @ViewBuilder private var controls: some View {
        ChargeLimitSlider(
            limit: state.limit, choices: state.limitChoices, percent: state.percent, tint: tint, onChange: actions.setLimit
        )
        if ChargingCardLogic.limitNeedsHelper(state) { helperOffer }
        if state.activity != .none {
            activity
        } else if isAskingToCalibrate, let calibrate = buttons.first(where: { $0.action == .calibrate }) {
            question(calibrate)
        } else {
            HStack(alignment: .center, spacing: 8) {
                if let detail = ChargingCardLogic.detail(state) { caption(detail) }
                if let turnOff = ChargingCardLogic.turnOffOptimizedCharging(state) {
                    Spacer(minLength: 0)
                    chargingButton(turnOff)
                }
            }
            HStack(spacing: 6) {
                ForEach(buttons) { button in chargingButton(button, fillsWidth: true) }
            }
        }
        if let light = ChargingCardLogic.light(state, isInstallingHelper: isInstallingHelper) { lightMenu(light) }
        if let toggle = ChargingCardLogic.runOnCharger(state, isInstallingHelper: isInstallingHelper) {
            runOnChargerSwitch(toggle)
        }
        if let note = ChargingCardLogic.helperNote(
            state, isInstallingHelper: isInstallingHelper, isAskingToCalibrate: isAskingToCalibrate,
            canInstallHelper: canInstallHelper
        ) {
            caption(note)
        }
    }

    private var activity: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if let step = ChargingCardLogic.step(state) {
                    Text(step)
                        .font(.system(size: 11, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail = ChargingCardLogic.detail(state) { caption(detail) }
            }
            Spacer(minLength: 0)
            if let turnOff = ChargingCardLogic.turnOffOptimizedCharging(state) { chargingButton(turnOff) }
            ForEach(buttons) { button in chargingButton(button) }
        }
    }

    /// Inside the card, because an alert would close the popover.
    private func question(_ calibrate: ChargingButton) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Calibrate the battery?").font(.system(size: 11, weight: .medium))
                caption(ChargingCardLogic.calibrationQuestion)
                if !calibrate.isEnabled, let reason = calibrate.hint { caption(reason) }
                if let note = ChargingCardLogic.installNote(calibrate, state) { caption(note) }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { isAskingToCalibrate = false }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button("Calibrate") {
                    isAskingToCalibrate = false
                    start(calibrate)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(!calibrate.isEnabled)
                .hint(calibrate.hint)
            }
        }
    }

    private func lightMenu(_ light: ChargingButton) -> some View {
        HStack(spacing: 8) {
            Text(L(light.title)).font(.system(size: 11, weight: .medium))
            Spacer(minLength: 0)
            Picker(L(light.title), selection: Binding(
                // Without the helper the light is the system's, whatever was chosen before.
                get: { light.needsHelper ? .system : led },
                set: { mode in
                    var choice = light
                    // The system has its light back as soon as no helper runs.
                    if mode == .system { choice.needsHelper = false }
                    start(choice, as: .light(mode))
                }
            )) {
                ForEach(BatteryLEDMode.allCases, id: \.self) { mode in Text(L(mode.title)).tag(mode) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .disabled(!light.isEnabled)
            .hint(light.hint)
        }
    }

    private func runOnChargerSwitch(_ toggle: ChargingButton) -> some View {
        HStack(spacing: 8) {
            // The switch below carries the same label, so VoiceOver reads it once.
            Text(L(toggle.title)).font(.system(size: 11, weight: .medium)).accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle(L(toggle.title), isOn: Binding(
                get: { runOnCharger },
                set: { isOn in
                    var choice = toggle
                    // Switching it off never needs the helper.
                    if !isOn { choice.needsHelper = false }
                    start(choice, as: .runOnCharger(isOn))
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            // Off stays possible, so that a switch left on cannot be stuck.
            .disabled(!toggle.isEnabled && !runOnCharger)
            .hint(toggle.hint)
        }
    }

    // MARK: Helper and failures

    private var helperOffer: some View {
        HStack(alignment: .center, spacing: 8) {
            caption(L("On this Mac the limit needs the AtoBar helper."))
            Spacer(minLength: 0)
            if !isInstallingHelper {
                Button(ChargingCardLogic.helperOfferTitle(state, canInstallHelper: canInstallHelper)) {
                    if ChargingCardLogic.helperOfferOpensSettings(state, canInstallHelper: canInstallHelper) {
                        actions.openSettings()
                    } else {
                        actions.installHelper(nil)
                    }
                }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder private var warnings: some View {
        if state.availability == .on, isInstallingHelper {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                caption(L("Waiting for the AtoBar helper…"))
            }
        }
        if let failure = ChargingCardLogic.failure(state) {
            warning(failure)
            if ChargingCardLogic.showsRestoreCommand(state) { RestoreCommand(size: 10) }
        }
        if ChargingCardLogic.showsInstallError(state), let installError { warning(installError) }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Parts

    private func caption(_ text: String?) -> some View {
        Text(text ?? "")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func chargingButton(_ button: ChargingButton, fillsWidth: Bool = false) -> some View {
        Button {
            if button.action == .calibrate, !button.needsHelper || canInstallHelper {
                isAskingToCalibrate = true
            } else {
                start(button)
            }
        } label: {
            Text(L(button.title))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
        }
        .controlSize(.small)
        .disabled(!button.isEnabled)
        .hint(button.hint)
    }

    private func start(_ button: ChargingButton, as action: ChargingAction? = nil) {
        let action = action ?? button.action
        if !button.needsHelper {
            actions.perform(action)
        } else if canInstallHelper {
            actions.installHelper(action)
        } else {
            actions.openSettings()
        }
    }
}
#endif
