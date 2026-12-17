import Foundation
import SettingsKit

/// Something asked of battery control from outside the settings window: a schedule, a link or a Shortcut.
public enum BatteryRequest: Equatable, Sendable {
    case setLimit(Int)
    case topUp, stopTopUp
    case discharge, stopDischarge
    case calibrate, stopCalibration
    case sailing(Bool)
    case light(BatteryLEDMode)
}

/// What became of a request. Nothing but `done` changed anything.
public enum BatteryRequestResult: Equatable, Sendable {
    /// It was carried out. `limit` is the limit in force after a limit request, which a Mac with the Apple
    /// limit may round to a value it offers, and nil for any other request.
    case done(limit: Int?)
    /// Battery control is not on, so nothing was started or changed. A request never turns control on.
    case controlOff
    /// This Mac cannot do it.
    case unsupported
    /// It cannot start now, for this reason.
    case blocked(BatteryPauseReason)
    /// Sailing needs room below the limit, and this is the lowest limit that gives it on this Mac.
    case sailingNeedsLimit(Int)
    /// Another activity is running and the request was not to replace it.
    case busy
    /// A stop request, and that activity is not running.
    case notRunning
    /// A discharge that would not go anywhere. The reason is the one the Charging card gives on its button.
    case nothingToDo(NothingToDischarge)
}

/// Why a discharge has nowhere to go. The one rule for the Charging card and for every request, so that the
/// button and a link or a Shortcut never disagree.
public enum NothingToDischarge: Equatable, Sendable {
    /// The limit is 100%, so there is no level to run down to.
    case limitIsFull
    /// The battery is not above the limit.
    case atLimit
    /// AtoBar is running the Mac on the battery down to the limit already.
    case alreadyDischarging

    /// In the user's language, as the card shows it.
    public var text: String {
        switch self {
        case .limitIsFull: return L("Set a limit below 100% first")
        case .atLimit: return L("The battery is already at the limit")
        case .alreadyDischarging: return L("The battery is already discharging to the limit")
        }
    }
}

extension BatteryControlState {
    /// Why a discharge to the limit would do nothing, or nil when it would. An unknown percentage is not a reason.
    public var nothingToDischarge: NothingToDischarge? {
        if limit >= 100 { return .limitIsFull }
        if let percent, percent <= limit { return .atLimit }
        // Only AtoBar's own discharge. A drain by macOS leaves Discharge available: it ends at the limit, and
        // AtoBar's gives the user a Stop.
        if case .discharging = status { return .alreadyDischarging }
        return nil
    }
}

/// The one way into battery control for everything that is not the settings window, so that a schedule, a
/// link and a Shortcut all hold to the same rules.
@MainActor
public final class BatteryRequests {
    let controller: BatteryController
    let settingsStore: SettingsStore

    public init(controller: BatteryController, settingsStore: SettingsStore) {
        self.controller = controller
        self.settingsStore = settingsStore
    }

    /// `replacing` says whether a start may end a different activity that runs, as the buttons do. A schedule
    /// passes false: a Top Up at 7:00 must not cancel a calibration that has run for hours.
    public func perform(_ request: BatteryRequest, replacing: Bool = true) -> BatteryRequestResult {
        let state = controller.state
        // The same test as the pane's: control is on and has been taken up.
        guard state.availability != .unsupported else { return .unsupported }
        guard state.availability == .on, settingsStore.settings.battery.enabled else { return .controlOff }
        let hardware = state.capabilities?.hardware

        switch request {
        case .setLimit(let percent):
            controller.setLimit(percent)
            return .done(limit: settingsStore.settings.battery.limit)

        case .topUp:
            return start(request, state: state, replacing: replacing) { controller.startTopUp() }
        case .discharge:
            return start(request, state: state, replacing: replacing) { controller.startDischarge() }
        case .calibrate:
            return start(request, state: state, replacing: replacing) { controller.startCalibration() }

        case .stopTopUp: return stop(.topUp, state: state)
        case .stopDischarge: return stop(.discharge, state: state)
        case .stopCalibration: return stop(.calibration, state: state)

        case .sailing(let on):
            if on {
                // The pane's rule: Sailing needs room below the limit that this Mac can use.
                guard let capabilities = state.capabilities else { return .unsupported }
                if BatteryPlanner.sailingLowerBound(settingsStore.settings.battery, capabilities) == nil {
                    // A settings state, not missing hardware: say which limit would do.
                    guard let lowest = BatteryPlanner.lowestLimitForSailing(settingsStore.settings.battery, capabilities)
                    else { return .unsupported }
                    return .sailingNeedsLimit(lowest)
                }
            }
            settingsStore.settings.battery.setSailing(on)
            return .done(limit: nil)

        case .light(let mode):
            guard hardware?.hasLED == true else { return .unsupported }
            controller.setLED(mode)
            return .done(limit: nil)
        }
    }

    private enum Kind { case topUp, discharge, calibration }

    private func kind(of activity: BatteryActivity) -> Kind? {
        switch activity {
        case .none: return nil
        case .topUp: return .topUp
        case .discharge: return .discharge
        case .calibration: return .calibration
        }
    }

    private enum StartDecision {
        case begin
        /// The same activity runs already, so there is nothing to start.
        case alreadyRunning
        case refused(BatteryRequestResult)
    }

    /// Whether a start request can go ahead, and if not why. Reads only.
    private func decide(
        _ request: BatteryRequest, state: BatteryControlState, replacing: Bool
    ) -> StartDecision {
        let wanted: Kind
        let blocker: BatteryPauseReason?
        switch request {
        case .topUp: (wanted, blocker) = (.topUp, state.topUpBlocker)
        case .discharge: (wanted, blocker) = (.discharge, state.dischargeBlocker)
        case .calibrate: (wanted, blocker) = (.calibration, state.calibrationBlocker)
        default: return .refused(.unsupported)
        }
        if request != .topUp, state.capabilities?.hardware.canDischarge != true { return .refused(.unsupported) }
        let running = kind(of: state.activity)
        if running == wanted { return .alreadyRunning }
        if running != nil, !replacing { return .refused(.busy) }
        // Only the card's rule for a discharge: a calibration charges to full first, so it has no such rule.
        if request == .discharge, let nothing = state.nothingToDischarge { return .refused(.nothingToDo(nothing)) }
        if let blocker { return .refused(.blocked(blocker)) }
        return .begin
    }

    /// An activity that already runs is not started again: a second start would end a calibration and begin
    /// a new one.
    private func start(
        _ request: BatteryRequest, state: BatteryControlState, replacing: Bool, _ begin: () -> Void
    ) -> BatteryRequestResult {
        switch decide(request, state: state, replacing: replacing) {
        case .begin:
            begin()
            return .done(limit: nil)
        case .alreadyRunning: return .done(limit: nil)
        case .refused(let result): return result
        }
    }

    /// What `perform` would answer to a Top Up, discharge or calibrate request if it cannot start one, and nil
    /// when it would start it. `.done` means it runs already. Changes nothing, so a link or a Shortcut can check
    /// before it asks the user anything. Any other request gives nil.
    public func refusal(to request: BatteryRequest, replacing: Bool) -> BatteryRequestResult? {
        switch request {
        case .topUp, .discharge, .calibrate: break
        default: return nil
        }
        let state = controller.state
        guard state.availability != .unsupported else { return .unsupported }
        guard state.availability == .on, settingsStore.settings.battery.enabled else { return .controlOff }
        switch decide(request, state: state, replacing: replacing) {
        case .begin: return nil
        case .alreadyRunning: return .done(limit: nil)
        case .refused(let result): return result
        }
    }

    private func stop(_ wanted: Kind, state: BatteryControlState) -> BatteryRequestResult {
        guard kind(of: state.activity) == wanted else { return .notRunning }
        controller.stopActivity()
        return .done(limit: nil)
    }
}
