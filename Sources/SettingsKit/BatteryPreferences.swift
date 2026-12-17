import Foundation

/// What the MagSafe LED shows while battery control is on.
public enum BatteryLEDMode: String, Codable, CaseIterable, Sendable {
    case system, off, green, amber
    /// Amber while charging, green while holding, off while discharging.
    case automatic
}

/// The user's choices for battery control. Nothing here turns control on by itself: `enabled` is set
/// only by the user, and an imported profile never changes it.
public struct BatteryPreferences: Codable, Equatable, Sendable {
    public static let limitRange = 20...100
    public static let heatRange = 30...45
    public static let sailingDropRange = 5...30

    public var enabled = false
    /// Clamped to `limitRange` on decode.
    public var limit = 80
    public var sailing = false
    /// Points below the limit at which charging starts again. Clamped to `sailingDropRange` on decode.
    public var sailingDrop = 10
    public var heatProtection = true
    /// Clamped to `heatRange` on decode.
    public var heatThresholdCelsius = 38
    public var disconnectWhenHot = false
    public var automaticDischarge = false
    public var allowLidClosed = false
    public var led: BatteryLEDMode = .system
    /// Only used where the machine has the CHWA key.
    public var hold80AfterQuit = false
    /// Runs at fixed times. A run does nothing while control is off. Kept out of an imported profile.
    public var schedules: [BatterySchedule] = []
    /// Lets `atobar://` links change battery control. Off, because any web page can open a link. Kept out
    /// of an imported profile.
    public var controlLinks = false
    /// While plugged in, holds the battery where it will not drain, instead of the limit. Kept out of an
    /// imported profile.
    public var runOnCharger = false

    public init() {}

    /// Every field falls back to its default when missing or unreadable, so one bad value never costs
    /// the others. Values outside their range are clamped.
    public init(from decoder: Decoder) throws {
        self.init()
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.lenient(.enabled, default: enabled, report: report)
        limit = c.lenient(.limit, default: limit, report: report)
        sailing = c.lenient(.sailing, default: sailing, report: report)
        sailingDrop = c.lenient(.sailingDrop, default: sailingDrop, report: report)
        heatProtection = c.lenient(.heatProtection, default: heatProtection, report: report)
        heatThresholdCelsius = c.lenient(.heatThresholdCelsius, default: heatThresholdCelsius, report: report)
        disconnectWhenHot = c.lenient(.disconnectWhenHot, default: disconnectWhenHot, report: report)
        automaticDischarge = c.lenient(.automaticDischarge, default: automaticDischarge, report: report)
        allowLidClosed = c.lenient(.allowLidClosed, default: allowLidClosed, report: report)
        led = c.lenient(.led, default: led, report: report)
        hold80AfterQuit = c.lenient(.hold80AfterQuit, default: hold80AfterQuit, report: report)
        schedules = c.lossyArray(.schedules, default: schedules, report: report)
        controlLinks = c.lenient(.controlLinks, default: controlLinks, report: report)
        runOnCharger = c.lenient(.runOnCharger, default: runOnCharger, report: report)
        self = normalized
    }

    /// Sailing and Run on the charger are one choice: what happens when the limit is reached. Every writer that
    /// turns one on goes through these, so the other is turned off in the same write.
    public mutating func setSailing(_ isOn: Bool) {
        sailing = isOn
        if isOn { runOnCharger = false }
    }

    public mutating func setRunOnCharger(_ isOn: Bool) {
        runOnCharger = isOn
        if isOn { sailing = false }
    }

    /// With each number held inside its range.
    var normalized: BatteryPreferences {
        var result = self
        result.limit = min(max(limit, Self.limitRange.lowerBound), Self.limitRange.upperBound)
        result.sailingDrop = min(max(sailingDrop, Self.sailingDropRange.lowerBound), Self.sailingDropRange.upperBound)
        result.heatThresholdCelsius = min(max(heatThresholdCelsius, Self.heatRange.lowerBound), Self.heatRange.upperBound)
        return result
    }

    /// These preferences as an imported profile. A profile may change how control behaves, but it
    /// never turns control on or off, never cuts the power,
    /// never leaves a hold after quitting, never lets a link or a schedule act, and never changes whether the
    /// battery is held while plugged in, so those eight stay as they are in `current`.
    public func imported(over current: BatteryPreferences) -> BatteryPreferences {
        var result = self
        result.enabled = current.enabled
        result.disconnectWhenHot = current.disconnectWhenHot
        result.allowLidClosed = current.allowLidClosed
        result.automaticDischarge = current.automaticDischarge
        result.hold80AfterQuit = current.hold80AfterQuit
        result.schedules = current.schedules
        result.controlLinks = current.controlLinks
        result.runOnCharger = current.runOnCharger
        return result
    }
}
