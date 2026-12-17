import Combine
import Foundation
import AtoCore
import SettingsKit
import SMCKit

/// The battery's only owner. Reads it every 10 s, asks `BatteryPlanner` what should be in force, applies the
/// differences through `BatteryActuator`, and publishes only what was confirmed.
@MainActor
public final class BatteryController: ObservableObject {
    /// How long things wait. Only tests change it.
    struct Timing: Sendable {
        /// The longest that sleep and quit wait for the undo.
        var undoLimit: TimeInterval = 3
        var settingsDelay: TimeInterval = 0.3
        /// False leaves every check to the caller.
        var checksByItself = true
    }

    /// A check that must not go on: the Mac goes to sleep, the app quits, or the session was lost.
    struct Halted: Error {}

    static let retrySeconds: TimeInterval = 300
    static let longestRestorePause: TimeInterval = 3_600
    static let busySeconds: TimeInterval = 60
    /// How long what macOS said about Optimized Battery Charging stands.
    static let optimizedChargingSeconds: TimeInterval = 60
    static let detectionSeconds: TimeInterval = 600
    /// How long the removal of the helper may take, password prompt included.
    static let removalSeconds: TimeInterval = 300

    @Published public private(set) var state = BatteryControlState()
    public var onNotice: ((BatteryNotice) -> Void)?
    /// True just before a cut is sent, false once the adapter is confirmed on, the cut failed, or the cable is
    /// out.
    public var onAdapterPause: ((Bool) -> Void)?

    let dependencies: BatteryControlDependencies
    let settingsStore: SettingsStore
    let timing: Timing
    let actuator: BatteryActuator

    var memory = BatteryMemory()
    var capabilities: BatteryCapabilities?
    var helper: HelperState?
    var notices: [BatteryNotice] = []
    var status = BatteryStatus.unknown
    var lastReading: BatteryReading?
    /// The one `status` comes from.
    var lastPlan: BatteryPlan?
    /// The Apple limit as it was read for that plan, nil once AtoBar has written its own.
    var foundLimit: Int?
    /// What macOS's Optimized Battery Charging said at `optimizedChargingReadAt`. nil when it was not asked or could
    /// not say, and forgotten while nothing could be held back.
    var optimizedCharging: OptimizedCharging?
    var optimizedChargingReadAt: Date?
    /// The charging step the answer was read for. A new step reads again, because the answer before it says nothing
    /// about what macOS does after the step began.
    var optimizedChargingStep: ChargeStep?
    /// The step macOS was last asked to charge for, so that it is asked once per step and not on every check.
    var overrideAsked: ChargeStep?
    /// macOS did not accept that request. Until the step ends or the user acts.
    var overrideFailed = false
    /// The real state of macOS's Optimized Battery Charging switch, as last read, nil when it cannot be read.
    var optimizedChargingEnabled: Bool?
    /// The user asked to change it and macOS did not: which of the two.
    var optimizedChargingChangeFailure: BatteryControlState.Failure?

    /// What a Top Up or the charging steps of a calibration are, for asking macOS once for each.
    enum ChargeStep: Equatable {
        case topUp
        case calibration(CalibrationPhase, startedAt: Date)

        init?(_ activity: BatteryActivity) {
            switch activity {
            case .topUp:
                self = .topUp
            case .calibration(let phase, let startedAt, _) where phase == .chargeFull || phase == .chargeAgain:
                self = .calibration(phase, startedAt: startedAt)
            case .none, .discharge, .calibration:
                return nil
            }
        }
    }

    // Checks
    private var recovery: Task<Void, Never>?
    private var hasStarted = false
    private var hasLoadedMarker = false
    private var checking: Task<Void, Never>?
    var wantsAnotherCheck = false
    private var nextCheck: DispatchWorkItem?
    private var settingsCheck: DispatchWorkItem?
    private var recheckAfter = BatteryPlanner.checkSeconds
    /// A check only goes on while this is what it was at its start.
    private var epoch = 0
    private var isAsleep = false
    private var isQuitting = false
    private var settingsWatch: AnyCancellable?
    private var eventWatch: Task<Void, Never>?
    private var powerSource: PowerSourceObserver?

    /// The settings the last check saw, to notice what the user changed.
    var seenSettings: BatteryPreferences?
    private var wantsToEnable = false
    /// Control was on at launch or at the last check. When it was not, it has been turned on just now.
    var wasEnabled: Bool
    /// The last quit may have set the 80% hold, as the settings were at launch.
    private var mayHoldFromLastRun: Bool
    /// Control is on and has been taken up.
    var isRunning = false

    // The machine
    private var mustDetect = true
    private var lastDetection: Date?
    private var hasBattery = false
    /// What is known about the helper is old. It is asked when something needs it.
    var mustAskHelper = true
    /// Somebody wants to know, whether or not control is on.
    private var isHelperWanted = false
    private var isAskingHelper = false
    private var lastHelperQuestion: Date?
    /// Until `helperChanged` says how it went, or that takes too long. No session opens meanwhile.
    private var removalStart: Date?
    /// On the first check after launch and after each wake, a cut that no session holds is ended.
    private var looksForStrayCut = true
    var lastRestoreAttempt: Date?
    /// Attempts in a row that left something behind. Each waits twice as long as the one before, up to an hour.
    var restoreFailures = 0
    var lastHoldRefusal: Date?

    // What went wrong. The user's next action clears most of it.
    var limitFailed = false
    /// It failed only because no command could be sent.
    var isLimitWaiting = false
    var isHelperBusy = false
    /// The helper could not turn the adapter on, and is asked again on every check.
    var isAdapterStuck = false
    /// Why there is no automatic cut, or no LED, until the user acts again.
    var cutsOff: BatteryControlState.Failure?
    var ledOff: BatteryControlState.Failure?
    /// No new session until then.
    private var sessionPause: (since: Date, seconds: TimeInterval)?

    // What the helper said without being asked
    var helperStoppedCut = false
    var isSendingCut = false
    /// The helper ended a cut that may have been the one before. The current one is sent again.
    var mustRepeatCut = false
    /// Readings since the cut was confirmed that found the adapter on, in a row.
    var readingsAgainstCut = 0

    /// A limit that somebody else set, seen on the last check.
    var foreignLimit: Int?
    /// For the LED, which macOS takes back when the charger returns.
    var wasPluggedIn = false
    /// What Automatic last asked for from a reading that had a percentage.
    var lastRequestedLight = MagSafeLED.system
    /// What macOS drives the light with, as it was when the colour was last sent and the helper took it. macOS
    /// rewrites the light when any of this changes, so a change makes the light unknown. nil when no colour is
    /// held from the helper.
    var lastLightContext: LightContext?
    private var isPauseAnnounced = false
    private var activities: [NSObjectProtocol] = []
    private(set) var heldActivities: ProcessInfo.ActivityOptions = []

    public convenience init(dependencies: BatteryControlDependencies, settingsStore: SettingsStore) {
        self.init(dependencies: dependencies, settingsStore: settingsStore, timing: Timing())
    }

    init(dependencies: BatteryControlDependencies, settingsStore: SettingsStore, timing: Timing) {
        self.dependencies = dependencies
        self.settingsStore = settingsStore
        self.timing = timing
        let battery = settingsStore.settings.battery
        wasEnabled = battery.enabled
        mayHoldFromLastRun = battery.enabled && battery.hold80AfterQuit
        actuator = BatteryActuator(dependencies)
        // "Restore Defaults" and Settings change the store directly, so the store is what counts.
        settingsWatch = settingsStore.$settings
            .map(\.battery)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settingsChanged() }
        let events = dependencies.session.events
        eventWatch = Task.detached(priority: .userInitiated) { [weak self, actuator] in
            for await report in events {
                if report.event == .ended { actuator.noteEnd(of: report.session) }
                // Not waited for: the main thread may be blocked for sleep or quit, and the end of the session
                // must not wait behind another event.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(report) } }
            }
        }
    }

    deinit {
        eventWatch?.cancel()
        nextCheck?.cancel()
        settingsCheck?.cancel()
        for activity in activities { ProcessInfo.processInfo.endActivity(activity) }
    }

    /// Waits for `recovery`, then starts the timer and the notifications.
    public func start(after recovery: Task<Void, Never>?) {
        self.recovery = recovery
        hasStarted = true
        requestCheck()
    }

    // MARK: User actions

    public func setEnabled(_ on: Bool) {
        guard !isQuitting else { return }
        wantsToEnable = on && !preferences.enabled
        limitFailed = false
        userActed()
        if !on {
            // Control may be on again before the next check sees that it was off.
            endActivity()
            if preferences.enabled { settingsStore.settings.battery.enabled = false }
        }
        publish()
        requestCheck()
    }

    public func setLimit(_ percent: Int) {
        let range = BatteryPreferences.limitRange
        let clamped = min(max(percent, range.lowerBound), range.upperBound)
        settingsStore.settings.battery.limit = capabilities?.nearestLimit(to: clamped) ?? clamped
    }

    public func startTopUp() { begin(.topUp) }
    public func startDischarge() { begin(.discharge) }
    public func startCalibration() { begin(newCalibration) }

    private var newCalibration: BatteryActivity {
        .calibration(phase: .chargeFull, startedAt: dependencies.now(), holdUntil: nil)
    }

    private func begin(_ activity: BatteryActivity) {
        guard isRunning, !isQuitting else { return }
        userActed()
        // What cannot start now is not kept for later: it would begin by itself at a time nobody expects.
        if let input = planInput(forButtons: true), BatteryPlanner.blocker(for: activity, input, memory: memory) == nil {
            endActivity()
            memory.activity = activity
        }
        publish()
        requestCheck()
    }

    public func stopActivity() {
        endActivity()
        publish()
        requestCheck()
    }

    public func setLED(_ mode: BatteryLEDMode) {
        userActed()
        settingsStore.settings.battery.led = mode
        requestCheck()
    }

    /// Holds the battery where it will not drain while the cable is in. Replaces the limit and Sailing meanwhile.
    public func setRunOnCharger(_ isOn: Bool) {
        userActed()
        settingsStore.settings.battery.setRunOnCharger(isOn)
        requestCheck()
    }

    /// Whatever stopped after a failure may try again.
    func userActed() {
        cutsOff = nil
        ledOff = nil
        optimizedChargingChangeFailure = nil
        isHelperBusy = false
        sessionPause = nil
        restartRestores()
        lastHoldRefusal = nil
    }

    /// What could not be put back is tried again now, and then as often as at first.
    func restartRestores() {
        lastRestoreAttempt = nil
        restoreFailures = 0
    }

    /// Ends what the user started. Only a calibration is worth a message.
    func endActivity() {
        if case .calibration = memory.activity { notices.append(.calibrationCancelled) }
        memory.activity = .none
        overrideAsked = nil
        overrideFailed = false
        optimizedChargingStep = nil
        optimizedChargingReadAt = nil
    }

    // MARK: Helper

    /// After an install, an update, a repair or a removal.
    public func helperChanged() {
        removalStart = nil
        isHelperWanted = true
        memory.isHelperInTrouble = false
        memory.lastHelperFloor = nil
        userActed()
        requestCheck()
    }

    /// For whoever shows the helper's state. Asks once, and does nothing when the state is known: asking runs the
    /// helper, which otherwise only happens while battery control needs it.
    public func askHelper() {
        guard helper == nil, !isAskingHelper else { return }
        isHelperWanted = true
        requestCheck()
    }

    /// Afterwards no session is open and nothing is left that needs the helper, as far as it could be undone.
    public func prepareForHelperRemoval() async {
        removalStart = dependencies.now()
        lastRestoreAttempt = nil
        endActivity()
        await check()
    }

    private func receive(_ report: BatterySessionReport) {
        guard !isQuitting else { return }
        let held = actuator.held
        // What a session said before its end no longer matters after it.
        guard report.event == .ended || report.session == held.session else { return }
        switch report.event {
        case .lid, .sleep:
            helperStoppedCut = true
        case .floor:
            // It can come late, when the plan already asks for another floor. Then it says nothing about the
            // cut that is wanted now.
            if !isSendingCut, let floor = memory.cutFloor, held.cutFloor == floor {
                memory.helperReachedFloor = true
                helperStoppedCut = true
            } else {
                mustRepeatCut = true
            }
        case .ended:
            // The command that found out may have dealt with it already.
            guard held.wasSessionLost else { return }
        }
        requestCheck()
    }

    // MARK: Sleep, wake and quit

    /// Blocks up to 3 s. Nothing that is waited for here needs the main actor.
    public func willSleep() {
        guard !isAsleep, !isQuitting else { return }
        isAsleep = true
        halt()
        let standby = self.standby(isQuitting: false)
        if actuator.needsPreparation(for: standby) {
            let isReady = DispatchSemaphore(value: 0)
            actuator.run { actuator in
                await actuator.prepare(for: standby, isQuitting: false)
                isReady.signal()
            }
            _ = isReady.wait(timeout: .now() + timing.undoLimit)
        }
        announcePause(actuator.held.mayBeCut && memory.isPluggedIn)
        publish()
        scheduleNextCheck()
    }

    public func didWake() {
        guard !isQuitting else { return }
        isAsleep = false
        actuator.run { $0.forgetAfterSleep() }
        foreignLimit = nil
        looksForStrayCut = true
        mustDetect = true
        mustAskHelper = true
        sessionPause = nil
        restartRestores()
        lastHoldRefusal = nil
        // The helper ended the cut, but only its answer says that the adapter is on.
        helperStoppedCut = true
        requestCheck()
    }

    /// Whether quitting has something to undo that `stopForQuit` alone would not.
    public var needsTimeToQuit: Bool {
        leavesHoldUnknown || actuator.needsPreparation(for: standby(isQuitting: true))
    }

    /// The last quit may have left the 80% hold on, no check has taken that over yet, and the next launch would not
    /// know of it from the settings.
    private var leavesHoldUnknown: Bool {
        mayHoldFromLastRun && !(preferences.enabled && preferences.hold80AfterQuit)
    }

    /// Takes up to 3 s. Nothing is started afterwards.
    public func prepareForQuit() async {
        beginQuitting()
        guard needsTimeToQuit else { return }
        let undo = Task { await undoForQuit() }
        let (finished, sink) = AsyncStream<Void>.makeStream()
        Task.detached(priority: .userInitiated) {
            await undo.value
            sink.finish()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timing.undoLimit) { sink.finish() }
        for await _ in finished {}
        announcePause(actuator.held.mayBeCut && memory.isPluggedIn)
        publish()
    }

    private func undoForQuit() async {
        if leavesHoldUnknown { await rememberHoldForQuit() }
        let standby = self.standby(isQuitting: true)
        guard actuator.needsPreparation(for: standby) else { return }
        await actuator.run { await $0.prepare(for: standby, isQuitting: true) }.value
    }

    /// What the first check would have done about the hold, so that quitting can mark it. Touches nothing.
    private func rememberHoldForQuit() async {
        await recovery?.value
        if !hasLoadedMarker {
            await actuator.run { $0.loadMarker() }.value
            hasLoadedMarker = true
        }
        if capabilities == nil { capabilities = await dependencies.capabilities() }
        mayHoldFromLastRun = false
        guard let capabilities, capabilities.backend == .direct, capabilities.hardware.hasHardware80 else { return }
        await actuator.run { $0.rememberHold80() }.value
    }

    /// Synchronous and last: blocks until the helper has put everything back, up to 5 s.
    public func stopForQuit() {
        beginQuitting()
        actuator.stopForQuit()
    }

    private func beginQuitting() {
        guard !isQuitting else { return }
        isQuitting = true
        halt()
        // The events are still read: a session that ends now has left something to undo.
        settingsWatch = nil
    }

    /// The running check stops at its next step, and no other begins by itself.
    private func halt() {
        epoch += 1
        nextCheck?.cancel()
        settingsCheck?.cancel()
        // A session that stays open through sleep is still renewed whenever the Mac is awake for a moment.
        let keepsSession = !isQuitting && actuator.held.isSessionOpen
        holdActivities(keepsSession ? .userInitiatedAllowingIdleSystemSleep : [])
    }

    /// Quitting hands the user's limit back. Sleeping keeps the Run on the charger hold, because a limit below
    /// the battery would make macOS drain it while nobody is looking.
    private func standby(isQuitting: Bool) -> BatteryActuator.Standby {
        let limit = capabilities?.nearestLimit(to: preferences.limit)
        var usesAppleLimit = false
        if case .apple = capabilities?.backend { usesAppleLimit = true }
        var appleLimit = usesAppleLimit ? limit : nil
        var appleOwnLimit: Int?
        if !isQuitting, preferences.runOnCharger, let hold = memory.chargerHold, appleLimit != nil {
            appleOwnLimit = appleLimit
            appleLimit = hold
        }
        return BatteryActuator.Standby(
            isOn: preferences.enabled,
            appleLimit: appleLimit,
            appleOwnLimit: appleOwnLimit,
            directLimit: usesDirectLimit ? limit : nil,
            hardware: capabilities?.hardware ?? BatteryHardware(),
            isHelperThere: helper == .current,
            holds80: preferences.enabled && preferences.hold80AfterQuit
        )
    }

    // MARK: Checks

    /// One check. Never two at a time: a call during a check has one more run afterwards, and waits for it.
    public func check() async {
        if let checking {
            wantsAnotherCheck = true
            return await checking.value
        }
        let task = Task {
            repeat {
                wantsAnotherCheck = false
                await runOneCheck()
            } while wantsAnotherCheck && !isAsleep && !isQuitting
            checking = nil
            scheduleNextCheck()
        }
        checking = task
        await task.value
    }

    func requestCheck() {
        guard !isQuitting else { return }
        if checking != nil {
            wantsAnotherCheck = true
        } else if timing.checksByItself, hasStarted {
            Task { await check() }
        }
    }

    private func settingsChanged() {
        publish()
        settingsCheck?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.requestCheck() }
        settingsCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.settingsDelay, execute: item)
    }

    /// Dispatch time stops while the Mac sleeps, like the limit after which a silent session ends.
    private func scheduleNextCheck() {
        nextCheck?.cancel()
        nextCheck = nil
        powerSourceChangesMatter(isRunning && !isQuitting)
        guard timing.checksByItself, hasStarted, !isQuitting, let delay = nextCheckDelay else { return }
        let item = DispatchWorkItem { [weak self] in self?.requestCheck() }
        nextCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// nil when there is nothing to come back for, as while control is off.
    private var nextCheckDelay: TimeInterval? {
        let held = actuator.held
        // During the short wakes of a sleeping Mac the session only has to be kept.
        if isAsleep { return held.isSessionOpen ? BatteryPlanner.checkSeconds : nil }
        if isRunning { return recheckAfter }
        let hasLimit = held.marker.originalLimit != nil || held.marker.limitToRestore != nil
        if held.isSessionOpen || (hasLimit && !preferences.enabled) {
            return BatteryPlanner.checkSeconds
        }
        if held.marker.needsHelper { return Self.retrySeconds }
        return capabilities?.backend == BatteryBackend.none && hasBattery ? Self.detectionSeconds : nil
    }

    private func powerSourceChangesMatter(_ matter: Bool) {
        guard matter, timing.checksByItself else {
            powerSource?.stop()
            powerSource = nil
            return
        }
        if powerSource == nil { powerSource = PowerSourceObserver { [weak self] in self?.requestCheck() } }
    }

    private func runOneCheck() async {
        await recovery?.value
        recovery = nil
        guard !isQuitting else { return }
        if actuator.held.isSessionOpen || isRunning { dependencies.session.keepAlive() }
        guard !isAsleep else { return }
        try? await update(epoch)
        // A check that took long has still shown that nothing hangs.
        if !isQuitting, actuator.held.isSessionOpen { dependencies.session.keepAlive() }
        publish()
    }

    /// Runs one step off the main actor. Throws when the check must not go on.
    func step<T: Sendable>(
        _ epoch: Int, _ body: @escaping @Sendable (BatteryActuator) async -> T
    ) async throws -> T {
        try goOn(epoch)
        let result = await actuator.run(body).value
        try goOn(epoch)
        return result
    }

    private func goOn(_ epoch: Int) throws {
        guard epoch == self.epoch else { throw Halted() }
    }

    private func update(_ epoch: Int) async throws {
        actuator.forgetMarkerFailure()
        if !hasLoadedMarker {
            try await step(epoch) { $0.loadMarker() }
            hasLoadedMarker = true
        }
        try await lookAtTheMachine(epoch)
        guard let capabilities else { return }
        // Before anything fails in this check: what the user did earlier must not excuse it.
        if isRunning { noticeSettings() }
        if actuator.held.wasSessionLost { try await settleLostSession(epoch) }
        if wantsToEnable { try await enable(epoch) }
        guard isOn || !preferences.enabled else {
            // Control is on, but macOS offers no limit right now. What belongs to it is kept for later.
            return try await retryWhatIsLeft(epoch)
        }
        guard isOn else { return try await finishOff(epoch) }
        if !isRunning { takeUpControl() }

        var reading = await dependencies.read()
        try goOn(epoch)
        if try await endStrayCut(reading, epoch) {
            reading = await dependencies.read()
            try goOn(epoch)
        }
        try await retryWhatIsLeft(epoch)
        if helperStoppedCut {
            helperStoppedCut = false
            try await turnAdapterOn(epoch)
        }
        try await compareCutWithKey(reading, epoch)
        var found: Int?
        if case .apple = capabilities.backend { found = try await step(epoch) { await $0.readLimit() } }
        try await readOptimizedCharging(reading, epoch)

        // The settings may have changed while this check waited.
        guard isOn else { return wantsAnotherCheck = true }
        noticeSettings()
        lastReading = reading
        guard let input = planInput(forButtons: false) else { return }
        let memoryBefore = memory
        let plan = BatteryPlanner.plan(input, memory: &memory)
        notices += plan.notices
        status = plan.status
        lastPlan = plan
        foundLimit = found
        if isHelperBusy, !needsHelper(input, memoryBefore) { isHelperBusy = false }
        recheckAfter = min(plan.recheckAfter, BatteryPlanner.checkSeconds)
        try await apply(plan, found: found, epoch)
        try await askToChargeNow(plan, epoch)
    }

    /// For a Top Up and the charging steps of a calibration, which the user started: once per step, when
    /// macOS holds the battery back and lets a charge start now, as "Charge to Full Now" does. Never for the limit,
    /// Sailing or the start-charge step, which have no `ChargeStep`. The answer must be from this step, and what
    /// macOS says afterwards is read again, so a hold that stays is still said.
    private func askToChargeNow(_ plan: BatteryPlan, _ epoch: Int) async throws {
        let target = ChargeStep(memory.activity)
        if target != overrideAsked { overrideFailed = false }
        guard let target else { return overrideAsked = nil }
        guard case .heldByOptimizedCharging = plan.status, optimizedCharging?.canOverride == true,
              optimizedChargingStep == target, overrideAsked != target, !limitFailed else { return }
        overrideAsked = target
        let isDone = try await step(epoch) { await $0.overrideOptimizedCharging() }
        overrideFailed = !isDone
        if isDone { optimizedChargingReadAt = nil }
    }

    /// Asks macOS whether Optimized Battery Charging holds the battery, only while the answer could matter: an Apple
    /// limit, the charger on and connected, nothing charging, and the battery below the ceiling that is wanted. Not
    /// again within a minute, and an answer is forgotten once it cannot matter.
    private func readOptimizedCharging(_ reading: BatteryReading, _ epoch: Int) async throws {
        guard mayBeHeldByOptimizedCharging(reading) else {
            optimizedCharging = nil
            optimizedChargingReadAt = nil
            return
        }
        let current = ChargeStep(memory.activity)
        guard hasPassed(Self.optimizedChargingSeconds, since: optimizedChargingReadAt) || current != optimizedChargingStep else {
            return
        }
        optimizedChargingStep = current
        optimizedChargingReadAt = dependencies.now()
        optimizedCharging = try await step(epoch) { await $0.readOptimizedCharging() }
        // The card offers to turn it off only while it holds, so that is when its state is read as well.
        if optimizedCharging?.isEngaged == true {
            optimizedChargingEnabled = try await step(epoch) { await $0.readOptimizedChargingSwitch() }
        }
    }

    // MARK: Optimized Battery Charging switch

    /// For the pane: reads the real state of the switch, which only the user changes. Nothing else calls it.
    public func refreshOptimizedChargingSwitch() async {
        guard !isQuitting else { return }
        optimizedChargingEnabled = await actuator.run { await $0.readOptimizedChargingSwitch() }.value
        publish()
    }

    /// Turns macOS's Optimized Battery Charging on or off, only when the user asks. Reads the state back, and has
    /// the next check say what macOS does now.
    public func setOptimizedCharging(enabled: Bool) async {
        guard !isQuitting else { return }
        optimizedChargingChangeFailure = nil
        let isDone = await actuator.run { await $0.setOptimizedCharging(enabled) }.value
        if !isDone { optimizedChargingChangeFailure = enabled ? .optimizedChargingNotTurnedOn : .optimizedChargingNotChanged }
        optimizedChargingEnabled = await actuator.run { await $0.readOptimizedChargingSwitch() }.value
        // What was read before no longer holds.
        optimizedCharging = nil
        optimizedChargingReadAt = nil
        publish()
        requestCheck()
    }

    private func mayBeHeldByOptimizedCharging(_ reading: BatteryReading) -> Bool {
        guard case .apple = capabilities?.backend, let percent = reading.percent,
              reading.externalConnected, reading.cableConnected != false,
              !reading.isCharging, !actuator.held.isAdapterCut else { return false }
        return percent < wantedCeiling
    }

    /// The highest ceiling that this check can ask for: 100 while Top Up or a calibration charges, else the limit.
    private var wantedCeiling: Int {
        switch memory.activity {
        case .topUp, .calibration: return 100
        case .none, .discharge: return capabilities?.nearestLimit(to: preferences.limit) ?? 100
        }
    }

    /// On the first check and after each wake, a cut that no session holds was left by a helper that was killed.
    /// Until the helper is there to end it, it is known and shown. True when `battery-restore` ran.
    private func endStrayCut(_ reading: BatteryReading, _ epoch: Int) async throws -> Bool {
        // A key that cannot be read says nothing, so the next reading is asked.
        guard looksForStrayCut, let isCut = reading.isAdapterCut else { return false }
        // Without the helper a cut may still be there when it comes.
        looksForStrayCut = helper != .current
        let held = actuator.held
        guard isCut, !held.isSessionOpen else { return false }
        if !held.mayBeCut { try await step(epoch) { $0.noteStrayCut() } }
        // What was already left is tried again with the rest, when its time comes.
        guard helper == .current, !held.hasLeftHardware else { return false }
        try await restoreHardware(epoch)
        return true
    }

    // MARK: The machine

    private func lookAtTheMachine(_ epoch: Int) async throws {
        let now = dependencies.now()
        if removalStart != nil, !isRemovingHelper {
            // Nobody said how the removal went.
            removalStart = nil
            mustAskHelper = true
        }
        let isMissing = capabilities?.backend == BatteryBackend.none
        if capabilities == nil || (mustDetect && (isMissing || isRunning))
            || (isMissing && hasPassed(Self.detectionSeconds, since: lastDetection)) {
            let found = await dependencies.capabilities()
            try goOn(epoch)
            lastDetection = now
            // A Mac does not lose its hardware. A poorer answer after a better one is the SMC or macOS not
            // answering.
            let isPoorer = capabilities.map { known in
                known.backend != .none && (found.backend == .none || !found.hardware.hasAll(of: known.hardware))
            }
            if isPoorer != true { capabilities = found }
            if capabilities?.backend == BatteryBackend.none {
                hasBattery = await dependencies.read().percent != nil
                try goOn(epoch)
            }
        }
        mustDetect = false
        // Before control can end, because that has to release it as well.
        if mayHoldFromLastRun, let capabilities, capabilities.backend == .direct, capabilities.hardware.hasHardware80 {
            mayHoldFromLastRun = false
            try await step(epoch) { $0.rememberHold80() }
        }
        let held = actuator.held
        let needsHelper = isRunning || preferences.enabled || wantsToEnable || held.marker.needsHelper || held.mayHold80
        let isOld = mustAskHelper || (helper != .current && hasPassed(Self.retrySeconds, since: lastHelperQuestion))
        if isHelperWanted || (needsHelper && isOld) {
            let before = helper
            mustAskHelper = false
            isHelperWanted = false
            isAskingHelper = true
            let answer = await dependencies.helperState()
            isAskingHelper = false
            helper = answer
            lastHelperQuestion = now
            // What waited for the helper is tried at once.
            if answer == .current, before != .current { restartRestores() }
            try goOn(epoch)
        }
    }

    /// Also true when the clock was set back.
    func hasPassed(_ seconds: TimeInterval, since date: Date?) -> Bool {
        guard let date else { return true }
        let elapsed = dependencies.now().timeIntervalSince(date)
        return elapsed < 0 || elapsed >= seconds
    }

    var isRemovingHelper: Bool { removalStart.map { !hasPassed(Self.removalSeconds, since: $0) } ?? false }

    /// Whether a command may be sent, opening a session if need be.
    var canUseSession: Bool {
        guard helper == .current, !isRemovingHelper else { return false }
        return actuator.held.isSessionOpen || sessionPause.map { hasPassed($0.seconds, since: $0.since) } ?? true
    }

    func pauseSessions(for seconds: TimeInterval) {
        sessionPause = (dependencies.now(), seconds)
    }

    /// Whether this check would send the helper something if it could.
    private func needsHelper(_ input: BatteryPlanInput, _ memory: BatteryMemory) -> Bool {
        var (input, memory) = (input, memory)
        input.canUseHelper = true
        let held = actuator.held
        let plan = BatteryPlanner.plan(input, memory: &memory)
        return plan.dischargeFloor != nil || limitsDirectly(plan) || held.mayBeCut || held.mayHold80
            || (input.capabilities.hardware.hasLED && ledOff == nil && requestedLight(memory) != .system)
    }

    // MARK: On and off

    var preferences: BatteryPreferences { settingsStore.settings.battery }

    private var isOn: Bool {
        guard let capabilities, capabilities.backend != .none else { return false }
        return preferences.enabled
    }

    /// The limit in force now is kept first, because turning control off has to bring it back.
    private func enable(_ epoch: Int) async throws {
        guard let capabilities, capabilities.backend != .none else { return refuseToEnable() }
        if case .apple = capabilities.backend {
            let result = try await step(epoch) { await $0.recordOriginalLimit() }
            limitFailed = result == .failed
            guard result == .done else { return refuseToEnable() }
        }
        // The user may have changed their mind meanwhile.
        guard wantsToEnable else { return }
        wantsToEnable = false
        settingsStore.settings.battery.enabled = true
        showPowerModule()
    }

    /// Published at once, because the rest of the check can take long.
    private func refuseToEnable() {
        wantsToEnable = false
        publish()
    }

    private func showPowerModule() {
        var module = settingsStore.moduleConfig(for: .power)
        guard !module.enabled else { return }
        module.enabled = true
        settingsStore.updateModule(module)
    }

    private func takeUpControl() {
        isRunning = true
        memory = BatteryMemory()
        seenSettings = nil
        limitFailed = false
        // At launch the user may have hidden the module on purpose.
        if !wasEnabled { showPowerModule() }
        wasEnabled = true
    }

    /// Looks for what only the user does: a raised limit, or Sailing switched off, should charge at once.
    private func noticeSettings() {
        let now = preferences
        defer { seenSettings = now }
        guard let before = seenSettings, before != now, let capabilities else { return }
        let isRaised = capabilities.nearestLimit(to: now.limit) ?? 0 > capabilities.nearestLimit(to: before.limit) ?? 0
        if isRaised || (before.sailing && !now.sailing) { memory.wantsStartCharge = true }
        userActed()
    }

    // MARK: Publishing

    var usesDirectLimit: Bool {
        capabilities?.backend == .direct && (capabilities?.nearestLimit(to: preferences.limit) ?? 100) < 100
    }

    /// `forButtons` leaves out what the user's next action would end anyway.
    private func planInput(forButtons: Bool) -> BatteryPlanInput? {
        guard let capabilities, let lastReading else { return nil }
        var settings = preferences
        if cutsOff != nil {
            settings.automaticDischarge = false
            settings.disconnectWhenHot = false
        }
        let held = actuator.held
        let isHelperThere = forButtons ? helper == .current && !isRemovingHelper : canUseSession
        return BatteryPlanInput(
            reading: lastReading,
            settings: settings,
            capabilities: capabilities,
            canUseHelper: isHelperThere && !held.hasLeftHardware,
            isAdapterCut: held.isAdapterCut,
            now: dependencies.now(),
            optimizedCharging: optimizedCharging
        )
    }

    private var failure: BatteryControlState.Failure? {
        let held = actuator.held
        if held.hasLeftHardware || held.hasLeftSleepOff || held.isMarkerFailing { return .recoveryIncomplete }
        // While the limit only waits for the helper, what is wrong with the helper says more.
        let isHelperToBlame = isLimitWaiting && (cutsOff == .helperStopped || isHelperBusy)
        if limitFailed, !isHelperToBlame { return .limitNotSet }
        if isAdapterStuck { return .chargerStuck }
        // What waits for the user comes before what passes by itself.
        return cutsOff ?? ledOff ?? (isHelperBusy ? .helperBusy : nil) ?? (overrideFailed ? .chargeNowRefused : nil)
            ?? optimizedChargingChangeFailure
    }

    /// From what the charger and the helper have answered, not from what failed: a step that was left out failed
    /// nowhere.
    private var isLimitConfirmed: Bool {
        guard isRunning, let lastPlan, let capabilities else { return false }
        let held = actuator.held
        if case .apple = capabilities.backend {
            // Another one may have been found and left alone.
            return held.appleLimit == lastPlan.ceiling && foundLimit ?? lastPlan.ceiling == lastPlan.ceiling
        }
        return isHeldDirectly(lastPlan, held) && (held.isSessionOpen || !limitsDirectly(lastPlan))
    }

    private func blocker(for activity: BatteryActivity) -> BatteryPauseReason? {
        guard isRunning, let input = planInput(forButtons: true) else { return nil }
        return BatteryPlanner.blocker(for: activity, input, memory: memory)
    }

    private func publish() {
        var next = state
        next.capabilities = capabilities
        next.helper = helper
        if let capabilities {
            switch capabilities.backend {
            case .none: (next.availability, next.limitChoices) = (.unsupported, [])
            case .apple(let limits): next.limitChoices = limits
            case .direct: next.limitChoices = Array(BatteryPreferences.limitRange)
            }
            if capabilities.backend != .none {
                next.availability = isRunning ? .on : .off
            }
            next.sailingLowerBound = BatteryPlanner.sailingLowerBound(preferences, capabilities)
        }
        next.isTurningOn = wantsToEnable
        next.limit = capabilities?.nearestLimit(to: preferences.limit) ?? preferences.limit
        next.hasReading = isRunning && lastReading != nil
        next.percent = lastReading?.percent
        next.isCharging = isRunning && lastReading?.isCharging == true
        next.status = status
        next.isLimitConfirmed = isLimitConfirmed
        next.ceiling = next.isLimitConfirmed ? lastPlan?.ceiling : nil
        next.activity = memory.activity
        next.isAdapterPaused = actuator.held.isAdapterCut
        next.topUpBlocker = blocker(for: .topUp)
        next.dischargeBlocker = blocker(for: .discharge)
        next.calibrationBlocker = blocker(for: newCalibration)
        next.failure = failure
        next.optimizedChargingEnabled = optimizedChargingEnabled
        next.usesTwelveHourClock = settingsStore.settings.units.timeFormat == .twelveHour
        if next != state { state = next }
        // After the state, so that whoever is told finds out how it went.
        let due = notices
        notices = []
        due.forEach { onNotice?($0) }
    }

    func announcePause(_ isPaused: Bool) {
        guard isPaused != isPauseAnnounced else { return }
        isPauseAnnounced = isPaused
        onAdapterPause?(isPaused)
    }

    /// An open session must be renewed in time, which App Nap would delay. A calibration also keeps the Mac
    /// from sleeping by itself.
    func holdActivities(_ wanted: ProcessInfo.ActivityOptions) {
        guard wanted != heldActivities else { return }
        let before = activities
        activities = [.userInitiatedAllowingIdleSystemSleep, .idleSystemSleepDisabled]
            .filter { wanted.contains($0) }
            .map { ProcessInfo.processInfo.beginActivity(options: $0, reason: "Battery control") }
        heldActivities = wanted
        before.forEach { ProcessInfo.processInfo.endActivity($0) }
    }
}
