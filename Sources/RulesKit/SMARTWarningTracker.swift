import Foundation
import SettingsKit
import AtoCore

/// Remembers which drives were already in the warning state, so each one is reported once
/// until it leaves the warning state (or is unplugged) and enters it again.
public struct SMARTWarningTracker {
    private var warningIDs: Set<String> = []

    public init() {}

    /// Drives whose health is `.warning` now but was not at the previous call.
    public mutating func newlyWarning(_ disks: [SMARTDiskStatus]) -> [SMARTDiskStatus] {
        let current = disks.filter { $0.health == .warning }
        let fresh = current.filter { !warningIDs.contains($0.id) }
        warningIDs = Set(current.map(\.id))
        return fresh
    }

    public static func reason(for disk: SMARTDiskStatus) -> String {
        if let warning = disk.criticalWarning, warning != 0 {
            return LF("critical warning 0x%02X", Int(warning))
        }
        return L("available spare below threshold")
    }
}
