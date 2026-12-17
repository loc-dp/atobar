@testable import AtoCore
@testable import MenuUI
@testable import RulesKit
import SettingsKit
import SMCKit
import XCTest

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private struct FakeLimiter: ChargeLimiting {
    func availableLimits() async -> [Int] { [80, 85, 90, 95, 100] }
    func currentLimit() async throws -> Int { 100 }
    func setLimit(_ percent: Int) async throws {}
}

private struct FakeSession: BatterySessionControlling {
    let events = AsyncStream<BatterySessionReport> { _ in }
    func open() async throws -> BatterySessionID { BatterySessionID(1) }
    func send(_ command: BatteryCommand, in session: BatterySessionID) async throws {}
    func keepAlive() {}
    func stop() async -> Bool { true }
    func stopForQuit() -> Bool { true }
}

/// A controller on fakes only: nothing here reaches the SMC, the helper or the real settings.
@MainActor
final class BatteryRequestsTests: XCTestCase {
    private static let full = BatteryHardware(canDischarge: true, hasLED: true)
    private static let apple = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [80, 85, 90, 95, 100], hardware: full)
    private static let plain = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [80, 85, 90, 95, 100], hardware: BatteryHardware()
    )
    /// A Mac with its own keys: a limit under the battery does not run it down by itself, so a discharge has work.
    private static let direct = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [], hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true, hasLED: true)
    )
    private static let noBattery = BatteryCapabilities.resolve(hasBattery: false, appleLimits: [], hardware: BatteryHardware())

    private var folder: URL!
    private var settings: SettingsStore!
    private let capabilities = Box(BatteryRequestsTests.apple)
    private let reading = Box(BatteryReading())
    private let now = Box(Date(timeIntervalSince1970: 1_800_000_000))

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("battery-requests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        settings = SettingsStore(fileURL: folder.appendingPathComponent("config.json"), saveDelay: 60)
        reading.value = BatteryReading(
            percent: 80, externalConnected: true, cableConnected: true, temperatureCelsius: 30, isAdapterCut: false
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Bench

    private func makeController() -> BatteryController {
        let (reading, capabilities, now) = (reading, capabilities, now)
        let dependencies = BatteryControlDependencies(
            read: { reading.value },
            capabilities: { capabilities.value },
            helperState: { .current },
            limiter: FakeLimiter(),
            session: FakeSession(),
            restoreHardware: { true },
            isSleepDisabled: { false },
            marker: BatteryMarkerStore(url: folder.appendingPathComponent("marker/battery-recovery.json")),
            now: { now.value }
        )
        return BatteryController(
            dependencies: dependencies, settingsStore: settings, timing: .init(checksByItself: false)
        )
    }

    /// Control is on, at a limit of 80, and one check has run.
    private func runningController(_ change: (inout BatteryPreferences) -> Void = { _ in }) async -> BatteryController {
        settings.settings.battery.enabled = true
        change(&settings.settings.battery)
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(controller.state.availability, .on)
        return controller
    }

    private func requests(_ controller: BatteryController) -> BatteryRequests {
        BatteryRequests(controller: controller, settingsStore: settings)
    }

    private let everyRequest: [BatteryRequest] = [
        .setLimit(90), .topUp, .stopTopUp, .discharge, .stopDischarge, .calibrate, .stopCalibration,
        .sailing(true), .sailing(false), .light(.amber)
    ]

    // MARK: While control is not on

    func testNothingChangesWhileControlIsOff() async {
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(controller.state.availability, .off)
        let before = settings.settings.battery
        let requests = requests(controller)
        for request in everyRequest {
            XCTAssertEqual(requests.perform(request), .controlOff, "\(request)")
        }
        await controller.check()
        XCTAssertEqual(settings.settings.battery, before)
        XCTAssertFalse(settings.settings.battery.enabled, "a request never turns control on")
        XCTAssertEqual(controller.state.availability, .off)
    }

    func testNothingChangesBeforeTheFirstCheck() {
        settings.settings.battery.enabled = true
        let controller = makeController()
        XCTAssertEqual(controller.state.availability, .checking)
        let before = settings.settings.battery
        let requests = requests(controller)
        for request in everyRequest {
            XCTAssertEqual(requests.perform(request), .controlOff, "\(request)")
        }
        XCTAssertEqual(settings.settings.battery, before)
    }

    func testMacWithoutBatteryControlIsUnsupported() async {
        capabilities.value = Self.noBattery
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(controller.state.availability, .unsupported)
        for request in everyRequest {
            XCTAssertEqual(requests(controller).perform(request), .unsupported, "\(request)")
        }
    }

    // MARK: Limit

    func testLimitIsRoundedToWhatTheMacOffers() async {
        let controller = await runningController()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.setLimit(87)), .done(limit: 85))
        XCTAssertEqual(settings.settings.battery.limit, 85)
        XCTAssertEqual(requests.perform(.setLimit(90)), .done(limit: 90))
        XCTAssertEqual(requests.perform(.setLimit(5)), .done(limit: 80), "20 is the lowest request, 80 the lowest limit")
        XCTAssertEqual(requests.perform(.setLimit(500)), .done(limit: 100))
    }

    func testLimitOnAMacWithItsOwnKeysTakesAnyPercentage() async {
        capabilities.value = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [], hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true, hasLED: true)
        )
        let controller = await runningController()
        XCTAssertEqual(requests(controller).perform(.setLimit(87)), .done(limit: 87))
    }

    // MARK: Top Up, discharge, calibration

    func testTopUpStartsAndStops() async {
        let controller = await runningController()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.stopTopUp), .notRunning)
        XCTAssertEqual(requests.perform(.topUp), .done(limit: nil))
        XCTAssertEqual(controller.state.activity, .topUp)
        XCTAssertEqual(requests.perform(.topUp), .done(limit: nil), "already running")
        XCTAssertEqual(controller.state.activity, .topUp)
        XCTAssertEqual(requests.perform(.stopDischarge), .notRunning)
        XCTAssertEqual(requests.perform(.stopCalibration), .notRunning)
        XCTAssertEqual(controller.state.activity, .topUp, "a stop for another activity leaves it be")
        XCTAssertEqual(requests.perform(.stopTopUp), .done(limit: nil))
        XCTAssertEqual(controller.state.activity, .none)
        XCTAssertEqual(requests.perform(.stopTopUp), .notRunning)
    }

    func testStartedCalibrationIsNotRestartedByAnotherRequest() async {
        let controller = await runningController()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.calibrate), .done(limit: nil))
        guard case .calibration(_, let startedAt, _) = controller.state.activity else { return XCTFail("not calibrating") }
        now.value += 60
        XCTAssertEqual(requests.perform(.calibrate), .done(limit: nil))
        guard case .calibration(_, let again, _) = controller.state.activity else { return XCTFail("not calibrating") }
        XCTAssertEqual(again, startedAt)
        XCTAssertEqual(requests.perform(.stopCalibration), .done(limit: nil))
        XCTAssertEqual(controller.state.activity, .none)
    }

    func testDischargeStartsAndStops() async {
        capabilities.value = Self.direct
        reading.value.percent = 90
        let controller = await runningController { $0.limit = 80 }
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.discharge), .done(limit: nil))
        XCTAssertEqual(controller.state.activity, .discharge)
        XCTAssertEqual(requests.perform(.stopDischarge), .done(limit: nil))
        XCTAssertEqual(controller.state.activity, .none)
    }

    /// A controller after one check at `percent`. More checks in a row would have it adopt the fake limiter's 100.
    private func controllerAt(
        limit: Int, percent: Int, capabilities own: BatteryCapabilities? = nil, current: Int? = nil
    ) async -> BatteryController {
        reading.value.percent = percent
        reading.value.batteryCurrentMa = current
        capabilities.value = own ?? Self.direct
        return await runningController { $0.limit = limit }
    }

    func testDischargeIsRefusedWithNothingToDischarge() async throws {
        // Limit 100: there is no level to run down to.
        let full = await controllerAt(limit: 100, percent: 100)
        XCTAssertEqual(requests(full).perform(.discharge), .nothingToDo(.limitIsFull))
        XCTAssertEqual(requests(full).refusal(to: .discharge, replacing: true), .nothingToDo(.limitIsFull))
        XCTAssertEqual(full.state.activity, BatteryActivity.none)

        // At the limit, or below it.
        for percent in [80, 62] {
            let atLimit = await controllerAt(limit: 80, percent: percent)
            XCTAssertEqual(requests(atLimit).perform(.discharge), .nothingToDo(.atLimit), "\(percent)%")
            XCTAssertEqual(requests(atLimit).refusal(to: .discharge, replacing: false), .nothingToDo(.atLimit))
            XCTAssertThrowsError(try requests(atLimit).needsQuestion(before: .discharge)) {
                XCTAssertEqual($0 as? BatteryRequestFailure, .nothingToDo(.atLimit))
            }
            XCTAssertEqual(atLimit.state.activity, BatteryActivity.none)
        }

        // Above the limit it begins, and asking is allowed. That holds on a Mac with the Apple limit too, also
        // while macOS runs the battery down by itself: AtoBar's own discharge gives a Stop, and the status is a guess
        // that must not take the action away.
        for current in [nil, -1_200] as [Int?] {
            let apple = await controllerAt(limit: 80, percent: 90, capabilities: Self.apple, current: current)
            XCTAssertEqual(apple.state.status, current == nil ? .holding(at: 90) : .comingDown(to: 80), "\(String(describing: current))")
            XCTAssertNil(requests(apple).refusal(to: .discharge, replacing: false))
            XCTAssertNil(apple.state.nothingToDischarge)
            XCTAssertTrue(ChargingCardLogic.buttons(apple.state).first { $0.action == .discharge }?.isEnabled ?? false)
            XCTAssertEqual(requests(apple).perform(.discharge), .done(limit: nil))
            XCTAssertEqual(apple.state.activity, .discharge)
        }

        let above = await controllerAt(limit: 80, percent: 90)
        XCTAssertNil(requests(above).refusal(to: .discharge, replacing: false))
        XCTAssertTrue(try requests(above).needsQuestion(before: .discharge))
        XCTAssertEqual(requests(above).perform(.discharge), .done(limit: nil))
        XCTAssertEqual(above.state.activity, .discharge)
    }

    func testCalibrationHasNoNothingToDoRule() async {
        // The card disables only Discharge for this; a calibration charges to full first.
        let controller = await controllerAt(limit: 100, percent: 100)
        XCTAssertNil(requests(controller).refusal(to: .calibrate, replacing: false))
        XCTAssertEqual(requests(controller).perform(.calibrate), .done(limit: nil))
    }

    func testTheRefusalIsTheCardsOwnRule() async {
        // One function for both: whatever the card says on its button is what a request answers.
        for (limit, percent) in [(100, 100), (80, 80), (80, 62), (80, 90), (85, 100)] {
            let controller = await controllerAt(limit: limit, percent: percent)
            let nothing = controller.state.nothingToDischarge
            let button = ChargingCardLogic.buttons(controller.state).first { $0.action == .discharge }
            XCTAssertEqual(button?.hint, nothing?.text, "limit \(limit) percent \(percent)")
            XCTAssertEqual(
                requests(controller).refusal(to: .discharge, replacing: false),
                nothing.map { .nothingToDo($0) }, "limit \(limit) percent \(percent)"
            )
        }
    }

    func testBlockedStartSaysWhyAndStartsNothing() async {
        reading.value.percent = 90
        let controller = await runningController()
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await controller.check()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.topUp), .blocked(.unplugged))
        XCTAssertEqual(requests.perform(.discharge), .blocked(.unplugged))
        XCTAssertEqual(requests.perform(.calibrate), .blocked(.unplugged))
        XCTAssertEqual(controller.state.activity, .none)
    }

    func testDischargeAndCalibrationNeedTheHardware() async {
        capabilities.value = Self.plain
        let controller = await runningController()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.discharge), .unsupported)
        XCTAssertEqual(requests.perform(.calibrate), .unsupported)
        XCTAssertEqual(requests.perform(.topUp), .done(limit: nil))
    }

    // MARK: Sailing and light

    func testSailingNeedsRoomBelowTheLimit() async {
        let controller = await runningController()
        let requests = requests(controller)
        // At 80% the Mac offers nothing 5 to 30 points lower; 85% is the lowest limit that leaves room.
        XCTAssertEqual(requests.perform(.sailing(true)), .sailingNeedsLimit(85))
        XCTAssertFalse(settings.settings.battery.sailing)
        XCTAssertEqual(requests.perform(.setLimit(95)), .done(limit: 95))
        XCTAssertEqual(requests.perform(.sailing(true)), .done(limit: nil))
        XCTAssertTrue(settings.settings.battery.sailing)
        XCTAssertEqual(requests.perform(.setLimit(80)), .done(limit: 80))
        XCTAssertEqual(requests.perform(.sailing(false)), .done(limit: nil))
        XCTAssertFalse(settings.settings.battery.sailing)
    }

    /// What happens when the limit is reached is one choice, for every writer: a link, a Shortcut and the card.
    func testSailingAndRunOnTheChargerNeverBothTurnOn() async {
        let controller = await runningController()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.setLimit(95)), .done(limit: 95))
        controller.setRunOnCharger(true)
        XCTAssertTrue(settings.settings.battery.runOnCharger)
        XCTAssertEqual(requests.perform(.sailing(true)), .done(limit: nil))
        XCTAssertTrue(settings.settings.battery.sailing)
        XCTAssertFalse(settings.settings.battery.runOnCharger, "Sailing took its place")
        controller.setRunOnCharger(true)
        XCTAssertTrue(settings.settings.battery.runOnCharger)
        XCTAssertFalse(settings.settings.battery.sailing, "so did Run on the charger")
        // Turning one off leaves the other as it is.
        XCTAssertEqual(requests.perform(.sailing(false)), .done(limit: nil))
        XCTAssertTrue(settings.settings.battery.runOnCharger)
        controller.setRunOnCharger(false)
        XCTAssertFalse(settings.settings.battery.runOnCharger || settings.settings.battery.sailing)
    }

    func testSailingAtALimitThatIsTooLowSaysWhichLimitItNeeds() async {
        let controller = await runningController()
        let result = requests(controller).perform(.sailing(true))
        XCTAssertEqual(result.failure?.text(reason: reasonWords), "Sailing needs a limit of 85% or more on this Mac.")
        XCTAssertEqual(result.failure, .sailingNeedsLimit(85))
        _ = try? await requests(controller).performForShortcut(.sailing(false))
        do {
            _ = try await requests(controller).performForShortcut(.sailing(true))
            XCTFail("Sailing was turned on at 80%")
        } catch {
            XCTAssertEqual(error as? BatteryRequestFailure, .sailingNeedsLimit(85))
        }
        XCTAssertFalse(settings.settings.battery.sailing)
    }

    func testLightNeedsTheLED() async {
        let controller = await runningController()
        XCTAssertEqual(requests(controller).perform(.light(.amber)), .done(limit: nil))
        XCTAssertEqual(settings.settings.battery.led, .amber)

        capabilities.value = Self.plain
        settings.settings.battery.led = .system
        let plain = makeController()
        await plain.check()
        XCTAssertEqual(plain.state.availability, .on)
        XCTAssertEqual(requests(plain).perform(.light(.green)), .unsupported)
        XCTAssertEqual(settings.settings.battery.led, .system)
    }

    func testReplacingIsAllowedForButtonsAndRefusedWhenAskedNotTo() async {
        let controller = await runningController()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.calibrate), .done(limit: nil))
        XCTAssertEqual(requests.perform(.topUp, replacing: false), .busy)
        XCTAssertEqual(requests.perform(.discharge, replacing: false), .busy)
        guard case .calibration = controller.state.activity else { return XCTFail("calibration ended") }
        XCTAssertEqual(requests.perform(.calibrate, replacing: false), .done(limit: nil), "it already runs")
        XCTAssertEqual(requests.perform(.setLimit(90), replacing: false), .done(limit: 90), "not an activity")
        XCTAssertEqual(requests.perform(.topUp), .done(limit: nil), "the default is the buttons' behaviour")
        XCTAssertEqual(controller.state.activity, .topUp)
        XCTAssertEqual(requests.perform(.topUp, replacing: false), .done(limit: nil))
    }

    func testALinkNeverEndsARunningCalibration() async throws {
        let controller = await runningController()
        let requests = requests(controller)
        XCTAssertEqual(requests.perform(.calibrate), .done(limit: nil))
        for text in ["atobar://topup", "atobar://discharge"] {
            let link = try XCTUnwrap(BatteryLink.request(for: URL(string: text)!))
            XCTAssertEqual(requests.perform(link, replacing: false), .busy, text)
            guard case .calibration = controller.state.activity else { return XCTFail("\(text) ended the calibration") }
        }
        // A stop link still stops it.
        let stop = try XCTUnwrap(BatteryLink.request(for: URL(string: "atobar://calibrate/stop")!))
        XCTAssertEqual(requests.perform(stop, replacing: false), .done(limit: nil))
        XCTAssertEqual(controller.state.activity, BatteryActivity.none)
    }

    // MARK: Refusing before asking

    func testARefusalIsWhatPerformWouldAnswerWithoutDoingAnything() async {
        capabilities.value = Self.direct
        reading.value.percent = 90
        let controller = await runningController()
        let requests = requests(controller)
        for request in [BatteryRequest.topUp, .discharge, .calibrate] {
            XCTAssertNil(requests.refusal(to: request, replacing: false), "\(request)")
        }
        XCTAssertEqual(controller.state.activity, BatteryActivity.none, "it only looks")

        XCTAssertEqual(requests.perform(.calibrate), .done(limit: nil))
        XCTAssertEqual(requests.refusal(to: .discharge, replacing: false), .busy)
        XCTAssertNil(requests.refusal(to: .discharge, replacing: true))
        XCTAssertEqual(requests.refusal(to: .calibrate, replacing: false), .done(limit: nil), "it already runs")
        XCTAssertNil(requests.refusal(to: .setLimit(90), replacing: false), "not a start")
        XCTAssertNil(requests.refusal(to: .stopCalibration, replacing: false), "not a start")
    }

    func testARefusalSaysUnpluggedUnsupportedAndOff() async {
        reading.value.percent = 90
        let controller = await runningController()
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await controller.check()
        XCTAssertEqual(requests(controller).refusal(to: .discharge, replacing: false), .blocked(.unplugged))
        XCTAssertEqual(requests(controller).refusal(to: .calibrate, replacing: true), .blocked(.unplugged))

        capabilities.value = Self.plain
        let plain = makeController()
        await plain.check()
        XCTAssertEqual(requests(plain).refusal(to: .discharge, replacing: false), .unsupported)
        XCTAssertEqual(requests(plain).refusal(to: .calibrate, replacing: false), .unsupported)

        settings.settings.battery.enabled = false
        let off = makeController()
        await off.check()
        XCTAssertEqual(requests(off).refusal(to: .discharge, replacing: false), .controlOff)
    }

    func testAShortcutAsksOnlyWhenTheStartCouldSucceed() async throws {
        capabilities.value = Self.direct
        reading.value.percent = 90
        let controller = await runningController()
        let requests = requests(controller)
        let asks = try requests.needsQuestion(before: .discharge)
        XCTAssertTrue(asks)
        XCTAssertEqual(controller.state.activity, BatteryActivity.none, "asking starts nothing")
        _ = requests.perform(.discharge)
        let asksAgain = try requests.needsQuestion(before: .discharge)
        XCTAssertFalse(asksAgain, "it already runs, so there is nothing to ask")

        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await controller.check()
        for request in [BatteryRequest.discharge, .calibrate] {
            XCTAssertThrowsError(try requests.needsQuestion(before: request)) {
                XCTAssertEqual($0 as? BatteryRequestFailure, .blocked(.unplugged), "\(request)")
            }
        }
    }

    func testAShortcutDoesNotAskOnAMacThatCannotDischarge() async {
        capabilities.value = Self.plain
        let controller = await runningController()
        XCTAssertThrowsError(try requests(controller).needsQuestion(before: .calibrate)) {
            XCTAssertEqual($0 as? BatteryRequestFailure, .unsupported)
        }
    }

    // MARK: Waiting for a reading

    func testStatusWaitsForAReadingAndGivesUpWithStarting() async {
        var polls = 0
        let found = await BatteryRequests.wait(until: .now.advanced(by: .seconds(5)), poll: .milliseconds(5)) {
            polls += 1
            return polls >= 3
        }
        XCTAssertTrue(found)
        XCTAssertEqual(polls, 3)

        let started = Date()
        let never = await BatteryRequests.wait(until: .now.advanced(by: .milliseconds(150)), poll: .milliseconds(10)) { false }
        XCTAssertFalse(never)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.14)
    }

    func testAShortcutThatReadsGetsTheStateOnceThereIsAReading() async throws {
        let controller = await runningController()
        let state = try await requests(controller).stateForShortcut(requiringReading: true, timeout: 1)
        XCTAssertTrue(state.hasReading)
        XCTAssertEqual(state.percent, 80)
    }

    func testAReadingShortcutWhileControlIsOffSaysSoWithoutWaiting() async {
        let controller = makeController()
        await controller.check()
        let started = Date()
        do {
            _ = try await requests(controller).stateForShortcut(requiringReading: true, timeout: 5)
            XCTFail("state was read")
        } catch {
            XCTAssertEqual(error as? BatteryRequestFailure, .controlOff)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    // MARK: Schedules

    private func runner(
        _ controller: BatteryController, notices: Box<[BatteryNotice]>, wakeDelay: TimeInterval = 15
    ) -> BatteryScheduleRunner {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = now
        return BatteryScheduleRunner(
            requests: requests(controller), settingsStore: settings, now: { now.value }, calendar: calendar,
            wakeDelay: wakeDelay
        ) { notices.value.append($0) }
    }

    private func time(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: hour, minute: minute, second: second))!
    }

    func testRunnerRunsADueSchedule() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let notices = Box<[BatteryNotice]>([])
        let runner = runner(controller, notices: notices)
        now.value = time(6, 59, 40)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 80)
        now.value = time(7, 0, 10)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 90)
        // The same minute again does nothing more.
        settings.settings.battery.limit = 85
        now.value = time(7, 0, 40)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 85)
        XCTAssertEqual(notices.value, [])
    }

    func testScheduledTopUpLeavesARunningCalibrationAlone() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .topUp)]
        }
        XCTAssertEqual(requests(controller).perform(.calibrate), .done(limit: nil))
        guard case .calibration(_, let startedAt, _) = controller.state.activity else { return XCTFail("not calibrating") }
        let notices = Box<[BatteryNotice]>([])
        let runner = runner(controller, notices: notices)
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 20)
        runner.tick()
        guard case .calibration(_, let still, _) = controller.state.activity else { return XCTFail("calibration ended") }
        XCTAssertEqual(still, startedAt)
        XCTAssertEqual(notices.value, [], "a busy run is skipped quietly")
    }

    func testRunWaitsAfterWakeForTheFirstCheck() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]), wakeDelay: 0.1)
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 5)
        runner.didWake()
        XCTAssertEqual(settings.settings.battery.limit, 80, "not at once")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(settings.settings.battery.limit, 90)
    }

    func testRunnerFollowsTheUsersCalendarAndZone() async {
        let controller = await runningController()
        let runner = BatteryScheduleRunner(
            requests: requests(controller), settingsStore: settings, now: Date.init, notify: { _ in }
        )
        XCTAssertEqual(runner.calendar, Calendar.autoupdatingCurrent, "a zone change must reach a running app")
        XCTAssertNotEqual(runner.calendar, Calendar.current)
    }

    func testAClockSetBackDoesNotRunAScheduleTwice() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]))
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 10)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 90)

        settings.settings.battery.limit = 80
        now.value = time(6, 55)
        runner.tick()
        now.value = time(7, 0, 10)
        runner.tick()
        now.value = time(7, 0, 40)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 80, "the memory of the last check is not set back with the clock")
    }

    func testAScheduleThatRanLessThan90MinutesAgoDoesNotRunAgain() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]))
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 10)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 90)

        // Whatever makes the same wall time come due a second time, for example the repeated hour when the
        // clocks go back, a run so soon after the last one is not made.
        settings.settings.battery.limit = 80
        runner.lastCheck = time(6, 59)
        now.value = time(7, 0, 30)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 80)
    }

    func testAScheduleRunsAgainTheNextDay() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]))
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 10)
        runner.tick()
        settings.settings.battery.limit = 80
        now.value = time(7, 0, 10).addingTimeInterval(86_400 - 30)
        runner.tick()
        now.value = time(7, 0, 10).addingTimeInterval(86_400)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 90)
    }

    func testTheTimerStaysQuietWhileAWakeWaitIsPending() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]), wakeDelay: 3600)
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 5)
        runner.didWake()
        runner.timerFired()
        XCTAssertEqual(settings.settings.battery.limit, 80, "the wake wait is what runs it, after the first check")
        runner.stop()
    }

    func testTheTimerTicksWhenNoWakeWaitIsPending() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]))
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 10)
        runner.timerFired()
        XCTAssertEqual(settings.settings.battery.limit, 90)
    }

    func testASecondWakeReplacesTheFirstWait() async {
        let controller = await runningController()
        let runner = runner(controller, notices: Box([]), wakeDelay: 3600)
        runner.didWake()
        let first = runner.wakeTask
        runner.didWake()
        XCTAssertEqual(first?.isCancelled, true)
        XCTAssertEqual(runner.wakeTask?.isCancelled, false)
        runner.stop()
    }

    func testAStoppedRunnerRunsNothingAndIgnoresAWake() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]), wakeDelay: 0.05)
        now.value = time(6, 59, 50)
        runner.start()
        runner.didWake()
        runner.stop()
        XCTAssertNil(runner.wakeTask, "a wait that is pending when AtoBar quits is dropped")
        now.value = time(7, 0, 10)
        runner.tick()
        runner.timerFired()
        runner.didWake()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(settings.settings.battery.limit, 80, "nothing runs once AtoBar is quitting")
    }

    func testRunnerStartsATopUp() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .topUp)]
        }
        let runner = runner(controller, notices: Box([]))
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 20)
        runner.tick()
        XCTAssertEqual(controller.state.activity, .topUp)
    }

    func testRunnerCatchesUpAfterAShortSleepButNotALongOne() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]))
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 5)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 90)

        settings.settings.battery.limit = 80
        settings.settings.battery.schedules = [BatterySchedule(hour: 8, minute: 0, action: .setLimit(90))]
        now.value = time(7, 59, 50)
        runner.tick()
        now.value = time(8, 30)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 80)
    }

    func testRunnerNeverMakesUpWhatCameBeforeItsFirstCheck() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .setLimit(90))]
        }
        let runner = runner(controller, notices: Box([]))
        now.value = time(7, 3)
        runner.tick()
        XCTAssertEqual(settings.settings.battery.limit, 80)
    }

    func testRunnerDoesNothingWhileControlIsOff() async {
        settings.settings.battery.schedules = [
            BatterySchedule(hour: 7, minute: 0, action: .topUp),
            BatterySchedule(hour: 7, minute: 0, action: .calibrate)
        ]
        let controller = makeController()
        await controller.check()
        let notices = Box<[BatteryNotice]>([])
        let runner = runner(controller, notices: notices)
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 20)
        runner.tick()
        XCTAssertFalse(settings.settings.battery.enabled)
        XCTAssertEqual(controller.state.availability, .off)
        XCTAssertEqual(notices.value, [])
    }

    func testRunnerSaysWhenACalibrationIsSkippedForTheCable() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .calibrate)]
        }
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await controller.check()
        let notices = Box<[BatteryNotice]>([])
        let runner = runner(controller, notices: notices)
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 20)
        runner.tick()
        XCTAssertEqual(notices.value, [.scheduledCalibrationSkipped])
        XCTAssertEqual(controller.state.activity, .none)
    }

    func testRunnerStaysSilentWhenATopUpIsBlocked() async {
        let controller = await runningController {
            $0.schedules = [BatterySchedule(hour: 7, minute: 0, action: .topUp)]
        }
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await controller.check()
        let notices = Box<[BatteryNotice]>([])
        let runner = runner(controller, notices: notices)
        now.value = time(6, 59, 50)
        runner.tick()
        now.value = time(7, 0, 20)
        runner.tick()
        XCTAssertEqual(notices.value, [])
    }

    // MARK: Shortcuts

    private func reasonWords(_ reason: BatteryPauseReason) -> String { reason == .unplugged ? "the charger is not connected" : "other" }

    func testEachResultHasItsErrorText() {
        let texts: [(BatteryRequestResult, String?)] = [
            (.done(limit: nil), nil),
            (.done(limit: 80), nil),
            (.controlOff, "Battery control is off in AtoBar."),
            (.unsupported, "This Mac does not support that."),
            (.blocked(.unplugged), "Not now: the charger is not connected."),
            (.busy, "Not now: another battery activity is running."),
            (.notRunning, "Nothing to stop."),
            (.nothingToDo(.limitIsFull), "Set a limit below 100% first"),
            (.nothingToDo(.atLimit), "The battery is already at the limit"),
            (.nothingToDo(.alreadyDischarging), "The battery is already discharging to the limit")
        ]
        for (result, text) in texts {
            XCTAssertEqual(result.failure?.text(reason: reasonWords), text, "\(result)")
        }
        XCTAssertEqual(BatteryRequestFailure.starting.text(reason: reasonWords), "AtoBar is still starting.")
    }

    func testWaitsForNothingOnceTheFirstCheckIsDone() async {
        let controller = await runningController()
        let started = Date()
        let ready = await requests(controller).waitUntilReady(timeout: 10)
        XCTAssertTrue(ready)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testReadyWhenTheFirstCheckEndsDuringTheWait() async {
        settings.settings.battery.enabled = true
        let controller = makeController()
        XCTAssertEqual(controller.state.availability, .checking)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            await controller.check()
        }
        let ready = await requests(controller).waitUntilReady(timeout: 5, poll: .milliseconds(10))
        XCTAssertTrue(ready)
        XCTAssertEqual(controller.state.availability, .on)
    }

    func testGivesUpWhenTheFirstCheckNeverEnds() async {
        settings.settings.battery.enabled = true
        let controller = makeController()
        let started = Date()
        let ready = await requests(controller).waitUntilReady(timeout: 0.3, poll: .milliseconds(10))
        XCTAssertFalse(ready)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.3)
    }

    func testAShortcutWhileStartingChangesNothingAndSaysSo() async {
        settings.settings.battery.enabled = true
        let controller = makeController()
        let before = settings.settings.battery
        for request in everyRequest {
            do {
                _ = try await requests(controller).performForShortcut(request, timeout: 0.1, poll: .milliseconds(10))
                XCTFail("\(request) ran")
            } catch {
                XCTAssertEqual(error as? BatteryRequestFailure, .starting, "\(request)")
            }
        }
        XCTAssertEqual(settings.settings.battery, before)
        XCTAssertEqual(controller.state.activity, .none)
    }

    func testAShortcutWhileControlIsOffNeverTurnsItOn() async {
        let controller = makeController()
        await controller.check()
        let before = settings.settings.battery
        for request in everyRequest {
            do {
                _ = try await requests(controller).performForShortcut(request)
                XCTFail("\(request) ran")
            } catch {
                XCTAssertEqual(error as? BatteryRequestFailure, .controlOff, "\(request)")
            }
        }
        do {
            _ = try await requests(controller).stateForShortcut()
            XCTFail("state was read")
        } catch {
            XCTAssertEqual(error as? BatteryRequestFailure, .controlOff)
        }
        XCTAssertEqual(settings.settings.battery, before)
        XCTAssertFalse(settings.settings.battery.enabled)
    }

    func testAShortcutSetsTheLimitAndReportsTheOneInForce() async throws {
        let controller = await runningController()
        let limit = try await requests(controller).performForShortcut(.setLimit(87))
        XCTAssertEqual(limit, 85)
        XCTAssertEqual(requests(controller).limitInForce(controller.state), 85, "what a Shortcut reads back is the limit in force")
    }

    func testTheLimitInForceIsTheNearestOneTheMacOffers() async {
        let controller = await runningController()
        let requests = requests(controller)
        // Written by an older version or imported: a value the Apple limit does not offer.
        settings.settings.battery.limit = 87
        XCTAssertEqual(requests.limitInForce(controller.state), 85)
        XCTAssertEqual(requests.perform(.setLimit(90)), .done(limit: 90))
        XCTAssertEqual(requests.limitInForce(controller.state), 90, "no check has run since")

        capabilities.value = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [], hardware: Self.full)
        let direct = makeController()
        await direct.check()
        settings.settings.battery.limit = 87
        XCTAssertEqual(self.requests(direct).limitInForce(direct.state), 87, "any percentage")
    }

    func testAShortcutReplacesARunningActivityLikeAButton() async throws {
        let controller = await runningController()
        let requests = requests(controller)
        _ = try await requests.performForShortcut(.calibrate)
        guard case .calibration = controller.state.activity else { return XCTFail("not calibrating") }
        _ = try await requests.performForShortcut(.topUp)
        XCTAssertEqual(controller.state.activity, .topUp)
    }

    func testAShortcutThatIsBlockedOrHasNothingToStopThrows() async {
        let controller = await runningController()
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await controller.check()
        let requests = requests(controller)
        do {
            _ = try await requests.performForShortcut(.topUp)
            XCTFail("Top Up ran without a charger")
        } catch {
            XCTAssertEqual(error as? BatteryRequestFailure, .blocked(.unplugged))
        }
        do {
            _ = try await requests.performForShortcut(.stopCalibration)
            XCTFail("nothing was running")
        } catch {
            XCTAssertEqual(error as? BatteryRequestFailure, .notRunning)
        }
    }

    func testTheSharedRequestsAreFoundWhenTheyAppearDuringTheWait() async throws {
        defer { BatteryRequests.shared = nil }
        BatteryRequests.shared = nil
        let controller = await runningController()
        let requests = requests(controller)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            BatteryRequests.shared = requests
        }
        let found = try await BatteryRequests.ready(timeout: 5, poll: .milliseconds(10))
        XCTAssertTrue(found === requests)
    }

    func testNoSharedRequestsMeansStillStarting() async {
        BatteryRequests.shared = nil
        do {
            _ = try await BatteryRequests.ready(timeout: 0.1, poll: .milliseconds(10))
            XCTFail("found requests")
        } catch {
            XCTAssertEqual(error as? BatteryRequestFailure, .starting)
        }
    }

    func testTheStatusTextIsTheCardsOwnWords() async {
        reading.value.percent = 80
        let controller = await runningController()
        XCTAssertEqual(BatteryShortcutText.status(controller.state), "80%, holding at 80%")
    }

    func testOnlyDischargeAndCalibrateAreAskedAbout() {
        XCTAssertNotNil(BatteryShortcutText.confirmation(for: .discharge))
        XCTAssertNotNil(BatteryShortcutText.confirmation(for: .calibrate))
        for request in everyRequest where request != .discharge && request != .calibrate {
            XCTAssertNil(BatteryShortcutText.confirmation(for: request), "\(request)")
        }
    }
}
