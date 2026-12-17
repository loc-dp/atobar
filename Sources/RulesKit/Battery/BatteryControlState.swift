import Foundation
import AtoCore
import SettingsKit
import SMCKit

/// Everything the controller reads and drives, so that tests and the demo can stand in for all of it.
public struct BatteryControlDependencies: Sendable {
    public var read: @Sendable () async -> BatteryReading
    public var capabilities: @Sendable () async -> BatteryCapabilities
    public var helperState: @Sendable () async -> HelperState
    public var limiter: ChargeLimiting
    public var session: BatterySessionControlling
    /// Runs `battery-restore`. True only when everything is back to normal.
    public var restoreHardware: @Sendable () async -> Bool
    /// Whether the Mac is set to never sleep, nil when that cannot be read.
    public var isSleepDisabled: @Sendable () -> Bool?
    public var marker: BatteryMarkerStore
    public var now: @Sendable () -> Date

    public init(
        read: @escaping @Sendable () async -> BatteryReading,
        capabilities: @escaping @Sendable () async -> BatteryCapabilities,
        helperState: @escaping @Sendable () async -> HelperState,
        limiter: ChargeLimiting,
        session: BatterySessionControlling,
        restoreHardware: @escaping @Sendable () async -> Bool,
        isSleepDisabled: @escaping @Sendable () -> Bool?,
        marker: BatteryMarkerStore,
        now: @escaping @Sendable () -> Date
    ) {
        self.read = read
        self.capabilities = capabilities
        self.helperState = helperState
        self.limiter = limiter
        self.session = session
        self.restoreHardware = restoreHardware
        self.isSleepDisabled = isSleepDisabled
        self.marker = marker
        self.now = now
    }

    public static func live() -> Self {
        let limiter = AppleChargeLimit()
        return Self(
            read: { BatteryReading.current() },
            capabilities: { await BatteryCapabilities.detect(limiter: limiter) },
            helperState: { await FanHelperInstaller.helperState() },
            limiter: limiter,
            session: BatterySessionClient(),
            restoreHardware: { await BatteryRecovery.restoreHardware() },
            isSleepDisabled: { SystemSleepSetting.isDisabled() },
            marker: BatteryMarkerStore(),
            now: { Date() }
        )
    }
}

extension BatteryHardware {
    func hasAll(of other: BatteryHardware) -> Bool {
        [\.canDischarge, \.canInhibitCharge, \.canCapCharge, \.hasHardware80, \.hasLED]
            .allSatisfy { (key: KeyPath<BatteryHardware, Bool>) in self[keyPath: key] || !other[keyPath: key] }
    }
}

public struct BatteryControlState: Equatable, Sendable {
    public enum Availability: Equatable, Sendable { case checking, unsupported, off, on }

    public enum Failure: Equatable, Sendable {
        case limitNotSet
        /// The helper is not there, or did not start. What `sudo` said is never shown.
        case helperNotStarted
        /// The helper stopped without being asked.
        case helperStopped
        /// The helper did not switch the charger off.
        case cutFailed
        /// The helper did not turn the charger back on.
        case chargerStuck
        /// The helper did not change the MagSafe light.
        case lightFailed
        case helperBusy
        /// Something else turned the charger back on during a cut, so there is none until the user acts.
        case cutEndedElsewhere
        /// Something AtoBar changed is not known to be put back yet, or could not be noted down.
        case recoveryIncomplete
        /// macOS did not accept the request to charge now past Optimized Battery Charging.
        case chargeNowRefused
        /// macOS did not change Optimized Battery Charging when the user asked.
        case optimizedChargingNotChanged
        /// macOS did not turn Optimized Battery Charging on when the user asked.
        case optimizedChargingNotTurnedOn
    }

    public var availability: Availability = .checking
    /// The user has asked for control and it is neither on yet nor refused. False while the notice waits for an
    /// answer.
    public var isTurningOn = false
    public var capabilities: BatteryCapabilities?
    /// nil until the helper was asked, which does not happen while nothing needs it. See `askHelper()`.
    public var helper: HelperState?
    /// The battery was read since control was turned on. Until then `percent` and `status` say nothing, while
    /// afterwards a missing percentage means that it cannot be read.
    public var hasReading = false
    public var percent: Int?
    /// macOS says that the battery charges.
    public var isCharging = false
    /// The user's limit, as this Mac applies it.
    public var limit: Int = BatteryPreferences().limit
    /// The listed values with the Apple limit, 20 to 100 with the Mac's own keys.
    public var limitChoices: [Int] = []
    public var status: BatteryStatus = .unknown
    /// What `status` needs from the charger is in force, as the last answer said: the Apple limit, or the hold of
    /// an open session on a Mac with its own keys. False while a write is under way and whenever one failed or was
    /// left out, whatever `failure` says. True when there is nothing to hold.
    public var isLimitConfirmed = false
    /// The ceiling the charger is held to, as the last answer confirmed it: nil until then, and 100 where nothing
    /// holds it back. It differs from `limit` while a Top Up or a calibration charges to full, while heat lowers
    /// it and while Sailing works between two bounds.
    public var ceiling: Int?
    public var activity: BatteryActivity = .none
    /// The helper confirmed that the adapter is off, and nothing has confirmed since that it is on.
    public var isAdapterPaused = false
    public var sailingLowerBound: Int?
    /// Why the user cannot start these now, nil when they can.
    public var topUpBlocker: BatteryPauseReason?
    public var dischargeBlocker: BatteryPauseReason?
    public var calibrationBlocker: BatteryPauseReason?
    public var failure: Failure?
    /// Whether macOS has Optimized Battery Charging on, nil while nothing has asked and where this macOS has no calls
    /// to read or change it. The card and the pane offer nothing then.
    public var optimizedChargingEnabled: Bool?
    /// AtoBar's own time format (Settings > Units), for the times the card names.
    public var usesTwelveHourClock = false

    public init() {}
}

extension BatteryControlState {
    /// The limit to put in history and charts: the ceiling the charger is known to hold, which is not the user's
    /// `limit` during a Top Up or a heat ceiling. nil while control is off, unsupported or still starting, while
    /// the ceiling is not confirmed, and for 100, which limits nothing.
    public var recordedChargeLimit: Int? {
        guard availability == .on, isLimitConfirmed, let ceiling, ceiling < 100 else { return nil }
        return ceiling
    }
}
