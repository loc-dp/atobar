import Foundation
import RulesKit
import SettingsKit

extension BatteryNotice {
    /// The text of the notification. It promises power only when that was confirmed.
    public var message: String {
        switch self {
        case .calibrationDone: return L("Calibration finished")
        case .calibrationCancelled: return L("Calibration was cancelled")
        case .calibrationTimedOut: return L("Calibration stopped after 24 hours")
        case .helperStopped(.notAffected): return L("The battery helper stopped.")
        case .helperStopped(.backOn): return L("The battery helper stopped. Power from the charger is back on.")
        case .helperStopped(.notConfirmed):
            // Settings shows the command to run, and a notification cannot.
            return L("The battery helper stopped. Open Settings > Battery for what to do.")
        case .cutEndedElsewhere:
            return L("Something else turned the charger back on, so AtoBar stopped discharging.")
        case .calibrationInterrupted(let reason):
            let text = L("Calibration stopped because it was interrupted too often. Your charge limit is back in force.")
            guard let reason else { return text }
            return text + " " + LF("Last interruption: %@.", ChargingCardLogic.reasonText(reason))
        case .scheduledCalibrationSkipped:
            return L("A scheduled calibration was skipped because the Mac is not plugged in.")
        }
    }
}

/// The words Shortcuts use, from the same texts as the Charging card so that the two never disagree.
public enum BatteryShortcutText {
    /// A pause reason in lower case without a full stop, to go after a colon.
    public static func reason(_ reason: BatteryPauseReason) -> String { ChargingCardLogic.reasonText(reason) }

    /// The percentage and what control is doing, for example "76%, holding at 80%". Without a reading it is the
    /// card's words alone.
    public static func status(_ state: BatteryControlState) -> String {
        guard let headline = ChargingCardLogic.headline(state) else { return L("Battery not readable") }
        guard let percent = state.percent else { return headline }
        return "\(percent)%, " + headline.prefix(1).lowercased() + headline.dropFirst()
    }

    /// What a Shortcut asks before it starts a discharge or a calibration.
    public static func confirmation(for request: BatteryRequest) -> String? {
        switch request {
        case .discharge:
            return L("Discharge the battery?") + " "
                + L("AtoBar runs your Mac on the battery until it is back at your limit, even with the charger connected.")
        case .calibrate:
            return L("Calibrate the battery?") + " " + ChargingCardLogic.calibrationQuestion
        default:
            return nil
        }
    }
}
