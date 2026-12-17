import Foundation

/// A saved fan behaviour. `automatic` leaves the fans to the firmware; the others are curves
/// applied by `FanModeController`. Manual mode is never saved, so it is not a case here.
public enum FanPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, silent, balanced, cool, fullBlast

    public var id: String { rawValue }
}
