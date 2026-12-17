import Foundation
import AtoCore

/// A fan controller that ignores every write, so the fan card shows its controls without touching hardware.
/// `isAvailable` is false on a Mac without the helper.
public final class DemoFanControl: FanControlling, @unchecked Sendable {
    public let isAvailable: Bool

    public init(isAvailable: Bool = true) { self.isAvailable = isAvailable }

    public var lastError: String? { nil }

    public func setFanTargetRPM(fanIndex: Int, rpm: Double) {}
    public func restoreAutomaticFans(wait: Bool) {}
    public func refreshAvailability() {}
}
