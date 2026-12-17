import Foundation
import AtoCore
import SettingsKit
import SMCKit

/// Decides what the battery hardware should do. Pure: the time comes in with the input, and all it
/// remembers is in `memory`. The caller asks only while battery control is on.
public enum BatteryPlanner {
    static let checkSeconds: TimeInterval = 10
    static let startChargeCheckSeconds: TimeInterval = 2
    static let startChargeSeconds: TimeInterval = 60
    static let idleSeconds: TimeInterval = 120
    static let idleStartPauseSeconds: TimeInterval = 1_800
    /// Closer to the ceiling than this, a battery that does not charge is simply held.
    static let idlePoints = 5
    static let inhibitResumePoints = 2
    /// How far above the latch the battery may read before an Apple hold is raised.
    static let chargerRaisePoints = 2
    /// How far below zero the battery's current must be to count as delivering power, which leaves out the noise
    /// of a battery at rest.
    static let drainingCurrentMa = 50
    static let heatClearCelsius = 2.0
    public static let heatCutPoints = 10
    public static let heatCutLowestPercent = 30
    /// A battery below this is never called full, whatever macOS reports.
    static let fullPercent = 95
    /// The helper accepts no other floor.
    static let floorRange = BatteryCommand.floorRange
    static let automaticDischargePoints = 2
    public static let calibrationLowPercent = 15
    static let calibrationHoldSeconds: TimeInterval = 3_600
    static let calibrationSeconds: TimeInterval = 86_400
    /// Step 2 ends the calibration at its third interruption, or once its pauses have charged this many points.
    static let calibrationInterruptions = 3
    static let calibrationPauseGain = 20
    static let cableCheckEverySeconds: TimeInterval = 300
    /// How long after a cut macOS may still report no charger, with a margin: it took up to 2 s.
    static let adapterSettleSeconds: TimeInterval = 5
    /// How soon a charger that macOS reports again shows that the cable was never out.
    static let unplugDenialSeconds: TimeInterval = 10
    /// How far above its floor the helper may say that it got there. Farther up it cannot read the battery.
    static let helperFloorPoints = 3
    static let helperFloorPauseSeconds: TimeInterval = 300

    public static func plan(_ input: BatteryPlanInput, memory: inout BatteryMemory) -> BatteryPlan {
        let notices = endOverdueCalibration(now: input.now, memory: &memory)
            + endInterruptedCalibration(memory: &memory)
        judgeHelperFloor(input, memory: &memory)
        let wasCalibrating = isCalibrating(memory)
        // The plan wanted the cut to go on, so nobody but the helper can have ended it.
        let helperEndedCut = memory.wasAdapterCut && !input.isAdapterCut && memory.cutFloor != nil
        let cable = updateCable(input, memory: &memory)

        var plan = decide(input, cable: cable, helperEndedCut: helperEndedCut, memory: &memory)
        if case .heldByOptimizedCharging(let until) = heldByOptimizedCharging(plan, input, memory) {
            // A date that has passed says nothing: macOS is late, or has not updated it.
            plan.status = .heldByOptimizedCharging(until: until.flatMap { $0 > input.now ? $0 : nil })
        }
        // Before a short cable check, which is no pause.
        countInterruption(input, plan, cable: cable, memory: &memory)
        plan.notices = notices
        if wasCalibrating && !isCalibrating(memory) {
            // Nothing in `decide` ends a calibration except its last phase.
            plan.notices.append(.calibrationDone)
        }
        // These three look at what is wanted, so that a short cable check changes nothing about them.
        plan.isPlainLimit = isPlainLimit(plan, input, memory)
        plan.keepsAwake = isCalibrating(memory) && memory.isPluggedIn
        plan.allowsLidClosed = input.settings.allowLidClosed
            && (plan.dischargeFloor != nil || plan.keepsAwake)
        suspendCut(in: &plan, cable: cable, now: input.now, memory: &memory)

        memory.cutFloor = plan.dischargeFloor
        memory.cutPercent = plan.dischargeFloor == nil ? nil : input.reading.percent
        memory.wasAdapterCut = input.isAdapterCut
        return plan
    }

    /// Why the activity cannot start now, or nil. The buttons and the controller both ask this, with the
    /// memory of the last check. It does not cover a discharge with nothing to do, at a limit of 100 or with
    /// the battery at the limit already: that one ends at once.
    public static func blocker(
        for activity: BatteryActivity, _ input: BatteryPlanInput, memory: BatteryMemory
    ) -> BatteryPauseReason? {
        if activity == .none { return nil }
        if looksUnplugged(input, memory) { return .unplugged }
        var next = memory
        updateHeat(input, memory: &next)
        if next.isHot { return .hot }
        guard activity == .topUp else { return safetyPause(input) ?? (canCut(input, memory) ? nil : .helper) }
        if case .apple = input.capabilities.backend { return nil }
        return input.capabilities.backend == .direct && input.canUseHelper ? nil : .helper
    }

    /// The lower bound Sailing can use, or nil when it cannot run at this limit on this Mac.
    public static func sailingLowerBound(_ settings: BatteryPreferences, _ capabilities: BatteryCapabilities) -> Int? {
        guard let limit = capabilities.nearestLimit(to: settings.limit) else { return nil }
        let wanted = limit - settings.sailingDrop
        switch capabilities.backend {
        case .none:
            return nil
        case .apple(let limits):
            return limits.filter { $0 >= wanted && $0 < limit }.min()
        case .direct:
            let bound = max(BatteryPreferences.limitRange.lowerBound, wanted)
            return bound < limit ? bound : nil
        }
    }

    /// The lowest limit this Mac offers at which Sailing has room below it, nil where no limit leaves any.
    public static func lowestLimitForSailing(_ settings: BatteryPreferences, _ capabilities: BatteryCapabilities) -> Int? {
        let choices: [Int]
        switch capabilities.backend {
        case .apple(let limits): choices = limits.sorted()
        case .direct: choices = Array(BatteryPreferences.limitRange)
        case .none: return nil
        }
        return choices.first { limit in
            var trial = settings
            trial.limit = limit
            return sailingLowerBound(trial, capabilities) != nil
        }
    }

    // MARK: Priority

    /// The modes from the highest priority to the lowest. The first that applies makes the plan.
    private static func decide(
        _ input: BatteryPlanInput, cable: Cable, helperEndedCut: Bool, memory: inout BatteryMemory
    ) -> BatteryPlan {
        // First of all, because a failed registry read also reports no charger.
        guard let percent = input.reading.percent else { return unreadable(input, memory) }
        let check = Check(
            input: input,
            percent: percent,
            reachedFloor: memory.reachedFloor,
            helperEndedCut: helperEndedCut
        )
        memory.reachedFloor = nil
        if memory.activity != .none { memory.isDischargingAutomatically = false }
        guard cable != .unplugged else { return unplugged(check, memory: &memory) }
        guard input.capabilities.backend != .none else {
            memory.chargerHold = nil
            return BatteryPlan(ceiling: 100, status: limitStatus(check, isHeld: false))
        }
        updateHeat(input, memory: &memory)
        // Whatever takes over from the hold, it begins again from the percentage at the time.
        if memory.isHot || memory.activity != .none { memory.chargerHold = nil }
        if memory.isHot { return heatDuringActivity(check, memory: &memory) }
        if let plan = calibration(check, memory: &memory) { return plan }
        if let plan = topUp(check, memory: &memory) { return plan }
        if let plan = discharge(check, memory: &memory) { return plan }
        if let plan = chargerHold(check, memory: &memory) { return plan }
        if let plan = fullHold(check, memory: &memory) { return plan }
        if let plan = automaticDischarge(check, memory: &memory) { return plan }
        return sailing(check, memory: &memory) ?? limit(check, memory: &memory)
    }

    /// An input whose percentage is known.
    private struct Check {
        let input: BatteryPlanInput
        let percent: Int
        /// The user's limit, as this Mac can apply it.
        private(set) var limit: Int
        /// The floor that the helper's own reading reached.
        let reachedFloor: Int?
        /// The adapter is back although the last plan wanted it cut.
        let helperEndedCut: Bool

        init(input: BatteryPlanInput, percent: Int, reachedFloor: Int?, helperEndedCut: Bool) {
            self.input = input
            self.percent = percent
            self.reachedFloor = reachedFloor
            self.helperEndedCut = helperEndedCut
            limit = BatteryPlanner.userLimit(input)
        }

        var isCharging: Bool { input.reading.isCharging }

        /// The same check, with another limit.
        func withLimit(_ limit: Int) -> Check {
            var copy = self
            copy.limit = limit
            return copy
        }
    }

    private static func userLimit(_ input: BatteryPlanInput) -> Int {
        input.capabilities.nearestLimit(to: input.settings.limit) ?? 100
    }

    private static func usesInhibitKey(_ input: BatteryPlanInput) -> Bool {
        input.capabilities.backend == .direct && input.capabilities.hardware.canInhibitCharge
    }

    private static func isPlainLimit(_ plan: BatteryPlan, _ input: BatteryPlanInput, _ memory: BatteryMemory) -> Bool {
        input.capabilities.backend != .none
            && memory.activity == .none
            && !memory.isHot
            && !(input.settings.sailing && sailingLowerBound(input.settings, input.capabilities) != nil)
            && memory.startCharge == nil
            && memory.chargerHold == nil
            && plan.dischargeFloor == nil
            && !input.isAdapterCut
    }

    // MARK: Cable

    private enum Cable {
        case connected
        /// Not known yet. Everything goes on as if it were in, but the adapter stays on.
        case unsure
        case unplugged
    }

    private static func updateCable(_ input: BatteryPlanInput, memory: inout BatteryMemory) -> Cable {
        // A cut can begin and end between two checks, so one that was only asked for counts too: the adapter
        // may have been back for only a moment.
        if input.isAdapterCut || memory.cutFloor != nil { memory.lastCutSeen = input.now }
        // A failed registry read says nothing about the cable either.
        guard input.reading.percent != nil else { return memory.isPluggedIn ? .connected : .unplugged }
        checkSignalledUnplug(input, memory: &memory)
        let cable = judgeCable(input, memory: &memory)
        memory.isPluggedIn = cable != .unplugged
        return cable
    }

    /// `externalConnected` says nothing about the cable while the adapter is cut, and is late for a moment
    /// afterwards. Until then the cable signal decides, with two empty reads in a row. A Mac without that
    /// signal gets its adapter back for a moment every few minutes instead.
    private static func judgeCable(_ input: BatteryPlanInput, memory: inout BatteryMemory) -> Cable {
        let reading = input.reading
        let now = input.now
        memory.lastCutSeen = memory.lastCutSeen.map { notAfter(now, $0) }
        let isSettling = memory.lastCutSeen.map { now.timeIntervalSince($0) < adapterSettleSeconds } ?? false
        guard isSettling else {
            memory.lastCutSeen = nil
            memory.emptyCableReads = 0
            endCableCheck(memory: &memory)
            return reading.externalConnected ? .connected : .unplugged
        }
        if let isConnected = cableSignal(input, memory) {
            endCableCheck(memory: &memory)
            memory.emptyCableReads = isConnected ? 0 : memory.emptyCableReads + 1
            if memory.emptyCableReads >= 2 {
                rememberSignalledUnplug(memory: &memory)
                return .unplugged
            }
            return isConnected || input.isAdapterCut ? .connected : .unsure
        }
        memory.emptyCableReads = 0
        // During a check even a true is too early: it can be left over from the cut.
        if !input.isAdapterCut && (memory.cableCheckStarted != nil || !reading.externalConnected) { return .unsure }
        let last = notAfter(now, memory.lastCableCheck ?? now)
        memory.lastCableCheck = last
        let isDue = now.timeIntervalSince(last) >= cableCheckEverySeconds
        guard isDue || memory.cableCheckStarted != nil else { return .connected }
        // Begins anew as long as the adapter is still cut.
        memory.cableCheckStarted = now
        return .unsure
    }

    /// nil when this Mac has no signal, or one that has been wrong.
    private static func cableSignal(_ input: BatteryPlanInput, _ memory: BatteryMemory) -> Bool? {
        memory.distrustsCableSignal ? nil : input.reading.cableConnected
    }

    /// The answer of `judgeCable` for a question between two checks, which must not count an empty read twice.
    private static func looksUnplugged(_ input: BatteryPlanInput, _ memory: BatteryMemory) -> Bool {
        let elapsed = memory.lastCutSeen.map { input.now.timeIntervalSince($0) } ?? adapterSettleSeconds
        if input.isAdapterCut || memory.cutFloor != nil || elapsed < adapterSettleSeconds {
            return cableSignal(input, memory) != true && memory.emptyCableReads >= 2
        }
        return !input.reading.externalConnected
    }

    private static func rememberSignalledUnplug(memory: inout BatteryMemory) {
        // The heat state of the first time. Later ones find it forgotten.
        guard memory.signalledUnplug == nil, let seen = memory.lastCutSeen else { return }
        memory.signalledUnplug = BatteryMemory.SignalledUnplug(
            at: seen,
            isHot: memory.isHot,
            heatCutStart: memory.heatCutStart,
            heatCutUsed: memory.heatCutUsed,
            heatCeiling: memory.heatCeiling
        )
    }

    /// On some Macs the signal may read empty during a cut although the cable is in. macOS then reports the
    /// charger as soon as the adapter is back, and the signal is not used again. Plugging in again within
    /// those seconds looks the same, which costs no more than the slower cable check.
    private static func checkSignalledUnplug(_ input: BatteryPlanInput, memory: inout BatteryMemory) {
        guard var unplug = memory.signalledUnplug else { return }
        unplug.at = input.isAdapterCut ? input.now : notAfter(input.now, unplug.at)
        memory.signalledUnplug = unplug
        let elapsed = input.now.timeIntervalSince(unplug.at)
        guard !input.isAdapterCut, elapsed <= unplugDenialSeconds else {
            if !input.isAdapterCut { memory.signalledUnplug = nil }
            return
        }
        // Too early, the charger can be left over from the cut, unless the cable signal agrees.
        guard input.reading.externalConnected,
              elapsed >= adapterSettleSeconds || input.reading.cableConnected == true else { return }
        memory.signalledUnplug = nil
        memory.distrustsCableSignal = true
        // Nothing was unplugged, so the points of a heat cut are not given out again.
        memory.isHot = unplug.isHot
        memory.heatCutStart = unplug.heatCutStart
        memory.heatCutUsed = unplug.heatCutUsed
        memory.heatCeiling = unplug.heatCeiling
    }

    private static func endCableCheck(memory: inout BatteryMemory) {
        memory.cableCheckStarted = nil
        memory.lastCableCheck = nil
    }

    /// Takes the cut out of the plan while the cable is in doubt, and has the next check come in time.
    private static func suspendCut(in plan: inout BatteryPlan, cable: Cable, now: Date, memory: inout BatteryMemory) {
        if plan.dischargeFloor == nil {
            endCableCheck(memory: &memory)
        } else if cable != .unsure {
            // The minutes to the next cable check count from here.
            memory.lastCableCheck = memory.lastCableCheck ?? now
        }
        // After a signalled unplug nothing is cut either, and the next check comes soon, so that macOS can
        // deny it.
        let isEarly = memory.lastCutSeen.map { now.timeIntervalSince($0) < adapterSettleSeconds } ?? false
        guard cable == .unsure || (memory.signalledUnplug != nil && isEarly) else { return }
        plan.dischargeFloor = nil
        let elapsed = memory.lastCutSeen.map { now.timeIntervalSince($0) } ?? 0
        // Not below a second, in case a timer fires a little early.
        plan.recheckAfter = min(plan.recheckAfter, max(1, adapterSettleSeconds - elapsed))
    }

    // MARK: No percentage, no charger

    /// Without a percentage nothing may drain the battery, and nothing is forgotten: one failed read must
    /// not end a Top Up. An inhibit that was on and a ceiling that heat lowered stay, since letting go could
    /// charge a full or hot battery unseen.
    private static func unreadable(_ input: BatteryPlanInput, _ memory: BatteryMemory) -> BatteryPlan {
        let isHot = memory.isHot && input.settings.heatProtection
        // The hold's level, when one is latched: the user's limit could be below the battery and drain it.
        let limit = input.settings.runOnCharger ? (memory.chargerHold ?? userLimit(input)) : userLimit(input)
        return BatteryPlan(
            ceiling: isHot ? min(limit, memory.heatCeiling ?? limit) : limit,
            isInhibited: usesInhibitKey(input) && (memory.isInhibited || isHot),
            status: .unknown
        )
    }

    private static func unplugged(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan {
        if memory.activity == .topUp || memory.activity == .discharge { memory.activity = .none }
        restartHold(memory: &memory)
        memory.isDischargingAutomatically = false
        memory.holdsFullUntilUnplugged = false
        memory.chargerHold = nil
        memory.isHot = false
        forgetHeat(memory: &memory)
        endStartCharge(memory: &memory)
        return BatteryPlan(
            ceiling: check.limit,
            isInhibited: updateInhibit(check, memory: &memory),
            status: calibrationPhase(memory).map { .calibrating($0, paused: .unplugged) } ?? .unplugged
        )
    }

    // MARK: Heat

    /// Without a believable temperature the last answer stays.
    private static func updateHeat(_ input: BatteryPlanInput, memory: inout BatteryMemory) {
        let wasHot = memory.isHot
        let threshold = Double(input.settings.heatThresholdCelsius)
        if !input.settings.heatProtection {
            memory.isHot = false
        } else if let temperature = input.reading.temperatureCelsius {
            if temperature >= threshold {
                memory.isHot = true
            } else if temperature < threshold - heatClearCelsius {
                memory.isHot = false
            }
        }
        if wasHot && !memory.isHot {
            forgetHeat(memory: &memory)
            memory.wantsStartCharge = true
        }
    }

    private static func forgetHeat(memory: inout BatteryMemory) {
        memory.heatCeiling = nil
        memory.heatCutStart = nil
        memory.heatCutUsed = false
    }

    /// Heat decides alone what the hardware does. An activity waits and the status says so.
    private static func heatDuringActivity(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan {
        restartHold(memory: &memory)
        var plan = heat(check, memory: &memory)
        if let phase = calibrationPhase(memory) {
            plan.status = .calibrating(phase, paused: .hot)
        } else if memory.activity == .discharge, plan.dischargeFloor == nil, !check.isCharging {
            plan.status = .paused(.hot)
        }
        return plan
    }

    private static func heat(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan {
        endStartCharge(memory: &memory)
        switch check.input.capabilities.backend {
        case .apple(let limits):
            // The lowest limit macOS offers, normally 80, stops the charge only from there up.
            if let lowest = limits.min(), check.percent >= lowest {
                memory.heatCeiling = lowest
                return BatteryPlan(ceiling: lowest, status: hotStatus(check))
            }
            memory.heatCeiling = nil
            return heatCut(check, memory: &memory)
                ?? BatteryPlan(ceiling: check.limit, status: .hotCannotPause)
        case .direct, .none:
            return directHeat(check, memory: &memory)
        }
    }

    private static func directHeat(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan {
        // Without the helper nothing can be written.
        let canWrite = check.input.canUseHelper
        if usesInhibitKey(check.input) {
            return BatteryPlan(
                ceiling: check.limit,
                isInhibited: true,
                status: canWrite ? hotStatus(check) : .hotCannotPause
            )
        }
        // Where the battery was when the heat began, and never above the user's limit. Remembered, because
        // a cap that followed the percentage would climb with a battery that still charges a little.
        let began = memory.heatCeiling ?? max(BatteryPreferences.limitRange.lowerBound, check.percent)
        let ceiling = min(check.limit, began)
        memory.heatCeiling = ceiling
        // A cap stops the charge only from there up.
        let canStop = canWrite && check.percent >= ceiling
        return BatteryPlan(ceiling: ceiling, status: canStop ? hotStatus(check) : .hotCannotPause)
    }

    private static func hotStatus(_ check: Check) -> BatteryStatus {
        check.isCharging ? .hotStopping : .hotChargingStopped
    }

    /// Runs the Mac from the battery for a few points where no limit can stop the charge. nil when that is
    /// not allowed or the points are used up.
    private static func heatCut(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        let input = check.input
        // One that runs goes on without a believable temperature, but none begins or resumes.
        let isRunning = input.isAdapterCut && memory.cutFloor != nil
        guard input.settings.disconnectWhenHot,
              canCut(input, memory),
              !memory.heatCutUsed,
              !input.reading.isLidClosed || input.settings.allowLidClosed,
              isRunning || input.reading.temperatureCelsius != nil else { return nil }
        let start = memory.heatCutStart ?? check.percent
        let floor = max(heatCutLowestPercent, start - heatCutPoints)
        guard !hasReached(floor, check, memory) else {
            // At 30% or below no cut began, so there is none to use up.
            memory.heatCutUsed = memory.heatCutStart != nil
            return nil
        }
        memory.heatCutStart = start
        return BatteryPlan(
            ceiling: check.limit,
            dischargeFloor: floor,
            status: input.isAdapterCut ? .hotPowerOff(to: floor) : .hotStopping
        )
    }

    // MARK: Top Up

    private static func topUp(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        guard memory.activity == .topUp else { return nil }
        if isFull(check) {
            memory.activity = .none
            memory.holdsFullUntilUnplugged = true
            // The battery went past the limit, so Sailing judges it anew.
            memory.isSailingDown = nil
            return nil
        }
        endStartCharge(memory: &memory)
        // The ceiling is at 100 already, which is all a start-charge step does.
        memory.wantsStartCharge = false
        memory.isInhibited = false
        return BatteryPlan(ceiling: 100, status: .topUp)
    }

    /// macOS's own flag counts only well above the limit, because it may also be set while macOS holds the
    /// battery there. At a limit of 100 macOS holds at none of its own.
    private static func isFull(_ check: Check) -> Bool {
        let held = check.limit >= 100 ? fullPercent : max(check.limit, fullPercent)
        return check.percent >= 100 || (check.input.reading.isFullyCharged && check.percent > held)
    }

    /// After Top Up: the limit is back, but nothing takes the battery down to it. Once at the limit there is
    /// nothing left to keep full, so the other modes go on from there. At a limit of 100 that never comes.
    private static func fullHold(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        guard memory.holdsFullUntilUnplugged, check.percent > check.limit || check.limit >= 100 else { return nil }
        var plan = limit(check, memory: &memory)
        if check.percent >= fullPercent {
            plan.status = .fullUntilUnplugged
        } else if !check.isCharging {
            plan.status = drainsToLimit(check) ? .comingDown(to: check.limit) : .holding(at: check.percent)
        }
        return plan
    }

    // MARK: Run on the charger

    /// With the switch on, the cable in and nothing else running, holds the battery where it will not drain,
    /// so the Mac runs from the adapter. It takes the place of the user's limit and of Sailing. The level is
    /// latched when the hold begins, so that a battery that sags a point is not held at a lower level than
    /// the one macOS or the keys already keep. On Apple limits it rises with a battery that passes it by two points, and it never falls.
    private static func chargerHold(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        guard check.input.settings.runOnCharger else {
            memory.chargerHold = nil
            return nil
        }
        if let latch = memory.chargerHold {
            // Only an Apple limit below the battery makes macOS drain it. A point over is what macOS may show
            // while it holds and costs 1% at most, so the latch rises from two points. A cap or an inhibit
            // below the percentage only stops charging, so the direct latch stays.
            if case .apple = check.input.capabilities.backend, check.percent >= latch + chargerRaisePoints {
                memory.chargerHold = chargerLevel(check)
            }
        } else {
            memory.chargerHold = chargerLevel(check)
        }
        guard let level = memory.chargerHold else { return nil }
        memory.isSailingDown = nil
        memory.isDischargingAutomatically = false
        memory.holdsFullUntilUnplugged = false
        var plan = limit(check.withLimit(level), memory: &memory)
        // The start-charge step reports its own status.
        if memory.startCharge == nil, !check.isCharging {
            plan.status = .onCharger(at: check.percent)
        }
        return plan
    }

    /// Apple: the lowest limit at or above the percentage, because the one below would make macOS drain the
    /// battery to it. Direct: the percentage itself.
    private static func chargerLevel(_ check: Check) -> Int? {
        switch check.input.capabilities.backend {
        case .apple(let limits):
            return limits.filter { $0 >= check.percent }.min() ?? 100
        case .direct:
            let range = BatteryCommand.capRange
            return min(max(check.percent, range.lowerBound), range.upperBound)
        case .none:
            return nil
        }
    }

    // MARK: Discharge

    /// Why a cut or a calibration must wait, apart from heat and the cable.
    private static func safetyPause(_ input: BatteryPlanInput) -> BatteryPauseReason? {
        if input.reading.isLidClosed && !input.settings.allowLidClosed { return .lidClosed }
        if input.reading.temperatureCelsius == nil { return .noTemperature }
        return nil
    }

    private static func canCut(_ input: BatteryPlanInput, _ memory: BatteryMemory) -> Bool {
        input.canUseHelper
            && input.capabilities.hardware.canDischarge
            && input.capabilities.backend != .none
            && !memory.isHelperInTrouble
    }

    private static func cutFloor(for target: Int) -> Int {
        min(max(target, floorRange.lowerBound), floorRange.upperBound)
    }

    /// Decides whether the helper is at the floor the last plan asked for, or cannot read the battery. Either
    /// way it would refuse the same cut again, so there is a pause.
    private static func judgeHelperFloor(_ input: BatteryPlanInput, memory: inout BatteryMemory) {
        if let last = memory.lastHelperFloor {
            let since = notAfter(input.now, last)
            let isOver = input.now.timeIntervalSince(since) >= helperFloorPauseSeconds
            memory.lastHelperFloor = isOver ? nil : since
            if isOver {
                memory.refusedFloor = nil
                memory.isHelperInTrouble = false
            }
        }
        guard memory.helperReachedFloor else { return }
        memory.helperReachedFloor = false
        guard let floor = memory.cutFloor, let percent = input.reading.percent ?? memory.cutPercent else { return }
        memory.lastHelperFloor = input.now
        if percent <= floor + helperFloorPoints {
            memory.reachedFloor = floor
            memory.refusedFloor = floor
        } else {
            memory.refusedFloor = nil
            memory.isHelperInTrouble = true
        }
    }

    /// The helper watches the same floor with its own reading, which can be lower than ours. Once it has let
    /// go at the floor of the last plan, asking again would only be refused.
    private static func hasReached(_ target: Int, _ check: Check, _ memory: BatteryMemory) -> Bool {
        if check.percent <= target { return true }
        let floor = cutFloor(for: target)
        if check.reachedFloor == floor { return true }
        return check.helperEndedCut && memory.cutFloor == floor && check.percent <= target + 1
    }

    private static func discharge(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        guard memory.activity == .discharge else { return nil }
        guard check.limit < 100, !hasReached(check.limit, check, memory) else {
            memory.activity = .none
            return nil
        }
        memory.holdsFullUntilUnplugged = false
        return drainToLimit(check, memory: &memory)
    }

    /// Starts a little above the limit, so that it does not begin again for every point the battery gains.
    /// After a Top Up it has nothing to drain: `fullHold` comes first and keeps everything above the limit.
    private static func automaticDischarge(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        // Where the helper has just said that it is at this floor, it would only say so again.
        let isRefused = memory.lastHelperFloor != nil && memory.refusedFloor == cutFloor(for: check.limit)
        guard check.input.settings.automaticDischarge,
              check.input.capabilities.hardware.canDischarge,
              check.limit < 100,
              !isRefused,
              !hasReached(check.limit, check, memory) else {
            memory.isDischargingAutomatically = false
            return nil
        }
        guard memory.isDischargingAutomatically || check.percent >= check.limit + automaticDischargePoints else {
            return nil
        }
        let plan = drainToLimit(check, memory: &memory)
        if plan.dischargeFloor != nil { memory.isDischargingAutomatically = true }
        return plan
    }

    /// The user's limit stays in force, so that a lost session cannot charge past it.
    private static func drainToLimit(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan {
        endStartCharge(memory: &memory)
        memory.wantsStartCharge = false
        // Above the limit Sailing holds, and it goes on holding from the limit down.
        memory.isSailingDown = true
        let reason = safetyPause(check.input) ?? (canCut(check.input, memory) ? nil : .helper)
        return BatteryPlan(
            ceiling: check.limit,
            isInhibited: updateInhibit(check, memory: &memory),
            dischargeFloor: reason == nil ? cutFloor(for: check.limit) : nil,
            status: reason.map { .paused($0) } ?? .discharging(to: check.limit)
        )
    }

    // MARK: Calibration

    private static func calibrationPhase(_ memory: BatteryMemory) -> CalibrationPhase? {
        guard case .calibration(let phase, _, _) = memory.activity else { return nil }
        return phase
    }

    private static func isCalibrating(_ memory: BatteryMemory) -> Bool {
        calibrationPhase(memory) != nil
    }

    /// The day runs on whatever the calibration waits for, also while nothing can be read.
    private static func endOverdueCalibration(now: Date, memory: inout BatteryMemory) -> [BatteryNotice] {
        guard case .calibration(let phase, let startedAt, let holdUntil) = memory.activity else { return [] }
        let began = notAfter(now, startedAt)
        guard now.timeIntervalSince(began) >= calibrationSeconds else {
            memory.activity = .calibration(phase: phase, startedAt: began, holdUntil: holdUntil)
            return []
        }
        memory.activity = .none
        return [.calibrationTimedOut]
    }

    /// The check after step 2 was interrupted too often, or charged too much meanwhile. Before the plan, like the
    /// end of the day, so that the limit is back in force at once.
    private static func endInterruptedCalibration(memory: inout BatteryMemory) -> [BatteryNotice] {
        guard case .calibration(.dischargeLow, let startedAt, _) = memory.activity,
              let record = memory.interruptions, record.startedAt == startedAt,
              record.count >= calibrationInterruptions || record.gained >= calibrationPauseGain else { return [] }
        memory.activity = .none
        memory.interruptions = nil
        return [.calibrationInterrupted(record.lastReason)]
    }

    /// A pause of step 2 counts when it stops a running cut while the charger is connected. A heat cut drains as
    /// well, so only its end does. Without a percentage nothing is known, and nothing changes.
    private static func countInterruption(
        _ input: BatteryPlanInput, _ plan: BatteryPlan, cable: Cable, memory: inout BatteryMemory
    ) {
        guard case .calibration(.dischargeLow, let startedAt, _) = memory.activity else {
            memory.interruptions = nil
            return
        }
        var record = memory.interruptions.flatMap { $0.startedAt == startedAt ? $0 : nil }
            ?? CalibrationInterruptions(startedAt: startedAt)
        defer { memory.interruptions = record }
        guard let percent = input.reading.percent else { return }
        let isCutting = plan.dischargeFloor != nil
        var reason: BatteryPauseReason?
        if !isCutting, cable != .unplugged, case .calibrating(_, paused: let paused?) = plan.status, paused != .unplugged {
            reason = paused
        }
        if let reason {
            if record.wasCutting { record.count += 1 }
            record.lastReason = reason
            if let last = record.pausePercent, percent > last { record.gained += percent - last }
            record.pausePercent = percent
        } else {
            record.pausePercent = nil
        }
        record.wasCutting = isCutting
    }

    /// The hour counts only without a break.
    private static func restartHold(memory: inout BatteryMemory) {
        guard case .calibration(let phase, let startedAt, _) = memory.activity else { return }
        memory.activity = .calibration(phase: phase, startedAt: startedAt, holdUntil: nil)
    }

    /// nil when there is none, or when its last phase has just ended.
    private static func calibration(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        guard case .calibration(var phase, let startedAt, var holdUntil) = memory.activity else { return nil }
        memory.holdsFullUntilUnplugged = false
        endStartCharge(memory: &memory)
        memory.wantsStartCharge = false

        let pause = safetyPause(check.input)
        if pause != nil {
            holdUntil = nil
        } else {
            while true {
                holdUntil = phase == .hold ? holdEnd(holdUntil, check) : nil
                guard isDone(phase, holdUntil: holdUntil, check, memory) else { break }
                guard let next = CalibrationPhase(rawValue: phase.rawValue + 1) else {
                    memory.activity = .none
                    return nil
                }
                phase = next
            }
        }
        memory.activity = .calibration(phase: phase, startedAt: startedAt, holdUntil: holdUntil)

        if phase == .dischargeToLimit {
            var plan = drainToLimit(check, memory: &memory)
            if case .paused(let reason) = plan.status {
                plan.status = .calibrating(phase, paused: reason)
            } else {
                plan.status = .calibrating(phase, paused: nil)
            }
            return plan
        }
        // It can end at any percentage, so Sailing judges the battery anew afterwards.
        memory.isSailingDown = nil
        let cuts = phase == .dischargeLow
        let reason = pause ?? (cuts && !canCut(check.input, memory) ? .helper : nil)
        if cuts, let reason {
            // The charger is on meanwhile and must not charge the battery that this step drains, so the user's
            // limit holds as it would without a calibration.
            return BatteryPlan(
                ceiling: check.limit,
                isInhibited: updateInhibit(check, memory: &memory),
                status: .calibrating(phase, paused: reason)
            )
        }
        memory.isInhibited = false
        return BatteryPlan(
            ceiling: 100,
            dischargeFloor: cuts && reason == nil ? calibrationLowPercent : nil,
            status: .calibrating(phase, paused: reason)
        )
    }

    private static func isDone(
        _ phase: CalibrationPhase, holdUntil: Date?, _ check: Check, _ memory: BatteryMemory
    ) -> Bool {
        switch phase {
        case .chargeFull, .chargeAgain: return isFull(check)
        case .dischargeLow: return hasReached(calibrationLowPercent, check, memory)
        case .hold: return holdUntil.map { check.input.now >= $0 } ?? false
        case .dischargeToLimit: return check.limit >= 100 || hasReached(check.limit, check, memory)
        }
    }

    /// The hour begins when the battery is full. A full battery loses a few points while plugged in, which
    /// does not interrupt it. There is never more than an hour to go, also when the clock was set back.
    private static func holdEnd(_ holdUntil: Date?, _ check: Check) -> Date? {
        let latest = check.input.now.addingTimeInterval(calibrationHoldSeconds)
        guard let holdUntil else { return isFull(check) ? latest : nil }
        return check.percent >= fullPercent ? min(holdUntil, latest) : nil
    }

    // MARK: Sailing

    /// nil when Sailing is off, cannot run at this limit, or is on its way up to the limit.
    private static func sailing(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan? {
        guard check.input.settings.sailing,
              let lower = sailingLowerBound(check.input.settings, check.input.capabilities) else {
            memory.isSailingDown = nil
            return nil
        }
        if check.percent >= check.limit {
            memory.isSailingDown = true
        } else if check.percent <= lower {
            // Asked for once. A start that fails is tried again by the idle rule, which waits in between.
            if memory.isSailingDown != false { memory.wantsStartCharge = true }
            memory.isSailingDown = false
        } else if memory.isSailingDown == nil {
            memory.isSailingDown = true
        }
        guard memory.isSailingDown == true else { return nil }
        endStartCharge(memory: &memory)
        memory.wantsStartCharge = false
        let inhibits = usesInhibitKey(check.input)
        memory.isInhibited = inhibits
        return BatteryPlan(
            ceiling: inhibits ? check.limit : lower,
            isInhibited: inhibits,
            status: check.isCharging ? .charging(to: check.limit) : .sailing(from: check.limit, to: lower)
        )
    }

    // MARK: Limit

    private static func limit(_ check: Check, memory: inout BatteryMemory) -> BatteryPlan {
        if runsStartCharge(check, memory: &memory) {
            return BatteryPlan(
                ceiling: 100,
                status: .waitingToCharge(to: check.limit),
                recheckAfter: startChargeCheckSeconds
            )
        }
        let isInhibited = updateInhibit(check, memory: &memory)
        return BatteryPlan(
            ceiling: check.limit,
            isInhibited: isInhibited,
            status: limitStatus(check, isHeld: isInhibited)
        )
    }

    /// The keys hold at the ceiling and let go 2 points below it, so charging does not flicker.
    private static func updateInhibit(_ check: Check, memory: inout BatteryMemory) -> Bool {
        if !usesInhibitKey(check.input) || check.limit >= 100 || check.percent <= check.limit - inhibitResumePoints {
            memory.isInhibited = false
        } else if check.percent >= check.limit {
            memory.isInhibited = true
        }
        return memory.isInhibited
    }

    /// Whether macOS runs the Mac from the battery to reach the Apple limit: the limit is below the battery, the
    /// charger is connected, AtoBar has not cut it, and the battery is measured delivering power. A point over is
    /// what macOS shows while it holds, so the battery must be two points over. On a direct Mac a cap or an
    /// inhibit below the percentage only stops charging, so this is false there. Without a current in the reading
    /// nothing is claimed: some Macs and versions of macOS only stop charging at the Apple limit.
    private static func drainsToLimit(_ check: Check) -> Bool {
        guard case .apple = check.input.capabilities.backend, !check.input.isAdapterCut, !check.isCharging,
              let current = check.input.reading.batteryCurrentMa, current <= -drainingCurrentMa else {
            return false
        }
        return check.limit < 100 && check.percent >= check.limit + chargerRaisePoints
    }

    private static func limitStatus(_ check: Check, isHeld: Bool) -> BatteryStatus {
        if check.isCharging { return .charging(to: check.limit) }
        if drainsToLimit(check) { return .comingDown(to: check.limit) }
        if isHeld || check.percent > check.limit - idlePoints { return .holding(at: check.percent) }
        return .waitingToCharge(to: check.limit)
    }

    // MARK: Optimized Battery Charging

    /// The status when macOS's Optimized Battery Charging is why the battery does not charge: it holds the battery
    /// below the ceiling this plan wants, while the charger is on and nothing else keeps the battery from charging.
    /// Only the statuses that wait for a charge are replaced, so the limit and every activity go on as planned. nil
    /// when macOS does not say, and with the battery at or above the ceiling, where nothing is held back.
    private static func heldByOptimizedCharging(
        _ plan: BatteryPlan, _ input: BatteryPlanInput, _ memory: BatteryMemory
    ) -> BatteryStatus? {
        guard case .apple = input.capabilities.backend,
              let held = input.optimizedCharging, held.isEngaged,
              let percent = input.reading.percent, percent < plan.ceiling,
              !input.reading.isCharging, !input.isAdapterCut, !memory.isHot, plan.dischargeFloor == nil
        else { return nil }
        switch plan.status {
        case .waitingToCharge, .topUp, .calibrating(.chargeFull, paused: nil), .calibrating(.chargeAgain, paused: nil):
            return .heldByOptimizedCharging(until: held.until)
        default:
            return nil
        }
    }

    // MARK: Start-charge step

    /// Below the Apple limit macOS may hold instead of charging. Setting 100 for a moment starts the charge.
    /// True while that step runs.
    private static func runsStartCharge(_ check: Check, memory: inout BatteryMemory) -> Bool {
        let now = check.input.now
        // At a limit of 100 the step would change nothing.
        guard case .apple = check.input.capabilities.backend,
              !check.isCharging, check.percent < check.limit, check.limit < 100 else {
            endStartCharge(memory: &memory)
            memory.wantsStartCharge = false
            return false
        }
        if let began = memory.startCharge {
            // A request made meanwhile is what this step already does.
            memory.wantsStartCharge = false
            if !hasPassed(startChargeSeconds, since: began, now: now) { return true }
            endStartCharge(memory: &memory)
            return false
        }
        // With the adapter cut the battery cannot charge: that is not idling, and a request waits.
        if check.input.isAdapterCut {
            memory.idleSince = nil
            return false
        }
        if check.percent <= check.limit - idlePoints {
            memory.idleSince = memory.idleSince ?? now
        } else {
            memory.idleSince = nil
        }
        let isIdle = memory.idleSince.map { hasPassed(idleSeconds, since: $0, now: now) } ?? false
        let mayRepeat = memory.lastStartCharge.map { hasPassed(idleStartPauseSeconds, since: $0, now: now) } ?? true
        guard memory.wantsStartCharge || (isIdle && mayRepeat) else { return false }
        memory.wantsStartCharge = false
        memory.idleSince = nil
        memory.startCharge = now
        memory.lastStartCharge = now
        return true
    }

    private static func endStartCharge(memory: inout BatteryMemory) {
        memory.startCharge = nil
        memory.idleSince = nil
    }

    /// `date`, or `now` when the clock was set back past it. Counting on from there, a step outlasts its time
    /// by less than the clock jumped.
    private static func notAfter(_ now: Date, _ date: Date) -> Date {
        min(now, date)
    }

    /// Also true when the clock was set back past `date`, so that no step can outlast its time.
    private static func hasPassed(_ seconds: TimeInterval, since date: Date, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(date)
        return elapsed < 0 || elapsed >= seconds
    }
}
