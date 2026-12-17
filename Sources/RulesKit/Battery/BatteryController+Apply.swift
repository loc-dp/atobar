import Foundation
import AtoCore
import SettingsKit
import SMCKit

/// Carrying out a plan, and undoing what was carried out.
extension BatteryController {
    // MARK: Applying

    /// Less risk first: the adapter on, and what allowed it to be off with the lid closed. The cut comes last.
    func apply(_ plan: BatteryPlan, found: Int?, _ epoch: Int) async throws {
        guard let capabilities else { return }
        let planned = memory.activity
        if plan.dischargeFloor == nil {
            mustRepeatCut = false
            try await turnAdapterOn(epoch)
        }
        // From what is confirmed, because sleep or the helper may have ended the cut.
        if plan.dischargeFloor == nil || !memory.isPluggedIn {
            announcePause(actuator.held.mayBeCut && memory.isPluggedIn)
        }
        if !plan.allowsLidClosed, actuator.held.isSessionOpen, actuator.held.allowsLidClosed != false {
            _ = try await command(epoch) { await $0.forbidLidClosed() }
        }

        if case .apple(let limits) = capabilities.backend {
            try await applyAppleLimit(plan, found: found, limits: limits, epoch)
        } else {
            try await applyDirectLimit(plan, capabilities.hardware, epoch)
        }
        let led = try await applyLED(capabilities.hardware, epoch)
        try await applyHold(epoch)

        if plan.allowsLidClosed, actuator.held.allowsLidClosed != true, canUseSession {
            _ = try await command(epoch) { await $0.allowLidClosed() }
        }
        if let floor = plan.dischargeFloor { try await applyCut(floor, planned: planned, epoch) }

        let held = actuator.held
        let needsSession = !isRemovingHelper && (
            plan.dischargeFloor != nil || held.mayBeCut || memory.cableCheckStarted != nil
                || plan.allowsLidClosed || led != .system || limitsDirectly(plan)
        )
        if !needsSession, held.isSessionOpen {
            if try await !step(epoch, { await $0.close() }) { tryLeftSoon() }
            isAdapterStuck = false
            try await retryWhatIsLeft(epoch)
            announcePause(actuator.held.mayBeCut && memory.isPluggedIn)
        }
        holdActivitiesNeeded(by: plan)
    }

    private func holdActivitiesNeeded(by plan: BatteryPlan) {
        var wanted: ProcessInfo.ActivityOptions = []
        // A ceiling above the user's limit has to come down in time as well.
        let isCeilingRaised = plan.ceiling > capabilities?.nearestLimit(to: preferences.limit) ?? 100
        if actuator.held.isSessionOpen || isCeilingRaised { wanted.insert(.userInitiatedAllowingIdleSystemSleep) }
        if plan.keepsAwake { wanted.insert(.idleSystemSleepDisabled) }
        holdActivities(wanted)
    }

    /// Sends one command and deals with what has nothing to do with the command itself.
    private func command(
        _ epoch: Int, _ body: @escaping @Sendable (BatteryActuator) async -> BatteryActuator.Answer
    ) async throws -> BatteryActuator.Answer {
        let answer = try await step(epoch, body)
        switch answer {
        case .lost:
            try await settleLostSession(epoch)
            wantsAnotherCheck = true
            throw Halted()
        case .busy:
            pauseSessions(for: Self.busySeconds)
            isHelperBusy = true
        case .unavailable:
            isHelperBusy = false
            pauseSessions(for: Self.retrySeconds)
            mustAskHelper = true
        case .done, .refused:
            isHelperBusy = false
        case .notMarked, .skipped:
            break
        }
        return answer
    }

    // MARK: Limit

    private func applyAppleLimit(_ plan: BatteryPlan, found: Int?, limits: [Int], _ epoch: Int) async throws {
        guard try await !adopt(found, plan, limits, epoch) else { return }
        let ceiling = plan.ceiling
        let own = capabilities?.nearestLimit(to: preferences.limit) ?? ceiling
        let held = actuator.held
        let result: BatteryActuator.LimitResult
        if found.map({ $0 != ceiling }) ?? (held.appleLimit != ceiling) {
            result = try await step(epoch) { await $0.setLimit(ceiling, own: own, found: found) }
            if result == .done { foundLimit = nil }
        } else if held.appleLimit != ceiling || held.marker.limitToRestore != (ceiling == own ? nil : own) {
            result = try await step(epoch) { $0.confirmLimit(ceiling, own: own) }
        } else {
            result = .done
        }
        limitFailed = result == .failed
        // Not even an attempt was made, so nothing is on its way.
        if result == .notMarked { cannotStopHeat() }
    }

    /// True when the limit is to be left alone: it was changed in System Settings while only the user's limit
    /// was in force. The second check in a row that reads the same takes it over.
    private func adopt(_ found: Int?, _ plan: BatteryPlan, _ limits: [Int], _ epoch: Int) async throws -> Bool {
        let ours = actuator.held.appleLimit
        guard plan.isPlainLimit, let found, let ours, found != ours, ours == plan.ceiling, limits.contains(found) else {
            foreignLimit = nil
            return false
        }
        guard foreignLimit == found else {
            foreignLimit = found
            return true
        }
        foreignLimit = nil
        // The marker and the setting belong together, also when the Mac goes to sleep right now. So the setting
        // does not wait for the marker, and what sleep does comes after both.
        let adoption = actuator.run { $0.adoptLimit(found) }
        let before = preferences.limit
        settingsStore.settings.battery.limit = found
        // The user did not change this one here.
        seenSettings?.limit = found
        if await adoption.value {
            wantsAnotherCheck = true
        } else if preferences.limit == found {
            settingsStore.settings.battery.limit = before
            seenSettings?.limit = before
        }
        return true
    }

    /// Only an open session holds the charge on such a Mac. Heat asks for that at a limit of 100 as well.
    func limitsDirectly(_ plan: BatteryPlan) -> Bool {
        capabilities?.backend == .direct && (usesDirectLimit || plan.isInhibited || plan.ceiling < 100)
    }

    /// What the plan wants was the last thing the helper confirmed, or is what there is without a session.
    func isHeldDirectly(_ plan: BatteryPlan, _ held: BatteryActuator.Held) -> Bool {
        capabilities?.hardware.canInhibitCharge == true
            ? held.isInhibited == plan.isInhibited
            : held.cap == plan.ceiling
    }

    private func applyDirectLimit(_ plan: BatteryPlan, _ hardware: BatteryHardware, _ epoch: Int) async throws {
        let held = actuator.held
        // Also while the battery still charges: sleep opens no session, and needs one to stop the charge.
        let opens = limitsDirectly(plan)
        let needsChange = !isHeldDirectly(plan, held) || (opens && !held.isSessionOpen)
        guard canUseSession else {
            // What failed before is still the reason.
            if !limitFailed { isLimitWaiting = true }
            limitFailed = limitsDirectly(plan)
            return
        }
        guard needsChange else {
            limitFailed = false
            return
        }
        let answer = try await command(epoch) {
            hardware.canInhibitCharge
                ? await $0.inhibitCharge(plan.isInhibited, opening: opens)
                : await $0.capCharge(plan.ceiling, opening: opens)
        }
        limitFailed = answer != .done
        isLimitWaiting = answer == .busy
        if limitFailed { cannotStopHeat() }
    }

    /// Heat wants the charge stopped, and what would stop it was not done.
    func cannotStopHeat() {
        switch status {
        case .hotStopping: status = .hotCannotPause
        case .hotPowerOff where !actuator.held.isAdapterCut: status = .hotCannotPause
        default: break
        }
    }

    // MARK: LED

    /// The colour the preference asks for from what the last check found. The adapter counts as cut where the
    /// helper or the key says so, and where the key cannot be read, because green or amber would then say that
    /// the Mac is on the charger. A reading without a percentage is a failed read, which says nothing about
    /// the charge, so Automatic keeps the colour it had.
    func requestedLight(_ memory: BatteryMemory) -> MagSafeLED {
        if preferences.led == .automatic, lastReading?.percent == nil { return lastRequestedLight }
        let isCut = actuator.held.isAdapterCut || (lastReading?.isAdapterCut ?? true)
        lastRequestedLight = BatteryLEDRule.wanted(
            preferences.led, isPluggedIn: memory.isPluggedIn, isCharging: lastReading?.isCharging == true,
            isAdapterCut: isCut
        )
        return lastRequestedLight
    }

    /// What macOS drives the MagSafe light with. It changes the light when the battery starts or stops charging,
    /// when it leaves "fully charged", when the cable comes or goes and when the adapter is cut or let back.
    struct LightContext: Equatable {
        var isPluggedIn, isCharging, isFullyCharged, isAdapterCut: Bool
    }

    /// nil for a reading without a percentage: a failed read says nothing about the battery.
    private func currentLightContext(_ memory: BatteryMemory) -> LightContext? {
        guard let reading = lastReading, reading.percent != nil else { return nil }
        return LightContext(
            isPluggedIn: memory.isPluggedIn, isCharging: reading.isCharging, isFullyCharged: reading.isFullyCharged,
            isAdapterCut: actuator.held.isAdapterCut || (reading.isAdapterCut ?? true)
        )
    }

    /// Returns the colour that is wanted now.
    private func applyLED(_ hardware: BatteryHardware, _ epoch: Int) async throws -> MagSafeLED {
        let isOffered = hardware.hasLED && ledOff == nil && canUseSession
        let wanted = isOffered ? requestedLight(memory) : .system
        let isReplugged = memory.isPluggedIn && !wasPluggedIn
        wasPluggedIn = memory.isPluggedIn
        if isReplugged, wanted != .system { try await step(epoch) { $0.forgetLED() } }

        let held = actuator.held
        // The light the helper last set may be one that macOS has rewritten since, as when the battery leaves
        // "fully charged". The colour is then sent again, once for each change and not on every check. Not while
        // unplugged: there is no light to correct, and a replug sends the colour again anyway.
        let context = currentLightContext(memory)
        let isStale = wanted != .system && held.led == wanted && context?.isPluggedIn == true
            && lastLightContext != nil && context != lastLightContext
        guard held.led != wanted || isStale, held.isSessionOpen || wanted != .system else {
            if wanted == .system { lastLightContext = nil }
            return wanted
        }
        let answer = try await command(epoch) { await $0.setLED(wanted) }
        lastLightContext = answer == .done && wanted != .system ? context ?? lastLightContext : nil
        // Once refused it would be refused every time. Closing the session gives the light back in any case.
        // A session that did not start says nothing about the light: `command` pauses new sessions and the
        // colour is sent again once they may open, as it must after every replug.
        if case .unavailable = answer { return wanted }
        guard wanted != .system, answer != .done, answer != .busy, answer != .notMarked else { return wanted }
        ledOff = .lightFailed
        wantsAnotherCheck = true
        return .system
    }

    // MARK: 80% hold

    /// The hold is only for sleep and for the time without AtoBar. A refused release is not repeated on every
    /// check, because that could open a session each time.
    private func applyHold(_ epoch: Int) async throws {
        guard actuator.held.mayHold80 else { return }
        if canUseSession, hasPassed(Self.retrySeconds, since: lastHoldRefusal) {
            lastHoldRefusal = nil
            if case .refused = try await command(epoch, { await $0.releaseHold80() }) {
                lastHoldRefusal = dependencies.now()
            }
        }
        // At the next launch the option no longer says that the hold may be on.
        if actuator.held.mayHold80, !preferences.hold80AfterQuit { try await step(epoch) { $0.markHold80() } }
    }

    // MARK: Cut

    private func applyCut(_ floor: Int, planned: BatteryActivity, _ epoch: Int) async throws {
        let held = actuator.held
        if held.isAdapterCut, held.cutFloor == floor, !mustRepeatCut { return }
        // macOS may report battery power before the helper answers.
        announcePause(true)
        mustRepeatCut = false
        isSendingCut = true
        defer { isSendingCut = false }
        let answer = try await command(epoch) { await $0.cut(floor: floor) }
        isSendingCut = false
        if answer == .done {
            readingsAgainstCut = 0
            return
        }

        // The helper has tried to put the adapter back, but has not said whether it worked.
        if case .refused = answer { try await turnAdapterOn(epoch) }
        announcePause(actuator.held.mayBeCut)
        switch answer {
        case .refused(.lid):
            pauseStatus(.lidClosed)
        case .refused(.sleep), .notMarked:
            pauseStatus(.helper)
        case .refused(.floor):
            pauseStatus(.helper)
            memory.helperReachedFloor = true
            wantsAnotherCheck = true
        case .busy:
            pauseStatus(.helper)
            if memory.isHot { memory.heatCutUsed = true }
        case .unavailable:
            giveUpCut(.helperNotStarted, planned: planned)
        case .done, .refused, .lost, .skipped:
            giveUpCut(.cutFailed, planned: planned)
        }
    }

    /// Nothing cuts again before the user acts, so that a helper that fails is not asked in a loop.
    private func giveUpCut(_ failure: BatteryControlState.Failure, planned: BatteryActivity) {
        pauseStatus(.helper)
        cutsOff = failure
        memory.isDischargingAutomatically = false
        if memory.isHot {
            // Heat wanted this cut, so an activity that waits for the heat to pass goes on waiting.
            memory.heatCutUsed = true
        } else if memory.activity == planned {
            // Unless the user has started something else meanwhile.
            endActivity()
        }
        wantsAnotherCheck = true
    }

    /// The plan counted on a cut that did not happen.
    private func pauseStatus(_ reason: BatteryPauseReason) {
        switch status {
        case .discharging: status = .paused(reason)
        case .calibrating(let phase, nil): status = .calibrating(phase, paused: reason)
        default: cannotStopHeat()
        }
    }

    /// Does nothing when no cut of the open session is in doubt.
    func turnAdapterOn(_ epoch: Int) async throws {
        let held = actuator.held
        guard held.isSessionOpen, held.mayBeCut, !held.hasLeftHardware else { return }
        isAdapterStuck = try await command(epoch) { await $0.endCut() } != .done
        announcePause(isAdapterStuck)
    }

    /// The helper's answer says that the cut began, and only the key says that it goes on: another copy of
    /// AtoBar, `battery-restore` in Terminal or the firmware can end it. One reading may be wrong, so it takes two
    /// in a row. A check sends its cut last, so each reading here was begun after the cut was confirmed. The same
    /// goes for a cut that a lost session or an earlier run left.
    func compareCutWithKey(_ reading: BatteryReading, _ epoch: Int) async throws {
        let held = actuator.held
        let isOwn = held.isSessionOpen && !held.hasLeftHardware
        // Of its own cut, AtoBar has only to judge the one that the plan wants.
        guard held.mayBeCut, !(isOwn && (memory.cutFloor == nil || mustRepeatCut)),
              reading.isAdapterCut != true else {
            readingsAgainstCut = 0
            return
        }
        // Nor does a key that cannot be read excuse the reading before it.
        guard reading.isAdapterCut == false else { return }
        readingsAgainstCut += 1
        guard readingsAgainstCut >= 2 else { return }
        readingsAgainstCut = 0
        guard isOwn else {
            // What else was left still needs `battery-restore`, which may well work now.
            try await step(epoch) { $0.noteAdapterOnByItself() }
            lastRestoreAttempt = nil
            wantsAnotherCheck = true
            return
        }
        // Nothing cuts again before the user acts: two copies of AtoBar would end each other's cut for ever.
        cutsOff = .cutEndedElsewhere
        memory.activity = .none
        memory.isDischargingAutomatically = false
        if memory.isHot, memory.heatCutStart != nil { memory.heatCutUsed = true }
        notices.append(.cutEndedElsewhere)
        // The helper still counts on its cut.
        try await turnAdapterOn(epoch)
    }

    // MARK: Undoing

    /// Ends whatever may still cut the adapter or stop the charge without a session that could.
    func restoreHardware(_ epoch: Int) async throws {
        lastRestoreAttempt = dependencies.now()
        memory.lastCutSeen = dependencies.now()
        defer { countRestore() }
        _ = try await step(epoch) { await $0.restoreHardware() }
        announcePause(actuator.held.mayBeCut)
    }

    /// Something new was left behind. While earlier attempts keep failing it waits its turn, because a helper that
    /// keeps losing its session would otherwise be asked on every check.
    func tryLeftSoon() {
        if restoreFailures == 0 { lastRestoreAttempt = nil }
    }

    /// After each attempt, also one that sleep cut short.
    private func countRestore() {
        let held = actuator.held
        restoreFailures = held.hasLeftHardware || held.hasLeftSleepOff ? restoreFailures + 1 : 0
    }

    /// 5, 10, 20 and 40 minutes after the attempts that failed, then every hour. None before the first.
    private var restorePause: TimeInterval {
        guard restoreFailures > 0 else { return 0 }
        let doubled = Self.retrySeconds * pow(2, Double(min(restoreFailures, 8) - 1))
        return min(doubled, Self.longestRestorePause)
    }

    /// What recovery or a lost session left, not over and over. The sleep setting can be put back in any session.
    func retryWhatIsLeft(_ epoch: Int) async throws {
        let held = actuator.held
        guard held.hasLeftHardware || held.hasLeftSleepOff, helper == .current,
              hasPassed(restorePause, since: lastRestoreAttempt) else {
            if !held.isSessionOpen, held.marker.needsHelper { try await step(epoch) { $0.clearSessionMarks() } }
            return
        }
        lastRestoreAttempt = dependencies.now()
        defer { countRestore() }
        if held.hasLeftHardware {
            memory.lastCutSeen = dependencies.now()
            isAdapterStuck = false
            let limit = usesDirectLimit && !isRemovingHelper ? capabilities?.nearestLimit(to: preferences.limit) : nil
            let hardware = capabilities?.hardware ?? BatteryHardware()
            _ = try await command(epoch) { await $0.restoreBetweenSessions(directLimit: limit, hardware) }
            announcePause(actuator.held.mayBeCut)
        }
        guard actuator.held.hasLeftSleepOff else { return }
        if actuator.held.isSessionOpen {
            _ = try await command(epoch) { await $0.endLeftSleepOff() }
        } else {
            try await step(epoch) { await $0.allowSleepAgain() }
        }
    }

    /// The session is gone, so nothing it held is known. Power comes first, and nothing is tried again before
    /// the user acts.
    func settleLostSession(_ epoch: Int) async throws {
        guard isRunning else {
            tryLeftSoon()
            return try await step(epoch) { $0.settleLoss() }
        }
        helperStoppedCut = false
        mustRepeatCut = false
        isAdapterStuck = false
        cutsOff = .helperStopped
        ledOff = .helperStopped
        isHelperBusy = false
        limitFailed = false
        pauseSessions(for: Self.retrySeconds)
        memory.activity = .none
        memory.isDischargingAutomatically = false
        if memory.isHot, memory.heatCutStart != nil { memory.heatCutUsed = true }
        let mayHaveBeenOff = mayHaveLostPower(actuator.held)
        do {
            // Also when sleep cuts this short.
            defer {
                let held = actuator.held
                let power: BatteryPowerAfterStop = held.mayBeCut || held.hasLeftHardware ? .notConfirmed : .backOn
                notices.append(.helperStopped(mayHaveBeenOff ? power : .notAffected))
            }
            try await step(epoch) { $0.settleLoss() }
            try await restoreHardware(epoch)
        }
        try await step(epoch) { await $0.closeLostSession() }
        if actuator.held.hasLeftSleepOff { try await step(epoch) { await $0.allowSleepAgain() } }
    }

    /// Whether the charger may have been off for a Mac that is plugged in when the session was lost. A cut that an
    /// earlier session or run left counts too, unless the key has shown the adapter on.
    private func mayHaveLostPower(_ held: BatteryActuator.Held) -> Bool {
        let isLeftCutPossible = held.wasLeftBeforeLoss && lastReading?.isAdapterCut != false
        guard held.wasLostDuringCut || isLeftCutPossible else { return false }
        // A cut charger says nothing about the cable, and a cut nobody knows of was not judged by the cable signal.
        return memory.isPluggedIn || (isLeftCutPossible && lastReading?.cableConnected != false)
    }

    /// Undoes everything. With control off and nothing to undo this does nothing at all.
    func finishOff(_ epoch: Int) async throws {
        if isRunning {
            isRunning = false
            limitFailed = false
            userActed()
        }
        wasEnabled = false
        endActivity()
        memory = BatteryMemory()
        status = .unknown
        lastReading = nil
        lastPlan = nil
        lastRequestedLight = .system
        foundLimit = nil
        foreignLimit = nil
        helperStoppedCut = false
        isAdapterStuck = false
        holdActivities([])

        var held = actuator.held
        if held.isSessionOpen, held.mayBeCut, !held.hasLeftHardware { _ = try await step(epoch) { await $0.endCut() } }
        if held.isSessionOpen, held.led != .system { _ = try await step(epoch) { await $0.setLED(.system) } }
        if held.mayHold80 {
            if canUseSession { _ = try await step(epoch) { await $0.releaseHold80() } }
            if actuator.held.mayHold80 { try await step(epoch) { $0.leaveHold80() } }
        }
        held = actuator.held
        if held.isSessionOpen {
            if try await !step(epoch, { await $0.close() }) { tryLeftSoon() }
        } else if held.wasSessionLost {
            tryLeftSoon()
            try await step(epoch) { $0.settleLoss() }
        }
        try await retryWhatIsLeft(epoch)
        announcePause(actuator.held.mayBeCut)

        held = actuator.held
        if held.marker.originalLimit != nil || held.marker.limitToRestore != nil
            || held.appleLimit != nil || held.standingLimit != nil {
            limitFailed = try await !step(epoch) { await $0.restoreOriginalLimit() }
        }
    }
}

extension BatteryMarker {
    var needsHelper: Bool { sessionOpen || sleepDisabledByUs }
}
