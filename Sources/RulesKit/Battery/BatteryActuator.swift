import Foundation
import AtoCore
import SMCKit

/// Carries out the controller's steps, one at a time and in order, and keeps the marker file ahead of them.
///
/// Nothing here waits for the main actor, and what the steps changed is remembered here and not in the
/// controller: before sleep the main thread is blocked until the last step has undone what is temporary.
final class BatteryActuator: @unchecked Sendable {
    /// What was confirmed, and what may still have to be undone.
    struct Held: Equatable, Sendable {
        /// The file, as it was last saved.
        var marker = BatteryMarker()
        /// The marker could not be saved or cleared.
        var isMarkerFailing = false
        /// The last limit written and read back. nil when that is no longer sure.
        var appleLimit: Int?
        /// While `originalLimit` is clear, the limit that was there without AtoBar writing it: taken over from
        /// System Settings, or found equal to the user's. It becomes the original with the next write.
        var standingLimit: Int?

        /// The session that is open, as far as anybody has heard. What is held below was changed in it.
        var session: BatterySessionID?
        var isSessionOpen: Bool { session != nil }
        /// A session ended although nobody closed it, and the controller has not dealt with it yet.
        var wasSessionLost = false
        /// A cut may have been in effect then. Whatever undoes it does not change that.
        var wasLostDuringCut = false
        /// An earlier session or run had already left something then, a cut perhaps.
        var wasLeftBeforeLoss = false
        /// The last answer about the adapter said that it is off.
        var isAdapterCut = false
        /// A cut was sent, and nothing has confirmed since that the adapter is on.
        var mayBeCut = false
        /// nil also when the helper has to be told again.
        var cutFloor: Int?
        // nil when a command failed, so that the next one is sent whatever it says.
        var isInhibited: Bool? = false
        var cap: Int? = 100
        var led: MagSafeLED? = .system
        var allowsLidClosed: Bool? = false
        /// The 80% hold outlives a session, so it has to be released by hand.
        var mayHold80 = false
        /// The marker says so, because the option that otherwise tells the next launch is off.
        var isHoldMarked = false

        /// An earlier session, or a run before this one, may have left something that a later clean session
        /// says nothing about: only `battery-restore`, or `clamshell-sleep off`, settles it.
        var hasLeftHardware = false
        var hasLeftSleepOff = false

        /// A clean end of the session that is open now does not settle everything.
        var keepsSessionMark: Bool { hasLeftHardware || isHoldMarked }
    }

    enum Answer: Equatable, Sendable {
        case done
        case refused(BatteryRefusal)
        /// Another session holds the helper. Nothing was sent.
        case busy
        /// The session could not be opened. Nothing was sent.
        case unavailable(String)
        /// The marker could not be saved, so nothing was sent.
        case notMarked
        /// The session is gone, and the command may or may not have been carried out.
        case lost
        /// The sleep setting cannot be read, or must be put back first, or the command only means something to an
        /// open session and there is none. Nothing was sent.
        case skipped
    }

    enum LimitResult: Equatable, Sendable { case done, failed, notMarked }

    private let limiter: ChargeLimiting
    private let session: BatterySessionControlling
    private let battery: @Sendable () async -> Bool
    private let isSleepDisabled: @Sendable () -> Bool?
    private let store: BatteryMarkerStore

    private let lock = NSLock()
    private var state = Held()
    private var last: Task<Void, Never>?
    private var pending = 0

    init(_ dependencies: BatteryControlDependencies) {
        limiter = dependencies.limiter
        session = dependencies.session
        battery = dependencies.restoreHardware
        isSleepDisabled = dependencies.isSleepDisabled
        store = dependencies.marker
    }

    var held: Held { lock.withLock { state } }
    /// A step is running or waits for its turn.
    var isBusy: Bool { lock.withLock { pending > 0 } }

    /// Runs `step` after all earlier ones.
    @discardableResult
    func run<T: Sendable>(_ step: @escaping @Sendable (BatteryActuator) async -> T) -> Task<T, Never> {
        lock.withLock {
            let previous = last
            pending += 1
            let task = Task.detached(priority: .userInitiated) {
                await previous?.value
                let result = await step(self)
                self.lock.withLock { self.pending -= 1 }
                return result
            }
            last = Task.detached(priority: .userInitiated) { _ = await task.value }
            return task
        }
    }

    private func change(_ edit: (inout Held) -> Void) {
        lock.withLock { edit(&state) }
    }

    // MARK: Marker

    func loadMarker() {
        let marker = store.load() ?? BatteryMarker()
        change {
            $0.marker = marker
            $0.hasLeftHardware = marker.sessionOpen
            $0.hasLeftSleepOff = marker.sleepDisabledByUs
        }
    }

    /// False when the file could not be saved. What is remembered then is still what the file says.
    @discardableResult
    private func mark(_ edit: (inout BatteryMarker) -> Void) -> Bool {
        lock.withLock {
            var marker = state.marker
            edit(&marker)
            guard marker != state.marker else { return true }
            do {
                try store.save(marker)
                state.marker = marker
                return true
            } catch {
                state.isMarkerFailing = true
                return false
            }
        }
    }

    func forgetMarkerFailure() {
        change { $0.isMarkerFailing = false }
    }

    // MARK: Apple limit

    func readLimit() async -> Int? {
        try? await limiter.currentLimit()
    }

    /// nil when macOS cannot say.
    func readOptimizedCharging() async -> OptimizedCharging? {
        await limiter.optimizedCharging()
    }

    /// False when macOS refused, or this macOS has no such call.
    func overrideOptimizedCharging() async -> Bool {
        (try? await limiter.overrideOptimizedCharging()) != nil
    }

    func readOptimizedChargingSwitch() async -> Bool? {
        await limiter.isOptimizedChargingEnabled()
    }

    func setOptimizedCharging(_ enabled: Bool) async -> Bool {
        (try? await limiter.setOptimizedCharging(enabled: enabled)) != nil
    }

    /// Keeps the limit found before AtoBar sets its own.
    func recordOriginalLimit() async -> LimitResult {
        guard held.marker.originalLimit == nil else { return .done }
        guard let found = await readLimit() else { return .failed }
        return mark { $0.originalLimit = $0.limitToRestore ?? found } ? .done : .notMarked
    }

    /// `own` is the user's limit. Any other percentage is temporary, and the marker says so first. `found` is
    /// what macOS reads, for when the original was not recorded yet.
    func setLimit(_ percent: Int, own: Int, found: Int?) async -> LimitResult {
        let standing = held.standingLimit
        guard held.marker.originalLimit ?? held.marker.limitToRestore ?? standing ?? found != nil else { return .failed }
        let isMarked = mark {
            $0.originalLimit = $0.originalLimit ?? $0.limitToRestore ?? standing ?? found
            if percent != own || $0.limitToRestore != nil { $0.limitToRestore = own }
        }
        guard isMarked else { return .notMarked }
        change { $0.appleLimit = nil }
        guard (try? await limiter.setLimit(percent)) != nil else { return .failed }
        return confirmLimit(percent, own: own)
    }

    /// `percent` is in force, as a write or a read has shown.
    @discardableResult
    func confirmLimit(_ percent: Int, own: Int) -> LimitResult {
        change {
            $0.appleLimit = percent
            if $0.marker.originalLimit == nil, $0.standingLimit == nil { $0.standingLimit = percent }
        }
        let standing = held.standingLimit
        let isMarked = mark {
            if percent != own { $0.originalLimit = $0.originalLimit ?? $0.limitToRestore ?? standing }
            $0.limitToRestore = percent == own ? nil : own
        }
        return isMarked ? .done : .notMarked
    }

    /// The limit was changed in System Settings, so that one stays when control is turned off.
    func adoptLimit(_ percent: Int) -> Bool {
        let isMarked = mark {
            $0.originalLimit = nil
            // Still there when it could not be cleared after the last temporary limit.
            $0.limitToRestore = nil
        }
        guard isMarked else { return false }
        change {
            $0.appleLimit = percent
            $0.standingLimit = percent
        }
        return true
    }

    /// Puts back what was found when control was turned on. True when nothing is left to put back.
    func restoreOriginalLimit() async -> Bool {
        if let original = held.marker.originalLimit ?? held.marker.limitToRestore {
            if await readLimit() != original {
                guard (try? await limiter.setLimit(original)) != nil else { return false }
            }
            guard mark({
                $0.originalLimit = nil
                $0.limitToRestore = nil
            }) else { return false }
        }
        change {
            $0.appleLimit = nil
            $0.standingLimit = nil
        }
        return true
    }

    // MARK: Session

    /// Without `opening` the command only goes to the session that is open. An undo must never open one: a new
    /// helper would answer `ok` for something it knows nothing about.
    private func send(_ command: BatteryCommand, opening: Bool = false) async -> Answer {
        if held.session == nil {
            // What the last session held comes first.
            if held.wasSessionLost { return .lost }
            guard opening else { return .skipped }
            if let failure = await open() { return failure }
        }
        guard let current = held.session else { return .lost }
        do {
            try await session.send(command, in: current)
            return .done
        } catch BatterySessionError.refused(let reason) {
            return .refused(reason)
        } catch {
            noteEnd(of: current)
            return .lost
        }
    }

    /// nil once a session is open.
    private func open() async -> Answer? {
        guard mark({ $0.sessionOpen = true }) else { return .notMarked }
        do {
            let opened = try await session.open()
            change { $0.session = opened }
            return nil
        } catch {
            // Nothing was sent, so nothing has changed.
            if !held.keepsSessionMark { mark { $0.sessionOpen = false } }
            if case BatterySessionError.startFailed(let reason) = error { return .unavailable(reason) }
            return error as? BatterySessionError == .busy ? .busy : .unavailable("")
        }
    }

    private static func loseSession(_ held: inout Held) {
        held.wasSessionLost = true
        held.wasLostDuringCut = held.mayBeCut
        held.wasLeftBeforeLoss = held.hasLeftHardware
        held.hasLeftHardware = true
        held.hasLeftSleepOff = held.hasLeftSleepOff || held.marker.sleepDisabledByUs
        forgetSession(&held)
    }

    private static func forgetSession(_ held: inout Held) {
        held.session = nil
        held.cutFloor = nil
        held.isInhibited = false
        held.cap = 100
        held.led = .system
        held.allowsLidClosed = false
    }

    /// `session` is over although nobody closed it. Not a step: a step may be under way, and the main thread
    /// may be blocked.
    func noteEnd(of session: BatterySessionID) {
        change { if $0.session == session { Self.loseSession(&$0) } }
    }

    /// The controller deals with it now.
    func settleLoss() {
        change { $0.wasSessionLost = false }
    }

    func cut(floor: Int) async -> Answer {
        let before = held.mayBeCut
        change { $0.mayBeCut = true }
        let answer = await send(.dischargeOn(floor: floor), opening: true)
        change {
            switch answer {
            case .done: ($0.isAdapterCut, $0.cutFloor) = (true, $0.isSessionOpen ? floor : nil)
            case .refused, .lost: $0.cutFloor = nil
            case .busy, .unavailable, .notMarked, .skipped: $0.mayBeCut = before
            }
        }
        return answer
    }

    /// Only `done` means that the adapter is on, and not while an earlier session may have left it off: this one
    /// knows nothing about that.
    func endCut() async -> Answer {
        let answer = await send(.dischargeOff)
        if answer == .done { change { if !$0.hasLeftHardware { Self.noteAdapterOn(&$0) } } }
        return answer
    }

    /// The key shows a cut that no session here holds, so only `battery-restore` can end it.
    func noteStrayCut() {
        change {
            $0.isAdapterCut = true
            $0.mayBeCut = true
            $0.hasLeftHardware = true
        }
    }

    /// The key has shown that the adapter is on, although nobody here turned it on.
    func noteAdapterOnByItself() {
        change(Self.noteAdapterOn)
    }

    private static func noteAdapterOn(_ held: inout Held) {
        held.isAdapterCut = false
        held.mayBeCut = false
        held.cutFloor = nil
    }

    func inhibitCharge(_ on: Bool, opening: Bool = false) async -> Answer {
        let answer = await send(.chargeInhibit(on), opening: opening)
        change { if $0.isSessionOpen { $0.isInhibited = answer == .done ? on : nil } }
        return answer
    }

    func capCharge(_ percent: Int, opening: Bool = false) async -> Answer {
        let answer = await send(.chargeCap(percent), opening: opening)
        change { if $0.isSessionOpen { $0.cap = answer == .done ? percent : nil } }
        return answer
    }

    func setLED(_ led: MagSafeLED) async -> Answer {
        let answer = await send(.magsafeLED(led), opening: led != .system)
        change { if $0.isSessionOpen { $0.led = answer == .done ? led : nil } }
        return answer
    }

    /// The charger came back, and macOS has chosen the colour again.
    func forgetLED() {
        change { $0.led = nil }
    }

    func allowLidClosed() async -> Answer {
        guard !held.hasLeftSleepOff, let isDisabled = isSleepDisabled() else { return .skipped }
        // When it is off already, that is the user's own setting and not ours to turn on again.
        if !isDisabled {
            let isMarked = mark {
                $0.sessionOpen = true
                $0.sleepDisabledByUs = true
            }
            guard isMarked else { return .notMarked }
        }
        let answer = await send(.clamshellSleep(true), opening: true)
        switch answer {
        case .done: change { if $0.isSessionOpen { $0.allowsLidClosed = true } }
        case .refused: change { if $0.isSessionOpen { $0.allowsLidClosed = nil } }
        case .busy, .unavailable, .notMarked, .skipped: if !isDisabled { mark { $0.sleepDisabledByUs = false } }
        case .lost: break
        }
        return answer
    }

    func forbidLidClosed() async -> Answer {
        let answer = await send(.clamshellSleep(false))
        change { if $0.isSessionOpen { $0.allowsLidClosed = answer == .done ? false : nil } }
        return answer
    }

    func rememberHold80() {
        change { $0.mayHold80 = true }
    }

    func releaseHold80() async -> Answer {
        let answer = await send(.hardware80(false), opening: true)
        if answer == .done || answer == .refused(.unsupported) { change(Self.noteHoldReleased) }
        return answer
    }

    private static func noteHoldReleased(_ held: inout Held) {
        held.mayHold80 = false
        held.isHoldMarked = false
    }

    /// For the next launch, which releases the hold by itself only while the option is on.
    func markHold80() {
        change { $0.isHoldMarked = true }
        mark { $0.sessionOpen = true }
    }

    /// Closes the session. False when it could not put everything back.
    @discardableResult
    func close() async -> Bool {
        let isRestored = await session.stop()
        change {
            Self.forgetSession(&$0)
            if !isRestored {
                $0.hasLeftHardware = true
                $0.hasLeftSleepOff = $0.hasLeftSleepOff || $0.marker.sleepDisabledByUs
            } else if !$0.hasLeftHardware {
                Self.noteAdapterOn(&$0)
            }
        }
        clearSessionMarks()
        return isRestored
    }

    /// Also called between sessions, in case an earlier attempt to save the file failed.
    func clearSessionMarks() {
        let held = self.held
        mark {
            if !held.keepsSessionMark { $0.sessionOpen = false }
            if !held.hasLeftSleepOff { $0.sleepDisabledByUs = false }
        }
    }

    // MARK: What an earlier session left

    /// Runs `battery-restore`, whose result is the only proof for a session that is gone.
    func restoreHardware() async -> Bool {
        let isRestored = await battery()
        change {
            $0.hasLeftHardware = !isRestored
            guard isRestored else { return }
            Self.noteAdapterOn(&$0)
            // It releases the hold as well.
            Self.noteHoldReleased(&$0)
        }
        // Failing also counts for a cut that nothing had marked, so that it is tried again.
        mark { $0.sessionOpen = !isRestored }
        return isRestored
    }

    /// `battery-restore` only runs between sessions, so one that is open makes room. Where the limit needs a
    /// session, `directLimit` opens the next one in the same step: sleep opens none, and would find the charge
    /// without a limit. Returns what that answered, `skipped` when it was not needed.
    func restoreBetweenSessions(directLimit: Int?, _ hardware: BatteryHardware) async -> Answer {
        let before = held
        if before.isSessionOpen { await close() }
        _ = await restoreHardware()
        guard before.isSessionOpen, let directLimit else { return .skipped }
        return hardware.canInhibitCharge
            ? await inhibitCharge(before.isInhibited ?? true, opening: true)
            : await capCharge(before.cap ?? directLimit, opening: true)
    }

    /// Closes whatever is still there of a lost session, so that its own restore is over before the next one.
    func closeLostSession() async {
        await session.stop()
        change(Self.forgetSession)
    }

    /// Turns sleep on again in a session of its own, also when the last one was lost.
    func allowSleepAgain() async {
        change { $0.wasSessionLost = false }
        _ = await endLeftSleepOff(opening: true)
        if held.isSessionOpen { await close() }
        // Nobody was waiting for this session, so its end is no news.
        change { $0.wasSessionLost = false }
    }

    /// Any session can do this: the helper turns sleep on when it has not changed the setting itself.
    func endLeftSleepOff(opening: Bool = false) async -> Answer {
        let answer = await send(.clamshellSleep(false), opening: opening)
        if answer == .done {
            change { $0.hasLeftSleepOff = false }
            mark { $0.sleepDisabledByUs = false }
        }
        return answer
    }

    /// The 80% hold could not be released. A later `battery-restore` does it, so it is kept as left over.
    func leaveHold80() {
        change { $0.hasLeftHardware = true }
        mark { $0.sessionOpen = true }
    }

    // MARK: Sleep and quit

    /// What has to be in force while nobody watches.
    struct Standby: Sendable {
        /// False when the original limit has to come back.
        var isOn: Bool
        /// The user's limit on a Mac with the Apple limit.
        var appleLimit: Int?
        /// The user's limit when `appleLimit` is a hold above it, so that the marker still says it is temporary.
        var appleOwnLimit: Int?
        /// The user's limit on a Mac with its own keys, nil at 100.
        var directLimit: Int?
        var hardware: BatteryHardware
        /// For what an earlier session left. The app may not be started again soon, so quitting tries once more.
        var isHelperThere: Bool
        var holds80: Bool
    }

    /// True when `prepare(for:isQuitting:)` would have something to do.
    func needsPreparation(for standby: Standby) -> Bool {
        let held = self.held
        return isBusy || held.isSessionOpen || needsLimit(standby, held)
            || (standby.isHelperThere && (held.hasLeftHardware || held.hasLeftSleepOff))
            || (held.mayHold80 && !standby.holds80)
    }

    private func needsLimit(_ standby: Standby, _ held: Held) -> Bool {
        if !standby.isOn { return (held.marker.originalLimit ?? held.marker.limitToRestore) != nil }
        guard let limit = standby.appleLimit else { return false }
        // Also when nobody knows what is in force, as after a write that failed.
        let own = standby.appleOwnLimit ?? limit
        return held.marker.limitToRestore != (own == limit ? nil : own) || held.appleLimit != limit
    }

    /// The limit first: nothing else would put it back, while the helper turns the adapter on by itself. Opens no
    /// session, except the one that lets the Mac sleep again.
    func prepare(for standby: Standby, isQuitting: Bool) async {
        if needsLimit(standby, held) {
            if standby.isOn, let limit = standby.appleLimit {
                var found = held.appleLimit
                if found == nil { found = await readLimit() }
                _ = await setLimit(limit, own: standby.appleOwnLimit ?? limit, found: found)
            } else if !standby.isOn {
                _ = await restoreOriginalLimit()
            }
        }
        if held.isSessionOpen, held.mayBeCut, !held.hasLeftHardware { _ = await endCut() }
        // The helper is gone, and the battery would run down during sleep.
        if !held.isSessionOpen, held.mayBeCut, standby.isHelperThere { _ = await restoreHardware() }
        if standby.isOn, let limit = standby.directLimit { await holdDirectly(limit, standby, isQuitting) }
        if held.mayHold80, !standby.holds80 {
            if held.isSessionOpen { _ = await releaseHold80() }
            if held.mayHold80 { markHold80() }
        }
        guard isQuitting else { return }
        if held.isSessionOpen { await close() }
        guard standby.isHelperThere else { return }
        if held.keepsSessionMark { _ = await restoreHardware() }
        if held.hasLeftSleepOff { await allowSleepAgain() }
    }

    private func holdDirectly(_ limit: Int, _ standby: Standby, _ isQuitting: Bool) async {
        guard held.isSessionOpen else { return }
        // Asleep, a hold above the user's limit would be no use.
        let isHoldUseful = isQuitting || limit >= 80 || !standby.hardware.canInhibitCharge
        var isHeldAt80 = false
        if standby.holds80, standby.hardware.hasHardware80, isHoldUseful {
            change { $0.mayHold80 = true }
            isHeldAt80 = await send(.hardware80(true)) == .done
        }
        // Closing the session takes these two back, so they are only worth it for sleep.
        guard !isQuitting else { return }
        if standby.hardware.canInhibitCharge {
            // Nobody stops the charge at the limit during sleep, except the 80% hold.
            if !isHeldAt80, held.isInhibited != true { _ = await inhibitCharge(true) }
        } else if held.cap != limit {
            _ = await capCharge(limit)
        }
    }

    /// The helper ended the cut before sleep, and the limit may have been changed meanwhile.
    func forgetAfterSleep() {
        change {
            $0.appleLimit = nil
            $0.cutFloor = nil
        }
    }

    /// Blocks while the client closes its session for good.
    func stopForQuit() {
        guard session.stopForQuit() else { return }
        clearSessionMarks()
    }
}
