import Foundation
import SettingsKit
import SMCKit

/// Which colour the MagSafe light should show.
public enum BatteryLEDRule {
    /// Automatic follows the battery: amber while it charges, green while it holds, off while it discharges. An
    /// unplugged Mac has no light to show, so macOS keeps it. The other modes are one colour whatever happens.
    public static func wanted(
        _ mode: BatteryLEDMode, isPluggedIn: Bool, isCharging: Bool, isAdapterCut: Bool
    ) -> MagSafeLED {
        switch mode {
        case .system: return .system
        case .off: return .off
        case .green: return .green
        case .amber: return .amber
        case .automatic:
            guard isPluggedIn else { return .system }
            if isAdapterCut { return .off }
            return isCharging ? .amber : .green
        }
    }
}
