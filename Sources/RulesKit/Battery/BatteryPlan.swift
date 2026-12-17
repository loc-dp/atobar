import Foundation
import AtoCore
import SettingsKit

/// The steps of a calibration, in order.
public enum CalibrationPhase: Int, CaseIterable, Sendable {
    case chargeFull, dischargeLow, chargeAgain, hold, dischargeToLimit
}

/// What the user started, on top of the charge limit. Kept in memory only.
public enum BatteryActivity: Equatable, Sendable {
    case none, topUp, discharge
    case calibration(phase: CalibrationPhase, startedAt: Date, holdUntil: Date?)
}

/// Something that happened once and that the user should hear about.
public enum BatteryNotice: Equatable, Sendable {
    case calibrationDone, calibrationCancelled, calibrationTimedOut
    case helperStopped(BatteryPowerAfterStop)
    /// Something other than AtoBar turned the charger back on during a cut.
    case cutEndedElsewhere
    /// Step 2 of a calibration paused too often, or charged too much while paused. With the reason of the last
    /// pause.
    case calibrationInterrupted(BatteryPauseReason?)
    /// A scheduled calibration came due while the Mac was not plugged in.
    case scheduledCalibrationSkipped
}

/// Whether the charger powers the Mac after the helper stopped without being asked to.
public enum BatteryPowerAfterStop: Equatable, Sendable {
    /// Nothing had switched the charger off, or none is connected.
    case notAffected
    /// `battery-restore` confirmed it.
    case backOn
    /// The charger may still be switched off.
    case notConfirmed
}

/// What one check leaves for the next. A value, so tests can start anywhere.
public struct BatteryMemory: Equatable, Sendable {
    public var activity: BatteryActivity = .none
    public var isHot = false
    /// The percentage at which the heat cut began.
    public var heatCutStart: Int?
    /// A heat cut began and reached its floor. Cleared when the heat clears.
    public var heatCutUsed = false
    /// The lower ceiling heat has put in force, nil when it has not. Cleared when the heat clears.
    public var heatCeiling: Int?
    /// Sailing holds until the lower bound. nil until the battery was first judged.
    public var isSailingDown: Bool?
    /// The inhibit keys hold until 2 points below the ceiling.
    public var isInhibited = false
    /// When the current 100% step began.
    public var startCharge: Date?
    /// Set by a raised limit, the end of Sailing's hold and the end of heat.
    public var wantsStartCharge = false
    public var lastStartCharge: Date?
    /// Since when the battery is plugged in, well below the ceiling and not charging.
    public var idleSince: Date?
    /// Top Up has finished, so nothing drains the battery until the charger is unplugged.
    public var holdsFullUntilUnplugged = false
    /// An automatic discharge has begun and goes on until the limit, also after a pause.
    public var isDischargingAutomatically = false
    /// Set by the caller when the helper ended or refused a cut at its floor. The helper also says so when it
    /// cannot read the battery, so the next check compares it with the percentage and uses it up.
    public var helperReachedFloor = false
    /// A floor the helper has really reached. Waits for the next check with a readable percentage.
    public var reachedFloor: Int?
    /// When the helper last said so, true or not. Forgotten after the pause that follows.
    public var lastHelperFloor: Date?
    /// The floor it said so about, when that was believed. An automatic discharge to it waits for a while.
    public var refusedFloor: Int?
    /// It said so far above the floor, so no cut begins for a while.
    public var isHelperInTrouble = false
    /// The floor the last plan asked for, nil when it left the adapter on, and the percentage it saw.
    public var cutFloor: Int?
    public var cutPercent: Int?
    /// The last check saw the adapter cut.
    public var wasAdapterCut = false
    /// The last check at which the adapter was cut, or may have been until just before. macOS reports the
    /// charger late for a moment after it.
    public var lastCutSeen: Date?
    /// What the last check with a readable percentage found.
    public var isPluggedIn = false
    /// Checks in a row without a cable while `externalConnected` cannot be trusted.
    public var emptyCableReads = 0
    /// The last unplug that only the cable signal told, until macOS has confirmed or denied it.
    public var signalledUnplug: SignalledUnplug?
    /// The signal reported an unplug during a cut that was none, so it counts as missing from then on.
    public var distrustsCableSignal = false
    /// The adapter is on only to find out whether the cable is in.
    public var cableCheckStarted: Date?
    /// When the cut began or went on after the last cable check.
    public var lastCableCheck: Date?
    /// What interrupted step 2 of the calibration that runs. nil outside step 2.
    public var interruptions: CalibrationInterruptions?
    /// The percentage "Run on the charger" holds at, latched when the hold begins. nil when it does not hold.
    public var chargerHold: Int?

    public init() {}

    /// With the heat state that an unplug forgets, in case there was none.
    public struct SignalledUnplug: Equatable, Sendable {
        /// The last check at which the adapter was cut, or may have been.
        public var at: Date
        public var isHot: Bool
        public var heatCutStart: Int?
        public var heatCutUsed: Bool
        public var heatCeiling: Int?
    }
}

/// Each pause of step 2 lets the charger charge the battery that this step drains, so they are limited.
public struct CalibrationInterruptions: Equatable, Sendable {
    /// The calibration they belong to.
    public var startedAt: Date
    /// Pauses with the charger connected that stopped a running cut.
    public var count = 0
    /// Points the battery gained during pauses with the charger connected.
    public var gained = 0
    public var lastReason: BatteryPauseReason?
    /// The last check cut the adapter, for this step or for heat.
    public var wasCutting = false
    /// The percentage at the last check of a pause with the charger connected, nil outside one.
    public var pausePercent: Int?

    public init(startedAt: Date) {
        self.startedAt = startedAt
    }
}

/// Everything one check looks at.
public struct BatteryPlanInput: Sendable {
    public var reading: BatteryReading
    public var settings: BatteryPreferences
    public var capabilities: BatteryCapabilities
    /// The helper is current, the Mac is not going to sleep, and recovery is done.
    public var canUseHelper: Bool
    /// AtoBar's own cut, as the helper confirmed it.
    public var isAdapterCut: Bool
    public var now: Date
    /// What macOS's Optimized Battery Charging says, nil when it was not asked or cannot say.
    public var optimizedCharging: OptimizedCharging?

    public init(
        reading: BatteryReading,
        settings: BatteryPreferences,
        capabilities: BatteryCapabilities,
        canUseHelper: Bool,
        isAdapterCut: Bool,
        now: Date,
        optimizedCharging: OptimizedCharging? = nil
    ) {
        self.reading = reading
        self.settings = settings
        self.capabilities = capabilities
        self.canUseHelper = canUseHelper
        self.isAdapterCut = isAdapterCut
        self.now = now
        self.optimizedCharging = optimizedCharging
    }
}

/// The state the hardware should be in until the next check.
public struct BatteryPlan: Equatable, Sendable {
    /// 100 means no limit.
    public var ceiling: Int
    /// Only on Macs with an inhibit key.
    public var isInhibited = false
    /// Where the helper ends the cut. nil means the adapter is on.
    public var dischargeFloor: Int?
    public var allowsLidClosed = false
    public var keepsAwake = false
    /// Only the user's limit is in force, so a limit changed in System Settings may be adopted.
    public var isPlainLimit = false
    public var status: BatteryStatus
    public var recheckAfter: TimeInterval = BatteryPlanner.checkSeconds
    public var notices: [BatteryNotice] = []
}

/// Why a discharge or a calibration waits.
public enum BatteryPauseReason: Equatable, Sendable {
    case unplugged, hot, lidClosed, noTemperature, helper
}

/// What the Charging card says. A state the hardware should reach is worded differently from one the
/// reading or the helper has confirmed.
public enum BatteryStatus: Equatable, Sendable {
    /// The percentage cannot be read.
    case unknown
    case unplugged
    /// `holding` carries the battery's own percentage, which can be above or just below the limit.
    case charging(to: Int), holding(at: Int), waitingToCharge(to: Int)
    /// `from` is the limit, `to` the lower bound.
    case sailing(from: Int, to: Int)
    case topUp, fullUntilUnplugged
    /// "Run on the charger" holds the battery at this percentage, so the Mac runs from the adapter.
    case onCharger(at: Int)
    case discharging(to: Int)
    /// An Apple limit below the battery: macOS itself runs the Mac from the battery down to the limit, with
    /// no help from AtoBar. Never charging, and never while AtoBar cuts the adapter.
    case comingDown(to: Int)
    /// macOS's Optimized Battery Charging holds the battery below what is wanted, until the date when it says that it
    /// will charge. Only on an Apple limit, with the charger on and the battery not charging.
    case heldByOptimizedCharging(until: Date?)
    /// A discharge that waits.
    case paused(BatteryPauseReason)
    case calibrating(CalibrationPhase, paused: BatteryPauseReason?)
    /// Only when the reading says the battery is not charging.
    case hotChargingStopped
    /// Asked, not confirmed yet.
    case hotStopping
    /// The helper confirmed that the adapter is off.
    case hotPowerOff(to: Int)
    case hotCannotPause
}
