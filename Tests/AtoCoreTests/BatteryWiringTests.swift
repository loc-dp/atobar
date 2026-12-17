@testable import AtoCore
@testable import MenuUI
@testable import RulesKit
import Combine
import SettingsKit
import SMCKit
import XCTest

/// What everything here was asked to do, in order.
private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    func clear() { lock.withLock { items = [] } }
    var all: [String] { lock.withLock { items } }
}

/// A battery that runs on a desk: the Apple limit, a helper session, and answers that a test can change.
private final class Bench: ChargeLimiting, BatterySessionControlling, @unchecked Sendable {
    let steps = Steps()
    let events: AsyncStream<BatterySessionReport>
    private let sink: AsyncStream<BatterySessionReport>.Continuation
    private let lock = NSLock()
    private var limit = 100
    private var session: BatterySessionID?
    private var sessions = 0
    private var _helper = HelperState.current
    private var _restoreWorks = true
    private var _questions = 0
    private var _limitDelay = 0.0

    init() { (events, sink) = AsyncStream.makeStream() }

    var helper: HelperState {
        get { lock.withLock { _helper } }
        set { lock.withLock { _helper = newValue } }
    }
    var restoreWorks: Bool {
        get { lock.withLock { _restoreWorks } }
        set { lock.withLock { _restoreWorks = newValue } }
    }
    var limitDelay: Double {
        get { lock.withLock { _limitDelay } }
        set { lock.withLock { _limitDelay = newValue } }
    }
    /// How often the battery controller asked the helper.
    var questions: Int { lock.withLock { _questions } }
    var isSessionOpen: Bool { lock.withLock { session != nil } }

    func availableLimits() async -> [Int] { [80, 85, 90, 95, 100] }
    func currentLimit() async throws -> Int { lock.withLock { limit } }
    func setLimit(_ percent: Int) async throws {
        if limitDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(limitDelay * 1e9)) }
        steps.add("limit \(percent)")
        lock.withLock { limit = percent }
    }

    func open() async throws -> BatterySessionID {
        lock.withLock {
            if let session { return session }
            sessions += 1
            session = BatterySessionID(sessions)
            return BatterySessionID(sessions)
        }
    }
    func send(_ command: BatteryCommand, in session: BatterySessionID) async throws {
        guard lock.withLock({ self.session == session }) else { throw BatterySessionError.ended }
        steps.add(command.line)
    }
    func stop() async -> Bool {
        steps.add("stop")
        lock.withLock { session = nil }
        return true
    }
    func stopForQuit() -> Bool {
        steps.add("stopForQuit")
        lock.withLock { session = nil }
        return true
    }
    func keepAlive() {}

    func killHelper() {
        guard let ended = lock.withLock({ defer { session = nil }; return session }) else { return }
        sink.yield(BatterySessionReport(session: ended, event: .ended))
    }

    func dependencies(marker: URL) -> BatteryControlDependencies {
        BatteryControlDependencies(
            read: {
                BatteryReading(percent: 90, externalConnected: true, cableConnected: true, temperatureCelsius: 30)
            },
            capabilities: {
                BatteryCapabilities.resolve(
                    hasBattery: true, appleLimits: [80, 85, 90, 95, 100],
                    hardware: BatteryHardware(canDischarge: true)
                )
            },
            helperState: {
                self.lock.withLock { self._questions += 1 }
                return self.helper
            },
            limiter: self,
            session: self,
            restoreHardware: {
                self.steps.add("restoreHardware")
                return self.restoreWorks
            },
            isSleepDisabled: { false },
            marker: BatteryMarkerStore(url: marker),
            now: { Date() }
        )
    }
}

@MainActor
final class BatteryWiringTests: XCTestCase {
    private var folder: URL!
    private var bench: Bench!
    private var settings: SettingsStore!
    private var steps: Steps { bench.steps }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("battery-wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        bench = Bench()
        settings = SettingsStore(fileURL: folder.appendingPathComponent("config.json"), saveDelay: 60)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Control is on at a limit of 80 and the battery is at 90%.
    private func runningController() async -> BatteryController {
        settings.settings.battery.enabled = true
        let controller = BatteryController(
            dependencies: bench.dependencies(marker: folder.appendingPathComponent("marker.json")),
            settingsStore: settings,
            timing: .init(checksByItself: false)
        )
        await controller.check()
        XCTAssertEqual(controller.state.availability, .on)
        steps.clear()
        return controller
    }

    private func dischargingController() async -> BatteryController {
        let controller = await runningController()
        controller.startDischarge()
        await controller.check()
        XCTAssertTrue(controller.state.isAdapterPaused)
        steps.clear()
        return controller
    }

    private func wait(
        for what: String, seconds: TimeInterval = 5, _ condition: () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "timed out: \(what)", file: file, line: line)
    }

    private func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    // MARK: Charge limit in history

    private func state(
        _ availability: BatteryControlState.Availability = .on, limit: Int = 80, ceiling: Int? = nil,
        confirmed: Bool = true
    ) -> BatteryControlState {
        var state = BatteryControlState()
        state.availability = availability
        state.limit = limit
        state.isLimitConfirmed = confirmed
        state.ceiling = ceiling ?? limit
        return state
    }

    func testChargeLimitIsRecordedOnlyWhileItIsInForce() {
        XCTAssertEqual(state().recordedChargeLimit, 80)
        XCTAssertEqual(state(limit: 95).recordedChargeLimit, 95)
        XCTAssertNil(state(.off).recordedChargeLimit)
        XCTAssertNil(state(.unsupported).recordedChargeLimit)
        XCTAssertNil(state(.checking).recordedChargeLimit)
        XCTAssertNil(state(confirmed: false).recordedChargeLimit)
        XCTAssertNil(state(limit: 100).recordedChargeLimit, "100 is no limit")
        XCTAssertEqual(state(limit: 90, ceiling: 80).recordedChargeLimit, 80, "the ceiling in force, not the limit")
        XCTAssertNil(state(limit: 80, ceiling: 100).recordedChargeLimit, "charging to full holds nothing")
        var unconfirmed = state()
        unconfirmed.ceiling = nil
        XCTAssertNil(unconfirmed.recordedChargeLimit)
    }

    func testRunningControllerGivesItsLimitToTheSample() async {
        let controller = await runningController()
        XCTAssertEqual(controller.state.recordedChargeLimit, 80)
        settings.settings.battery.enabled = false
        await controller.check()
        XCTAssertNil(controller.state.recordedChargeLimit)
    }

    // MARK: Quit

    /// What the sequence gave `prepare` to call when the battery is ready.
    private var isReady: (@Sendable () -> Void)?

    private func begin(_ quit: QuitSequence, needsTime: Bool = true) -> QuitSequence.Answer {
        let steps = steps
        return quit.begin(
            needsTime: needsTime,
            releaseFans: { steps.add("fans") },
            prepare: {
                steps.add("prepare")
                isReady = $0
            },
            reply: { steps.add("reply") }
        )
    }

    func testQuitWithNothingToUndoIsAsBefore() async {
        let quit = QuitSequence(limit: 0.05)
        XCTAssertEqual(begin(quit, needsTime: false), .now)
        XCTAssertFalse(quit.hasBegun)
        quit.waitOutTheRest { XCTFail("nothing to wait for"); return true }
        await pause(0.1)
        XCTAssertEqual(steps.all, [])
    }

    func testQuitReleasesTheFansThenWaitsForTheBattery() async {
        let quit = QuitSequence(limit: 60)
        XCTAssertEqual(begin(quit), .later)
        XCTAssertTrue(quit.hasBegun)
        isReady?()
        XCTAssertEqual(steps.all, ["fans", "prepare"], "no reply before the app knows that it has to wait")
        await wait(for: "reply") { steps.all.last == "reply" }
        XCTAssertEqual(steps.all, ["fans", "prepare", "reply"])
        XCTAssertEqual(begin(quit), .now, "the battery is ready")
        XCTAssertTrue(quit.hasBegun)
    }

    func testQuitRepliesOnceWhenTheBatteryIsLate() async {
        let quit = QuitSequence(limit: 0.05)
        XCTAssertEqual(begin(quit), .later)
        await wait(for: "reply") { steps.all.contains("reply") }
        isReady?()
        await pause(0.05)
        XCTAssertEqual(steps.all, ["fans", "prepare", "reply"])
    }

    func testQuitRepliesOnceWhenTheBatteryIsEarly() async {
        let quit = QuitSequence(limit: 0.05)
        XCTAssertEqual(begin(quit), .later)
        isReady?()
        await pause(0.2)
        XCTAssertEqual(steps.all, ["fans", "prepare", "reply"])
    }

    func testSecondQuitDuringTheWaitStartsNothingNew() async {
        let quit = QuitSequence(limit: 60)
        XCTAssertEqual(begin(quit), .later)
        XCTAssertEqual(begin(quit), .later)
        XCTAssertEqual(steps.all, ["fans", "prepare"])
        isReady?()
        await wait(for: "reply") { steps.all.contains("reply") }
        await pause(0.05)
        XCTAssertEqual(steps.all, ["fans", "prepare", "reply"])
    }

    /// AppKit ends the app without a reply when the user quits again during the wait.
    func testAppThatEndsDuringTheWaitWaitsForTheRestAndDoesNotReply() async {
        let quit = QuitSequence(limit: 60)
        _ = begin(quit)
        var asked = 0
        quit.waitOutTheRest {
            asked += 1
            return asked == 3
        }
        XCTAssertEqual(asked, 3)
        isReady?()
        await pause(0.05)
        XCTAssertFalse(steps.all.contains("reply"))
    }

    func testAppThatEndsDuringTheWaitKeepsTheLimit() {
        let quit = QuitSequence(limit: 0.1)
        let start = ProcessInfo.processInfo.systemUptime
        _ = begin(quit)
        quit.waitOutTheRest { false }
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.1)
    }

    /// These two run on the main queue, so nothing else on it can: that is how it is when a block on that queue
    /// asks the app to quit.
    func testQuitWaitsForTheBatteryWhileTheMainQueueIsBlocked() async {
        let quit = QuitSequence(limit: 60)
        _ = begin(quit)
        XCTAssertEqual(steps.all, ["fans", "prepare"], "started at once")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05, execute: DispatchWorkItem(block: isReady!))
        runLoopUntilReply()
        XCTAssertEqual(steps.all, ["fans", "prepare", "reply"])
    }

    func testQuitKeepsTheLimitWhileTheMainQueueIsBlocked() async {
        let quit = QuitSequence(limit: 0.05)
        _ = begin(quit)
        runLoopUntilReply()
        XCTAssertEqual(steps.all, ["fans", "prepare", "reply"])
    }

    private func runLoopUntilReply() {
        let deadline = Date().addingTimeInterval(5)
        while !steps.all.contains("reply"), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testQuitDuringTopUpPutsTheLimitBackBeforeTheReply() async {
        let controller = await runningController()
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(steps.all, ["limit 100"])
        steps.clear()

        let quit = QuitSequence()
        let steps = steps
        let answer = quit.begin(
            needsTime: controller.needsTimeToQuit,
            releaseFans: { steps.add("fans") },
            prepare: { isReady in
                Task {
                    await controller.prepareForQuit()
                    isReady()
                }
            },
            reply: { steps.add("reply") }
        )
        XCTAssertEqual(answer, .later)
        await wait(for: "reply") { steps.all.last == "reply" }
        XCTAssertEqual(steps.all, ["fans", "limit 80", "reply"])
        XCTAssertFalse(controller.needsTimeToQuit)
    }

    func testSecondQuitStillPutsTheLimitBack() async {
        let controller = await runningController()
        controller.startTopUp()
        await controller.check()
        steps.clear()
        bench.limitDelay = 0.2

        let quit = QuitSequence()
        let steps = steps
        _ = quit.begin(
            needsTime: controller.needsTimeToQuit, releaseFans: {},
            prepare: { isReady in
                Task {
                    steps.add("prepare")
                    await controller.prepareForQuit()
                    isReady()
                }
            },
            reply: { steps.add("reply") }
        )
        await wait(for: "start") { steps.all.contains("prepare") }
        quit.waitOutTheRest { !controller.needsTimeToQuit }
        controller.stopForQuit()
        XCTAssertEqual(steps.all, ["prepare", "limit 80", "stopForQuit"])
    }

    func testQuitNeedsNoTimeWhileControlIsOff() async {
        let controller = BatteryController(
            dependencies: bench.dependencies(marker: folder.appendingPathComponent("marker.json")),
            settingsStore: settings,
            timing: .init(checksByItself: false)
        )
        await controller.check()
        XCTAssertFalse(controller.needsTimeToQuit)
        XCTAssertEqual(steps.all, [])
    }

    // MARK: Notices

    func testNoticeTexts() {
        let texts: [(BatteryNotice, String)] = [
            (.calibrationDone, "Calibration finished"),
            (.calibrationCancelled, "Calibration was cancelled"),
            (.calibrationTimedOut, "Calibration stopped after 24 hours"),
            (.helperStopped(.notAffected), "The battery helper stopped."),
            (.helperStopped(.backOn), "The battery helper stopped. Power from the charger is back on."),
            (.helperStopped(.notConfirmed), "The battery helper stopped. Open Settings > Battery for what to do."),
            (.scheduledCalibrationSkipped, "A scheduled calibration was skipped because the Mac is not plugged in.")
        ]
        for (notice, text) in texts { XCTAssertEqual(notice.message, text) }
    }

    func testStoppedHelperOnlyPromisesPowerAfterARestoreThatWorked() async {
        for (works, notice) in [(true, BatteryNotice.helperStopped(.backOn)), (false, .helperStopped(.notConfirmed))] {
            bench = Bench()
            bench.restoreWorks = works
            let controller = await dischargingController()
            var messages: [String] = []
            controller.onNotice = { messages.append($0.message) }
            bench.killHelper()
            await pause(0.05)
            await controller.check()
            XCTAssertTrue(steps.all.contains("restoreHardware"))
            XCTAssertEqual(messages, [notice.message])
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("marker.json"))
        }
    }

    // MARK: Helper

    func testInstallButtonSaysWhatItDoes() {
        let title = FanHelperInstallController.buttonTitle
        XCTAssertEqual(title(.notInstalled, false), "Enable Fan Control…")
        XCTAssertEqual(title(.current, false), "Enable Fan Control…")
        XCTAssertEqual(title(.outdated, false), "Update Helper…")
        XCTAssertEqual(title(.notInstalled, true), "Enable…")
        XCTAssertEqual(title(.outdated, true), "Update Helper…")
    }

    func testInstallIsOfferedForAnOldHelperAlsoWhileTheFansWork() {
        let offers = FanHelperInstallController.offersInstall
        XCTAssertTrue(offers(.outdated, true))
        XCTAssertTrue(offers(.outdated, false))
        XCTAssertTrue(offers(.notInstalled, false))
        XCTAssertTrue(offers(.current, false))
        XCTAssertFalse(offers(.current, true))
        // Before the battery controller has asked.
        XCTAssertFalse(offers(.notInstalled, true))
    }

    private func makeTelemetry() -> TelemetryCoordinator {
        TelemetryCoordinator(settingsStore: settings, historyStore: nil)
    }

    private func makeInstaller(
        outcome: FanHelperInstallOutcome, fansWork: Bool = true, helperAfterwards: HelperState? = nil,
        confirms: Bool = true
    ) -> FanHelperInstallController {
        let bench = bench!
        func run(_ name: String) async -> FanHelperInstallOutcome {
            bench.steps.add(bench.isSessionOpen ? "\(name) during a session" : name)
            try? await Task.sleep(nanoseconds: 20_000_000)
            if let helperAfterwards { bench.helper = helperAfterwards }
            return outcome
        }
        return FanHelperInstallController(operations: .init(
            install: { _ in await run("install") },
            uninstall: { _ in await run("uninstall") },
            isHelperPresent: { bench.helper != .notInstalled },
            helperState: { bench.helper },
            refreshFans: { _ in
                bench.steps.add("fans")
                return fansWork
            },
            confirmUpdate: { question in
                bench.steps.add("asked: \(question)")
                return confirms
            }
        ))
    }

    /// Replacing the helper ends what runs, so that is asked first, and nothing ends when the answer is no.
    func testUpdateDuringAnActivityAsksFirst() async {
        for confirms in [false, true] {
            bench = Bench()
            // Present, so the install replaces it, as an update or a repair does.
            let controller = await dischargingController()
            let installer = makeInstaller(outcome: .succeeded, helperAfterwards: .current, confirms: confirms)
            installer.follow(controller)
            var results: [Bool] = []
            installer.install(telemetry: makeTelemetry()) { results.append($0) }
            await wait(for: "end") { !installer.isBusy }
            let asked = steps.all.filter { $0.hasPrefix("asked") }
            XCTAssertEqual(asked, ["asked: The discharge that runs now stops. macOS asks for your password next."])
            XCTAssertEqual(steps.all.contains("install"), confirms)
            XCTAssertEqual(controller.state.activity == .discharge, !confirms, "nothing ends before the answer")
            XCTAssertEqual(results, [confirms])
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("marker.json"))
        }
        // Nothing runs, so there is nothing to ask.
        bench = Bench()
        bench.helper = .outdated
        let controller = await runningController()
        let installer = makeInstaller(outcome: .succeeded, helperAfterwards: .current, confirms: false)
        installer.follow(controller)
        installer.install(telemetry: makeTelemetry())
        await wait(for: "end") { !installer.isBusy }
        XCTAssertFalse(steps.all.contains { $0.hasPrefix("asked") })
        XCTAssertTrue(steps.all.contains("install"))
    }

    func testInstallClosesTheSessionFirstAndFreesTheHelperInEveryOutcome() async {
        let outcomes: [(FanHelperInstallOutcome, error: String?)] = [
            (.succeeded, nil), (.cancelled, nil), (.failed("visudo failed"), "visudo failed")
        ]
        for (outcome, error) in outcomes {
            bench = Bench()
            let controller = await dischargingController()
            let installer = makeInstaller(outcome: outcome)
            installer.follow(controller)
            var results: [Bool] = []
            installer.install(telemetry: makeTelemetry()) { results.append($0) }
            XCTAssertTrue(installer.isBusy)
            await wait(for: "end of \(outcome)") { !installer.isBusy }
            XCTAssertEqual(steps.all.first { $0.hasPrefix("install") }, "install", "\(outcome)")
            XCTAssertTrue(steps.all.prefix { $0 != "install" }.contains("stop"), "\(outcome): \(steps.all)")
            XCTAssertEqual(results, [true], "\(outcome)")
            XCTAssertEqual(installer.errorMessage, error)
            // Only a controller that was told uses the helper again.
            controller.startDischarge()
            await controller.check()
            XCTAssertTrue(controller.state.isAdapterPaused, "\(outcome)")
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("marker.json"))
        }
    }

    func testInstallTellsWhetherTheHelperIsCurrent() async {
        let cases: [(FanHelperInstallOutcome, before: HelperState, after: HelperState?, expected: Bool)] = [
            (.succeeded, .notInstalled, .current, true), (.succeeded, .outdated, .current, true),
            (.succeeded, .outdated, nil, false), (.cancelled, .notInstalled, nil, false),
            (.cancelled, .outdated, nil, false), (.failed("no"), .notInstalled, nil, false)
        ]
        for (outcome, before, after, expected) in cases {
            bench = Bench()
            bench.helper = before
            let controller = await runningController()
            let installer = makeInstaller(outcome: outcome, helperAfterwards: after)
            installer.follow(controller)
            XCTAssertEqual(installer.helper, before)
            var results: [Bool] = []
            installer.install(telemetry: makeTelemetry()) { isCurrent in
                results.append(isCurrent)
                XCTAssertFalse(installer.isBusy)
                XCTAssertEqual(controller.state.helper == .current, isCurrent, "known before anybody acts on it")
            }
            await wait(for: "\(outcome)") { !installer.isBusy }
            await pause(0.05)
            XCTAssertEqual(results, [expected], "\(outcome) from \(before)")
            XCTAssertEqual(installer.helper, after ?? before)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("marker.json"))
        }
    }

    /// The buttons look at `isBusy` and `helper`, so they must not see the end with the old state.
    func testInstallIsBusyUntilTheNewStateIsKnown() async {
        for waits in [false, true] {
            bench = Bench()
            bench.helper = .outdated
            let controller = await runningController()
            let installer = makeInstaller(outcome: .succeeded, helperAfterwards: .current)
            installer.follow(controller)
            var atTheEnd: [HelperState] = []
            let watch = installer.$isBusy.dropFirst().filter { !$0 }.sink { _ in atTheEnd.append(installer.helper) }
            installer.install(telemetry: makeTelemetry(), onFinished: waits ? { _ in } : nil)
            await wait(for: "end") { !installer.isBusy }
            XCTAssertEqual(atTheEnd, [.current])
            watch.cancel()
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("marker.json"))
        }
    }

    func testOnlyTheFirstInstallLetsATopUpGoOn() async {
        for (before, goesOn) in [(HelperState.notInstalled, true), (.outdated, false), (.current, false)] {
            bench = Bench()
            bench.helper = before
            let controller = await runningController()
            controller.startTopUp()
            await controller.check()
            let installer = makeInstaller(outcome: .succeeded, helperAfterwards: .current)
            installer.follow(controller)
            installer.install(telemetry: makeTelemetry())
            await wait(for: "end") { !installer.isBusy }
            XCTAssertEqual(controller.state.activity, goesOn ? .topUp : .none, "\(before)")
            XCTAssertEqual(installer.helper, .current)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("marker.json"))
        }
    }

    func testTheHelperIsAskedOnlyForThePlacesThatShowItWhileControlIsOff() async {
        bench.helper = .outdated
        let controller = BatteryController(
            dependencies: bench.dependencies(marker: folder.appendingPathComponent("marker.json")),
            settingsStore: settings,
            timing: .init(checksByItself: false)
        )
        let installer = makeInstaller(outcome: .succeeded)
        installer.follow(controller)
        await controller.check()
        await controller.check()
        XCTAssertEqual(bench.questions, 0)
        XCTAssertEqual(installer.helper, .notInstalled)

        installer.askHelper()
        await controller.check()
        XCTAssertEqual(installer.helper, .outdated)
        installer.askHelper()
        await controller.check()
        XCTAssertEqual(bench.questions, 1, "known by now")
    }

    func testInstallRequestsDuringAnInstallAreAllAnsweredOnce() async {
        let installer = makeInstaller(outcome: .succeeded)
        var results: [String] = []
        installer.install(telemetry: makeTelemetry()) { results.append("first \($0)") }
        installer.install(telemetry: makeTelemetry()) { results.append("second \($0)") }
        await wait(for: "end") { !installer.isBusy }
        await pause(0.05)
        XCTAssertEqual(results, ["first true", "second true"])
        XCTAssertEqual(steps.all, ["install", "fans"])
        installer.install(telemetry: makeTelemetry())
        await wait(for: "end") { !installer.isBusy }
        XCTAssertEqual(results.count, 2, "the next install is not theirs")
    }

    func testInstallWithoutAnybodyWaitingWorksAsBefore() async {
        let installer = makeInstaller(outcome: .succeeded, fansWork: false)
        installer.install(telemetry: makeTelemetry())
        await wait(for: "end") { !installer.isBusy }
        XCTAssertEqual(steps.all, ["install", "fans"])
        XCTAssertEqual(
            installer.errorMessage, "Helper was installed, but AtoBar could not run it yet. Try restarting AtoBar."
        )
    }

    func testUninstallClosesTheSessionFirstAndFreesTheHelperWhenCancelled() async {
        let controller = await dischargingController()
        let installer = makeInstaller(outcome: .cancelled)
        installer.follow(controller)
        installer.uninstall(telemetry: makeTelemetry(), fanMode: nil, battery: controller)
        var results: [Bool] = []
        installer.install(telemetry: makeTelemetry()) { results.append($0) }
        await wait(for: "end") { !installer.isBusy }
        XCTAssertTrue(steps.all.prefix { $0 != "uninstall" }.contains("stop"), "\(steps.all)")
        XCTAssertFalse(steps.all.contains("install"), "one at a time")
        XCTAssertEqual(results, [true])
        controller.startDischarge()
        await controller.check()
        XCTAssertTrue(controller.state.isAdapterPaused)
    }

    func testUninstallLeavesTheBatteryWithoutAHelper() async {
        let controller = await dischargingController()
        let installer = makeInstaller(outcome: .succeeded, helperAfterwards: .notInstalled)
        installer.follow(controller)
        installer.uninstall(telemetry: makeTelemetry(), fanMode: nil, battery: controller)
        await wait(for: "end") { !installer.isBusy }
        await controller.check()
        XCTAssertEqual(installer.helper, .notInstalled)
        XCTAssertFalse(bench.isSessionOpen)
        XCTAssertNotNil(controller.state.dischargeBlocker)
    }
}
