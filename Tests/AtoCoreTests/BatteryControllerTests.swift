@testable import AtoCore
@testable import RulesKit
import SettingsKit
import SMCKit
import XCTest

/// What all fakes were asked to do, in order, and how many calls ran at the same time.
private final class Journal: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    private var running = 0
    private var mostRunning = 0
    /// Told about each item right after it is added.
    var observer: (@Sendable (String) -> Void)?

    func add(_ item: String) {
        lock.withLock { items.append(item) }
        observer?(item)
    }

    func call<T>(_ item: String, _ body: () async throws -> T) async rethrows -> T {
        lock.withLock {
            running += 1
            mostRunning = max(mostRunning, running)
        }
        defer { lock.withLock { running -= 1 } }
        add(item)
        return try await body()
    }

    var all: [String] { lock.withLock { items } }
    /// The most hardware calls at one time.
    var overlap: Int { lock.withLock { mostRunning } }
    func clear() { lock.withLock { items = [] } }
    /// Without what only reads or repeats on every check.
    var steps: [String] { all.filter { !["read limit", "keepAlive", "open", "helper version"].contains($0) } }
    func count(_ item: String) -> Int { all.filter { $0 == item }.count }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class FakeLimiter: ChargeLimiting, @unchecked Sendable {
    let journal: Journal
    let limit = Box(100)
    let writeFails = Box(false)
    let readFails = Box(false)
    /// Seconds a write takes.
    let delay = Box(0.0)
    let readDelay = Box(0.0)
    /// What Optimized Battery Charging reports. nil is a macOS that cannot say.
    let obc = Box<OptimizedCharging?>(nil)
    /// How often it was asked.
    let obcReads = Box(0)

    init(_ journal: Journal) { self.journal = journal }

    func optimizedCharging() async -> OptimizedCharging? {
        obcReads.value += 1
        return obc.value
    }

    let overrideFails = Box(false)
    /// nil is a macOS without the enable and disable calls.
    let smartEnabled = Box<Bool?>(nil)
    let smartFails = Box(false)

    func isOptimizedChargingEnabled() async -> Bool? { smartEnabled.value }

    func setOptimizedCharging(enabled: Bool) async throws {
        try await journal.call("obc set \(enabled)") {
            if smartEnabled.value == nil { throw ChargeLimitError.unavailable }
            if smartFails.value { throw ChargeLimitError.refused("no") }
            smartEnabled.value = enabled
            // As macOS does: with it off, nothing holds the charge back.
            if !enabled { obc.value = obc.value.map { OptimizedCharging(isEngaged: false, until: nil, canOverride: $0.canOverride) } }
        }
    }

    func overrideOptimizedCharging() async throws {
        try await journal.call("obc override") {
            if overrideFails.value { throw ChargeLimitError.refused("no") }
        }
    }

    func availableLimits() async -> [Int] { [80, 85, 90, 95, 100] }

    func currentLimit() async throws -> Int {
        try await journal.call("read limit") {
            if readDelay.value > 0 { try? await Task.sleep(nanoseconds: UInt64(readDelay.value * 1e9)) }
            if readFails.value { throw ChargeLimitError.unavailable }
            return limit.value
        }
    }

    func setLimit(_ percent: Int) async throws {
        try await journal.call("limit \(percent)") {
            if delay.value > 0 { try? await Task.sleep(nanoseconds: UInt64(delay.value * 1e9)) }
            if writeFails.value { throw ChargeLimitError.notConfirmed }
            limit.value = percent
        }
    }
}

/// Like the helper, a new session answers everything with `ok` and knows nothing of the one before.
private final class FakeSession: BatterySessionControlling, @unchecked Sendable {
    let journal: Journal
    let events: AsyncStream<BatterySessionReport>
    let sink: AsyncStream<BatterySessionReport>.Continuation
    /// What a command, named by its first word, throws, or `open`. Anything else works.
    let errors = Box<[String: BatterySessionError]>([:])
    let stopRestores = Box(true)
    let delay = Box(0.0)
    /// Every light colour that was sent, also the ones that were refused.
    let sentLights = Box<[String]>([])
    private let current = Box<BatterySessionID?>(nil)
    private let lastNumber = Box(0)
    /// The Mac whose key follows the commands. A killed helper leaves it as it is.
    var reading: Box<BatteryReading>?
    /// The last session that opened was killed.
    private let wasKilled = Box(false)

    init(_ journal: Journal) {
        self.journal = journal
        (events, sink) = AsyncStream.makeStream()
    }

    func open() async throws -> BatterySessionID {
        if let current = current.value { return current }
        return try await journal.call("open") {
            if let error = errors.value["open"] { throw error }
            lastNumber.value += 1
            wasKilled.value = false
            let session = BatterySessionID(lastNumber.value)
            current.value = session
            return session
        }
    }

    func send(_ command: BatteryCommand, in session: BatterySessionID) async throws {
        guard current.value == session else { throw BatterySessionError.ended }
        if case .magsafeLED(let led) = command { sentLights.value.append(led.rawValue) }
        try await journal.call(command.line) {
            if delay.value > 0 { try? await Task.sleep(nanoseconds: UInt64(delay.value * 1e9)) }
            guard let error = errors.value[String(command.line.split(separator: " ")[0])] else {
                if case .dischargeOn = command { reading?.value.isAdapterCut = true }
                if command == .dischargeOff { reading?.value.isAdapterCut = false }
                return
            }
            if error == .ended || error == .timedOut { die() }
            throw error
        }
    }

    func stop() async -> Bool {
        await journal.call("stop") { close() }
    }

    func stopForQuit() -> Bool {
        journal.add("stopForQuit")
        return close()
    }

    private func close() -> Bool {
        if current.value != nil, stopRestores.value, !wasKilled.value { reading?.value.isAdapterCut = false }
        current.value = nil
        return stopRestores.value && !wasKilled.value
    }

    func keepAlive() { journal.add("keepAlive") }

    func say(_ event: BatterySessionEvent, of number: Int? = nil) {
        sink.yield(BatterySessionReport(session: BatterySessionID(number ?? lastNumber.value), event: event))
    }

    /// The helper is killed. The news of it can be late.
    func die(isHeard: Bool = true) {
        if isHeard { say(.ended) }
        wasKilled.value = true
        current.value = nil
    }
}

@MainActor
final class BatteryControllerTests: XCTestCase {
    private static let apple = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [80, 85, 90, 95, 100],
        hardware: BatteryHardware(canDischarge: true, hasLED: true)
    )
    private static let inhibit = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [],
        hardware: BatteryHardware(canDischarge: true, canInhibitCharge: true, hasHardware80: true, hasLED: true)
    )
    private static let unsupported = BatteryCapabilities.resolve(
        hasBattery: true, appleLimits: [], hardware: BatteryHardware()
    )

    private var folder: URL!
    private var markerURL: URL { folder.appendingPathComponent("marker/battery-recovery.json") }
    private var marker: BatteryMarkerStore { BatteryMarkerStore(url: markerURL) }
    private var journal: Journal!
    private var limiter: FakeLimiter!
    private var session: FakeSession!
    private var settings: SettingsStore!
    private let reading = Box(BatteryReading())
    private let capabilities = Box(BatteryControllerTests.apple)
    private let helper = Box(HelperState.current)
    private let restoreWorks = Box(true)
    private let restoreDelay = Box(0.0)
    private let sleepDisabled = Box<Bool?>(false)
    private let now = Box(Date(timeIntervalSince1970: 1_800_000_000))
    private var notices: [BatteryNotice] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("battery-controller-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        journal = Journal()
        limiter = FakeLimiter(journal)
        session = FakeSession(journal)
        settings = SettingsStore(fileURL: folder.appendingPathComponent("config.json"), saveDelay: 60)
        reading.value = BatteryReading(
            percent: 80, externalConnected: true, cableConnected: true, temperatureCelsius: 30, isAdapterCut: false
        )
    }

    override func tearDown() async throws {
        unlockMarker()
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Bench

    private func makeController(
        undoLimit: TimeInterval = 3, settingsDelay: TimeInterval = 0.05, checksByItself: Bool = false
    ) -> BatteryController {
        let controller = BatteryController(
            dependencies: makeDependencies(),
            settingsStore: settings,
            timing: .init(undoLimit: undoLimit, settingsDelay: settingsDelay, checksByItself: checksByItself)
        )
        controller.onNotice = { [weak self] in self?.notices.append($0) }
        return controller
    }

    private func makeDependencies() -> BatteryControlDependencies {
        let (reading, capabilities, helper, restoreWorks) = (reading, capabilities, helper, restoreWorks)
        let (sleepDisabled, now, journal, restoreDelay) = (sleepDisabled, now, journal!, restoreDelay)
        session.reading = reading
        return BatteryControlDependencies(
            read: { reading.value },
            capabilities: {
                journal.add("capabilities")
                return capabilities.value
            },
            helperState: {
                journal.add("helper version")
                return helper.value
            },
            limiter: limiter,
            session: session,
            restoreHardware: {
                await journal.call("restoreHardware") {
                    if restoreDelay.value > 0 { try? await Task.sleep(nanoseconds: UInt64(restoreDelay.value * 1e9)) }
                    if restoreWorks.value { reading.value.isAdapterCut = false }
                    return restoreWorks.value
                }
            },
            isSleepDisabled: { sleepDisabled.value },
            marker: marker,
            now: { now.value }
        )
    }

    /// Control is on at a limit of 80, the limit found was 100, and one check has run.
    private func runningController(
        undoLimit: TimeInterval = 3, _ change: (inout BatteryPreferences) -> Void = { _ in }
    ) async -> BatteryController {
        try? marker.save(BatteryMarker(originalLimit: 100))
        settings.settings.battery.enabled = true
        change(&settings.settings.battery)
        let controller = makeController(undoLimit: undoLimit)
        await controller.check()
        XCTAssertEqual(controller.state.availability, .on)
        journal.clear()
        return controller
    }

    /// The same, with a manual discharge from 90% running.
    private func dischargingController(
        undoLimit: TimeInterval = 3, _ change: (inout BatteryPreferences) -> Void = { _ in }
    ) async -> BatteryController {
        let controller = await runningController(undoLimit: undoLimit, change)
        await check(controller, at: 90)
        controller.startDischarge()
        await controller.check()
        XCTAssertTrue(controller.state.isAdapterPaused)
        journal.clear()
        return controller
    }

    private func check(
        _ controller: BatteryController, at percent: Int? = nil, after seconds: TimeInterval = 10
    ) async {
        now.value += seconds
        if let percent { reading.value.percent = percent }
        await controller.check()
    }

    /// Lets what the fakes reported reach the main actor.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    private func wait(for condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    private func lockMarker() throws {
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markerURL.deletingLastPathComponent().path)
    }

    private func unlockMarker() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: markerURL.deletingLastPathComponent().path)
    }

    // MARK: Optimized Battery Charging

    private static let obcHolds = OptimizedCharging(isEngaged: true, until: Date(timeIntervalSince1970: 1_800_036_000), canOverride: true)

    func testOptimizedChargingIsReadOnlyWhilePluggedInAndNotChargingBelowTheCeiling() async {
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        XCTAssertEqual(controller.state.status, .heldByOptimizedCharging(until: Self.obcHolds.until))
        let reads = limiter.obcReads.value
        XCTAssertGreaterThan(reads, 0)

        // At the limit nothing is held back, so nothing is asked.
        limiter.obcReads.value = 0
        await check(controller, at: 80, after: 120)
        XCTAssertEqual(limiter.obcReads.value, 0)
        XCTAssertEqual(controller.state.status, .holding(at: 80))

        // Charging, and not plugged in, are not held either.
        reading.value.isCharging = true
        await check(controller, at: 70, after: 120)
        XCTAssertEqual(limiter.obcReads.value, 0)
        reading.value.isCharging = false
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await check(controller, at: 70, after: 120)
        XCTAssertEqual(limiter.obcReads.value, 0)
    }

    func testOptimizedChargingIsReadAtMostOnceAMinute() async {
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        limiter.obcReads.value = 0
        await check(controller, after: 10)
        await check(controller, after: 10)
        await check(controller, after: 10)
        XCTAssertEqual(limiter.obcReads.value, 0, "the answer of the last 30 s still counts")
        XCTAssertEqual(controller.state.status, .heldByOptimizedCharging(until: Self.obcHolds.until))
        await check(controller, after: 40)
        XCTAssertEqual(limiter.obcReads.value, 1)
        limiter.obc.value = OptimizedCharging(isEngaged: false, until: nil, canOverride: false)
        await check(controller, after: 61)
        XCTAssertEqual(limiter.obcReads.value, 2)
        XCTAssertEqual(controller.state.status, .waitingToCharge(to: 80))
    }

    func testAnAnswerIsForgottenWhenTheBatteryIsNoLongerHeldBack() async {
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        XCTAssertEqual(controller.state.status, .heldByOptimizedCharging(until: Self.obcHolds.until))
        reading.value.isCharging = true
        await check(controller, after: 5)
        XCTAssertEqual(controller.state.status, .charging(to: 80))
        reading.value.isCharging = false
        // Not charging again, within the minute: the old answer must not be believed.
        limiter.obcReads.value = 0
        await check(controller, after: 5)
        XCTAssertEqual(limiter.obcReads.value, 1, "asked afresh")
    }

    func testOptimizedChargingUnknownLeavesTheStatusAsItWas() async {
        limiter.obc.value = nil
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        XCTAssertEqual(controller.state.status, .waitingToCharge(to: 80))
    }

    func testOptimizedChargingIsNotReadOnAMacWithItsOwnKeys() async {
        capabilities.value = Self.inhibit
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        XCTAssertEqual(limiter.obcReads.value, 0)
        if case .heldByOptimizedCharging = controller.state.status { XCTFail("macOS's own limit is not used here") }
    }

    // MARK: Optimized Battery Charging: the override

    private func overrides() -> Int { journal.count("obc override") }

    func testTopUpAsksMacOSToChargeNowOnceWhileItWaits() async {
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        XCTAssertEqual(overrides(), 0, "the plain limit never asks")
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(overrides(), 1)
        // macOS still holds: the status says so, and nothing is asked again.
        for _ in 0..<4 { await check(controller, after: 30) }
        XCTAssertEqual(overrides(), 1)
        XCTAssertEqual(controller.state.status, .heldByOptimizedCharging(until: Self.obcHolds.until))
        XCTAssertNil(controller.state.failure)
    }

    func testTopUpDoesNotAskWhenMacOSDoesNotHold() async {
        limiter.obc.value = OptimizedCharging(isEngaged: false, until: nil, canOverride: true)
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        controller.startTopUp()
        await controller.check()
        await check(controller, after: 30)
        XCTAssertEqual(overrides(), 0)
        XCTAssertEqual(controller.state.status, .topUp)
    }

    func testTopUpDoesNotAskWhenMacOSDoesNotAllowIt() async {
        limiter.obc.value = OptimizedCharging(isEngaged: true, until: nil, canOverride: false)
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        controller.startTopUp()
        await controller.check()
        await check(controller, after: 30)
        XCTAssertEqual(overrides(), 0)
        XCTAssertEqual(controller.state.status, .heldByOptimizedCharging(until: nil))
    }

    func testTopUpDoesNotAskWhenMacOSCannotSay() async {
        limiter.obc.value = nil
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(overrides(), 0)
        XCTAssertEqual(controller.state.status, .topUp)
    }

    func testEachChargingStepOfACalibrationAsksOnce() async {
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        controller.startCalibration()
        await controller.check()
        XCTAssertEqual(overrides(), 1, "step 1")
        await check(controller, after: 30)
        XCTAssertEqual(overrides(), 1)
        // The discharge step, with the adapter off, asks nothing.
        controller.memory.activity = .calibration(phase: .dischargeLow, startedAt: now.value, holdUntil: nil)
        await check(controller, after: 30)
        XCTAssertEqual(overrides(), 1)
        controller.memory.activity = .calibration(phase: .chargeAgain, startedAt: now.value, holdUntil: nil)
        reading.value.isAdapterCut = false
        // The first check of the step turns the adapter back on, which the answer must not be read through.
        await check(controller, at: 20, after: 30)
        XCTAssertEqual(overrides(), 1)
        await check(controller, after: 10)
        XCTAssertEqual(overrides(), 2, "step 3 asks afresh, from a fresh answer")
        await check(controller, after: 30)
        XCTAssertEqual(overrides(), 2)
    }

    func testTheLimitSailingAndTheStartChargeStepNeverAsk() async {
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 85 }
        // Idle below the limit long enough for the start-charge step.
        for _ in 0..<30 { await check(controller, at: 70, after: 10) }
        XCTAssertEqual(overrides(), 0)
        XCTAssertGreaterThan(journal.count("limit 100"), 0, "the start-charge step ran")
        settings.settings.battery.sailing = true
        settings.settings.battery.sailingDrop = 5
        for _ in 0..<10 { await check(controller, at: 78, after: 10) }
        for _ in 0..<10 { await check(controller, at: 86, after: 10) }
        XCTAssertEqual(overrides(), 0)
    }

    func testARefusedOverrideIsNotedOnceAndDoesNotCrash() async {
        limiter.obc.value = Self.obcHolds
        limiter.overrideFails.value = true
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(overrides(), 1)
        XCTAssertEqual(controller.state.failure, .chargeNowRefused)
        await check(controller, after: 30)
        XCTAssertEqual(overrides(), 1, "not retried every check")
        XCTAssertEqual(controller.state.failure, .chargeNowRefused)
        controller.stopActivity()
        await controller.check()
        XCTAssertNil(controller.state.failure)
        // A new Top Up asks again.
        limiter.overrideFails.value = false
        controller.startTopUp()
        await check(controller, after: 30)
        XCTAssertEqual(overrides(), 2)
    }

    func testASecondTopUpAsksAgain() async {
        limiter.obc.value = Self.obcHolds
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        controller.startTopUp()
        await controller.check()
        controller.stopActivity()
        await controller.check()
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(overrides(), 2)
    }

    // MARK: Optimized Battery Charging: the switch

    func testTheSwitchIsReadWhileMacOSHoldsAndWhenThePaneAsks() async {
        limiter.obc.value = Self.obcHolds
        limiter.smartEnabled.value = true
        let controller = await runningController { $0.limit = 80 }
        XCTAssertNil(controller.state.optimizedChargingEnabled, "nothing held, nothing asked")
        await check(controller, at: 70)
        XCTAssertEqual(controller.state.optimizedChargingEnabled, true)
        limiter.smartEnabled.value = false
        await controller.refreshOptimizedChargingSwitch()
        XCTAssertEqual(controller.state.optimizedChargingEnabled, false, "the pane shows the real state")
        limiter.smartEnabled.value = nil
        await controller.refreshOptimizedChargingSwitch()
        XCTAssertNil(controller.state.optimizedChargingEnabled, "no calls, no switch")
    }

    func testTurningItOffAsksOnceReadsBackAndMacOSCharges() async {
        limiter.obc.value = Self.obcHolds
        limiter.smartEnabled.value = true
        let controller = await runningController { $0.limit = 80 }
        for _ in 0..<5 { await check(controller, at: 70, after: 30) }
        XCTAssertEqual(journal.count("obc set false"), 0, "never by itself")
        XCTAssertEqual(controller.state.status, .heldByOptimizedCharging(until: Self.obcHolds.until))
        await controller.setOptimizedCharging(enabled: false)
        XCTAssertEqual(journal.count("obc set false"), 1)
        XCTAssertEqual(controller.state.optimizedChargingEnabled, false, "read back")
        XCTAssertNil(controller.state.failure)
        await check(controller, after: 10)
        XCTAssertEqual(controller.state.status, .waitingToCharge(to: 80), "macOS no longer holds")
        XCTAssertEqual(journal.count("obc set false"), 1)
    }

    func testTurningItBackOnWritesEnable() async {
        limiter.smartEnabled.value = false
        let controller = await runningController { $0.limit = 80 }
        await controller.setOptimizedCharging(enabled: true)
        XCTAssertEqual(journal.count("obc set true"), 1)
        XCTAssertEqual(controller.state.optimizedChargingEnabled, true)
    }

    func testARefusedSwitchIsNotedAndKeepsTheRealState() async {
        limiter.obc.value = Self.obcHolds
        limiter.smartEnabled.value = true
        limiter.smartFails.value = true
        let controller = await runningController { $0.limit = 80 }
        await check(controller, at: 70)
        await controller.setOptimizedCharging(enabled: false)
        XCTAssertEqual(controller.state.failure, .optimizedChargingNotChanged)
        XCTAssertEqual(controller.state.optimizedChargingEnabled, true)
        // Turning it on, which fails as well, is not said to be a turn-off.
        limiter.smartEnabled.value = false
        await controller.setOptimizedCharging(enabled: true)
        XCTAssertEqual(controller.state.failure, .optimizedChargingNotTurnedOn)
        limiter.smartEnabled.value = true
        limiter.smartFails.value = false
        await controller.setOptimizedCharging(enabled: false)
        XCTAssertNil(controller.state.failure)
        XCTAssertEqual(controller.state.optimizedChargingEnabled, false)
    }

    func testTheClockOfTheDeadlineFollowsTheTimeFormatSetting() async {
        let controller = await runningController { $0.limit = 80 }
        XCTAssertFalse(controller.state.usesTwelveHourClock)
        settings.settings.units.timeFormat = .twelveHour
        await check(controller)
        XCTAssertTrue(controller.state.usesTwelveHourClock)
    }

    func testWithoutTheCallsTheSwitchWritesNothingAndSaysSo() async {
        limiter.smartEnabled.value = nil
        let controller = await runningController { $0.limit = 80 }
        await controller.setOptimizedCharging(enabled: false)
        XCTAssertNil(controller.state.optimizedChargingEnabled)
    }

    // MARK: On and off

    func testOffTouchesNothing() async {
        let controller = makeController()
        await controller.check()
        await controller.check()
        XCTAssertEqual(journal.all, ["capabilities"])
        XCTAssertEqual(controller.state.availability, .off)
        XCTAssertFalse(controller.needsTimeToQuit)
        controller.willSleep()
        controller.didWake()
        await controller.check()
        XCTAssertEqual(journal.all, ["capabilities"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
    }

    /// Asking runs the helper, and with control off AtoBar runs nothing.
    func testHelperIsNotAskedWhileControlIsOff() async {
        settings.settings.battery.hold80AfterQuit = true
        let controller = makeController()
        await controller.check()
        for _ in 0..<3 {
            controller.willSleep()
            now.value += 3_600
            controller.didWake()
            await check(controller)
            await check(controller, after: 600)
        }
        XCTAssertEqual(journal.count("helper version"), 0)
        XCTAssertNil(controller.state.helper)
        XCTAssertNil(controller.state.failure)
        // On, it is asked at once, and again after each wake.
        controller.setEnabled(true)
        await controller.check()
        XCTAssertEqual(journal.count("helper version"), 1)
        XCTAssertEqual(controller.state.helper, .current)
        await check(controller)
        controller.willSleep()
        controller.didWake()
        await check(controller)
        XCTAssertEqual(journal.count("helper version"), 2)
        controller.setEnabled(false)
        await controller.check()
        for _ in 0..<3 {
            controller.willSleep()
            controller.didWake()
            await check(controller, after: 600)
        }
        XCTAssertEqual(journal.count("helper version"), 2)
    }

    func testHelperIsAskedWithControlOffWhenSomethingIsLeft() async throws {
        try marker.save(BatteryMarker(sessionOpen: true))
        helper.value = .outdated
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(journal.count("helper version"), 1)
        await check(controller, after: 60)
        XCTAssertEqual(journal.count("helper version"), 1)
        helper.value = .current
        await check(controller, after: 300)
        XCTAssertEqual(journal.count("helper version"), 2)
        XCTAssertNil(marker.load())
        controller.willSleep()
        controller.didWake()
        await check(controller, after: 600)
        XCTAssertEqual(journal.count("helper version"), 2)
    }

    func testAskHelperAsksOnce() async {
        helper.value = .outdated
        let controller = makeController()
        await controller.check()
        XCTAssertNil(controller.state.helper)
        controller.askHelper()
        controller.askHelper()
        await controller.check()
        XCTAssertEqual(controller.state.helper, .outdated)
        controller.askHelper()
        await check(controller, after: 600)
        XCTAssertEqual(journal.count("helper version"), 1)
        // After an install the old answer is worth nothing.
        helper.value = .current
        controller.helperChanged()
        await controller.check()
        XCTAssertEqual(controller.state.helper, .current)
        XCTAssertEqual(journal.count("helper version"), 2)
    }

    /// Two cards ask, the second one while the helper is already answering.
    func testAskHelperDuringTheQuestionAsksNoSecondTime() async {
        let controller = makeController()
        await controller.check()
        let journal = self.journal!
        journal.observer = { item in
            guard item == "helper version" else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated { controller.askHelper() } }
        }
        controller.askHelper()
        await controller.check()
        await controller.check()
        XCTAssertEqual(journal.count("helper version"), 1)
    }

    func testEnableRecordsTheLimitItFound() async {
        limiter.limit.value = 95
        let controller = makeController()
        journal.observer = { [marker] item in
            if item == "limit 80" { XCTAssertEqual(marker.load()?.originalLimit, 95) }
        }
        controller.setEnabled(true)
        await controller.check()
        XCTAssertEqual(journal.steps, ["capabilities", "limit 80"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 95))
        XCTAssertEqual(controller.state.availability, .on)
        XCTAssertTrue(settings.settings.battery.enabled)
        XCTAssertTrue(settings.moduleConfig(for: .power).enabled)
    }

    func testEnableNeedsAReadableLimit() async {
        limiter.readFails.value = true
        let controller = makeController()
        controller.setEnabled(true)
        await controller.check()
        XCTAssertEqual(controller.state.availability, .off)
        XCTAssertEqual(controller.state.failure, .limitNotSet)
        XCTAssertFalse(settings.settings.battery.enabled)
        XCTAssertEqual(journal.steps, ["capabilities"])
        // It is not turned on later by itself.
        limiter.readFails.value = false
        await controller.check()
        XCTAssertFalse(settings.settings.battery.enabled)
    }

    func testEnableNeedsTheMarker() async throws {
        try lockMarker()
        let controller = makeController()
        controller.setEnabled(true)
        await controller.check()
        XCTAssertFalse(settings.settings.battery.enabled)
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        XCTAssertEqual(journal.steps, ["capabilities"])
    }

    func testDirectMacTurnsOnLikeAnyOther() async {
        capabilities.value = Self.inhibit
        let controller = makeController()
        controller.setEnabled(true)
        await controller.check()
        XCTAssertEqual(controller.state.availability, .on)
        XCTAssertEqual(controller.state.limitChoices, Array(20...100))
        XCTAssertEqual(journal.steps, ["capabilities", "charge-inhibit on"])
    }

    /// However long macOS takes to say its limit.
    func testTurningOnLastsUntilTheLimitIsRead() async {
        let controller = makeController()
        await controller.check()
        XCTAssertFalse(controller.state.isTurningOn)
        limiter.readDelay.value = 0.2
        controller.setEnabled(true)
        XCTAssertTrue(controller.state.isTurningOn, "published with the request")
        let running = Task { await controller.check() }
        await wait(for: { journal.count("read limit") == 1 })
        XCTAssertTrue(controller.state.isTurningOn)
        XCTAssertEqual(controller.state.availability, .off)
        await running.value
        XCTAssertFalse(controller.state.isTurningOn)
        XCTAssertEqual(controller.state.availability, .on)
        controller.setEnabled(true)
        XCTAssertFalse(controller.state.isTurningOn, "it is on already")
    }

    func testTurningOnEndsWithTheReadThatFails() async throws {
        // Something else keeps the check going afterwards.
        try marker.save(BatteryMarker(sessionOpen: true))
        restoreWorks.value = false
        let controller = makeController()
        await controller.check()
        limiter.readFails.value = true
        restoreDelay.value = 0.2
        journal.clear()
        controller.setEnabled(true)
        XCTAssertTrue(controller.state.isTurningOn)
        let running = Task { await controller.check() }
        await wait(for: { journal.count("restoreHardware") == 1 })
        XCTAssertFalse(controller.state.isTurningOn, "published before the check is over")
        await running.value
        XCTAssertFalse(controller.state.isTurningOn)
        XCTAssertEqual(controller.state.availability, .off)
    }

    /// The failure is the same both times, so it does not show that the second request has ended as well.
    func testTurningOnEndsEachTimeTheMarkerCannotBeSaved() async throws {
        try lockMarker()
        let controller = makeController()
        await controller.check()
        var seen: [Bool] = []
        let watch = controller.$state.map(\.isTurningOn).removeDuplicates().sink { seen.append($0) }
        for _ in 0..<2 {
            controller.setEnabled(true)
            await controller.check()
            XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
            XCTAssertFalse(settings.settings.battery.enabled)
        }
        watch.cancel()
        XCTAssertEqual(seen, [false, true, false, true, false])
    }

    func testTurningOnCanBeWithdrawn() async {
        let controller = makeController()
        await controller.check()
        limiter.readDelay.value = 0.2
        controller.setEnabled(true)
        let running = Task { await controller.check() }
        await wait(for: { journal.count("read limit") == 1 })
        controller.setEnabled(false)
        XCTAssertFalse(controller.state.isTurningOn)
        await running.value
        await check(controller)
        XCTAssertFalse(settings.settings.battery.enabled)
        XCTAssertFalse(controller.state.isTurningOn)
        XCTAssertEqual(controller.state.availability, .off)
        XCTAssertEqual(journal.steps, ["capabilities"])
    }

    func testDisableRestoresIt() async {
        limiter.limit.value = 95
        let controller = makeController()
        controller.setEnabled(true)
        await controller.check()
        journal.clear()
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(journal.steps, ["limit 95"])
        XCTAssertEqual(limiter.limit.value, 95)
        XCTAssertNil(marker.load())
        XCTAssertEqual(controller.state.availability, .off)
    }

    func testDisableUndoesEverythingInOrder() async {
        let controller = await dischargingController { $0.led = .green }
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(journal.steps, ["discharge-off", "magsafe-led system", "stop", "limit 100"])
        XCTAssertNil(marker.load())
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.activity, .none)
    }

    func testDisableAndEnableAtOnceStillEndsTheDischarge() async {
        let controller = await dischargingController()
        controller.setEnabled(false)
        controller.setEnabled(true)
        await controller.check()
        await check(controller)
        XCTAssertEqual(controller.state.activity, .none)
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertEqual(journal.count("discharge-off"), 1)
        XCTAssertEqual(controller.state.availability, .on)
    }

    /// A new session says `ok` to a cut it knows nothing about.
    func testDisableDoesNotBelieveANewSessionAboutAnOldCut() async {
        let controller = await dischargingController()
        restoreWorks.value = false
        session.die()
        await settle()
        await check(controller)
        controller.setLED(.green)
        await check(controller)
        XCTAssertEqual(journal.steps.last, "magsafe-led green")
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(journal.count("discharge-off"), 0)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        XCTAssertEqual(marker.load()?.sessionOpen, true)
    }

    func testDisableThatFailsIsTriedAgain() async {
        let controller = await runningController()
        limiter.writeFails.value = true
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(controller.state.failure, .limitNotSet)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        limiter.writeFails.value = false
        await check(controller)
        XCTAssertNil(controller.state.failure)
        XCTAssertNil(marker.load())
        XCTAssertEqual(limiter.limit.value, 100)
    }

    func testDisableKeepsAnAdoptedLimit() async {
        let controller = await runningController()
        limiter.limit.value = 90
        await check(controller)
        await check(controller)
        XCTAssertEqual(settings.settings.battery.limit, 90)
        journal.clear()
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(journal.steps, [])
        XCTAssertEqual(limiter.limit.value, 90)
        XCTAssertNil(marker.load())

        // The next time counts from what is found then.
        limiter.limit.value = 95
        settings.settings.battery.limit = 80
        settings.settings.battery.enabled = true
        await check(controller)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 95))
    }

    func testAdoptedLimitComesBackAfterAtoBarsOwn() async {
        let controller = await runningController()
        limiter.limit.value = 90
        await check(controller)
        await check(controller)
        reading.value.isCharging = true
        controller.setLimit(95)
        await check(controller)
        XCTAssertEqual(limiter.limit.value, 95)
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(limiter.limit.value, 90)
        XCTAssertNil(marker.load())
    }

    func testAdoptedLimitIsStillTheOneToRestoreAfterARelaunch() async {
        settings.settings.battery.enabled = true
        settings.settings.battery.limit = 90
        limiter.limit.value = 90
        reading.value.isCharging = true
        let controller = makeController()
        await controller.check()
        XCTAssertNil(marker.load())
        // Changed in System Settings and in AtoBar between two checks: AtoBar's is written over it.
        limiter.limit.value = 100
        controller.setLimit(95)
        await check(controller)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 90))
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(limiter.limit.value, 90)
        XCTAssertNil(marker.load())
    }

    func testLimitFoundAtATemporaryOneIsRecorded() async {
        settings.settings.battery.enabled = true
        settings.settings.battery.limit = 95
        let controller = makeController()
        limiter.readFails.value = true
        await controller.check()
        controller.startTopUp()
        limiter.readFails.value = false
        await check(controller)
        XCTAssertEqual(controller.state.activity, .topUp)
        XCTAssertEqual(journal.count("limit 100"), 0)
        XCTAssertEqual(marker.load(), BatteryMarker(limitToRestore: 95, originalLimit: 100))
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(limiter.limit.value, 100)
        XCTAssertNil(marker.load())
    }

    func testLaunchWithControlOffRestoresALeftoverOriginal() async throws {
        try marker.save(BatteryMarker(originalLimit: 95))
        limiter.limit.value = 80
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(journal.steps, ["capabilities", "limit 95"])
        XCTAssertNil(marker.load())
        XCTAssertEqual(controller.state.availability, .off)
    }

    func testClearingTheSettingElsewhereDisables() async {
        let controller = await dischargingController()
        settings.settings = AppSettings()
        await controller.check()
        XCTAssertEqual(journal.steps, ["discharge-off", "stop", "limit 100"])
        XCTAssertNil(marker.load())
        XCTAssertEqual(controller.state.availability, .off)
    }

    func testSettingControlOnElsewhereDoesTheSameSteps() async {
        let controller = makeController()
        await controller.check()
        limiter.limit.value = 95
        settings.settings.battery.enabled = true
        await controller.check()
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 95))
        XCTAssertTrue(settings.moduleConfig(for: .power).enabled)
        controller.setEnabled(false)
        await controller.check()
        XCTAssertEqual(limiter.limit.value, 95)
    }

    func testLaunchLeavesAHiddenPowerModuleAlone() async {
        _ = await runningController()
        XCTAssertFalse(settings.moduleConfig(for: .power).enabled)
    }

    func testUnsupportedMacWithControlOnKeepsTheOriginal() async throws {
        try marker.save(BatteryMarker(originalLimit: 95))
        settings.settings.battery.enabled = true
        capabilities.value = Self.unsupported
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(controller.state.availability, .unsupported)
        XCTAssertFalse(controller.needsTimeToQuit)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 95))
        XCTAssertEqual(journal.steps, ["capabilities"])
        // macOS answers later.
        capabilities.value = Self.apple
        await check(controller, after: 60)
        XCTAssertEqual(controller.state.availability, .unsupported)
        await check(controller, after: 600)
        XCTAssertEqual(controller.state.availability, .on)
    }

    // MARK: Which session

    func testUndoNeverOpensASession() async {
        let actuator = BatteryActuator(makeDependencies())
        let answers = [
            await actuator.endCut(), await actuator.setLED(.system), await actuator.inhibitCharge(false),
            await actuator.capCharge(100), await actuator.forbidLidClosed(), await actuator.endLeftSleepOff()
        ]
        XCTAssertEqual(answers, Array(repeating: .skipped, count: 6))
        XCTAssertEqual(journal.all, [])
        XCTAssertNil(marker.load())
    }

    /// Whatever comes next must not hide from the controller that something was lost.
    func testNoSessionOpensBeforeALossIsDealtWith() async {
        let actuator = BatteryActuator(makeDependencies())
        _ = await actuator.cut(floor: 50)
        session.die(isHeard: false)
        for _ in 0..<2 {
            let answer = await actuator.setLED(.green)
            XCTAssertEqual(answer, .lost)
        }
        XCTAssertEqual(journal.count("open"), 1)
        XCTAssertTrue(actuator.held.mayBeCut)
        actuator.settleLoss()
        let answer = await actuator.setLED(.green)
        XCTAssertEqual(answer, .done)
        // The end of the first session is heard only now.
        actuator.noteEnd(of: BatterySessionID(1))
        XCTAssertTrue(actuator.held.isSessionOpen)
        // And the second one knows nothing of the cut.
        let end = await actuator.endCut()
        XCTAssertEqual(end, .done)
        XCTAssertTrue(actuator.held.mayBeCut)
        XCTAssertEqual(marker.load()?.sessionOpen, true)
    }

    func testEventOfAnEarlierSessionChangesNothing() async {
        let controller = await dischargingController()
        session.die()
        await settle()
        await check(controller)
        await check(controller, after: 60)
        controller.startDischarge()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
        journal.clear()
        session.say(.floor, of: 1)
        await settle()
        await check(controller)
        XCTAssertEqual(journal.steps, [])
        XCTAssertEqual(controller.state.status, .discharging(to: 80))
    }

    // MARK: Marker

    func testMarkerIsWrittenBeforeEveryTemporaryStep() async {
        let controller = await runningController {
            $0.led = .green
            $0.allowLidClosed = true
        }
        let seen = Box<[String: BatteryMarker]>([:])
        journal.observer = { [marker] item in seen.value[item] = marker.load() ?? BatteryMarker() }
        controller.startCalibration()
        await controller.check()
        XCTAssertEqual(seen.value["limit 100"]?.limitToRestore, 80)
        XCTAssertEqual(seen.value["clamshell-sleep on"]?.sleepDisabledByUs, true)
        XCTAssertEqual(seen.value["clamshell-sleep on"]?.sessionOpen, true)
        await check(controller, at: 100)
        XCTAssertEqual(seen.value["discharge-on 15"]?.sessionOpen, true)
        XCTAssertEqual(seen.value["discharge-on 15"]?.limitToRestore, 80)
        XCTAssertEqual(
            marker.load(),
            BatteryMarker(sessionOpen: true, sleepDisabledByUs: true, limitToRestore: 80, originalLimit: 100)
        )
    }

    func testLEDIsMarkedToo() async {
        let seen = Box<BatteryMarker?>(nil)
        journal.observer = { [marker] in if $0 == "magsafe-led green" { seen.value = marker.load() } }
        _ = await runningController { $0.led = .green }
        XCTAssertEqual(seen.value?.sessionOpen, true)
    }

    func testNoStepWhenTheMarkerCannotBeSaved() async throws {
        let controller = await runningController()
        await check(controller, at: 90)
        try lockMarker()
        journal.clear()
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(journal.steps, [])
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        controller.startDischarge()
        await controller.check()
        XCTAssertEqual(journal.steps, [])
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.status, .paused(.helper))
        unlockMarker()
        await check(controller)
        XCTAssertEqual(journal.steps, ["discharge-on 80"])
        XCTAssertNil(controller.state.failure)
    }

    func testUserLimitChangedDuringTopUpIsTheOneToRestore() async {
        let controller = await runningController()
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(marker.load()?.limitToRestore, 80)
        controller.setLimit(90)
        await check(controller)
        XCTAssertEqual(marker.load()?.limitToRestore, 90)
        XCTAssertEqual(limiter.limit.value, 100)
    }

    func testUsersOwnSleepSettingIsNotMarked() async {
        let controller = await runningController { $0.allowLidClosed = true }
        sleepDisabled.value = true
        controller.startCalibration()
        await controller.check()
        XCTAssertEqual(journal.count("clamshell-sleep on"), 1)
        XCTAssertEqual(marker.load()?.sleepDisabledByUs, false)
        XCTAssertEqual(marker.load()?.sessionOpen, true)
    }

    func testUnreadableSleepSettingSendsNothing() async {
        let controller = await runningController { $0.allowLidClosed = true }
        sleepDisabled.value = nil
        controller.startCalibration()
        await controller.check()
        XCTAssertEqual(journal.steps, ["limit 100"])
        XCTAssertEqual(marker.load()?.sleepDisabledByUs, false)
    }

    func testMarkerStaysWhenClosingDidNotRestore() async {
        let controller = await dischargingController()
        session.stopRestores.value = false
        restoreWorks.value = false
        controller.stopActivity()
        await controller.check()
        XCTAssertEqual(journal.steps, ["discharge-off", "stop", "restoreHardware"])
        XCTAssertEqual(marker.load()?.sessionOpen, true)
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        XCTAssertEqual(controller.state.dischargeBlocker, .helper)
        // `stop` stays false, so only the restore counts.
        restoreWorks.value = true
        await check(controller, after: 60)
        XCTAssertEqual(journal.count("restoreHardware"), 1)
        await check(controller, after: 240)
        XCTAssertEqual(journal.count("restoreHardware"), 2)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        XCTAssertNil(controller.state.failure)
    }

    func testALaterCleanSessionDoesNotClearAnEarlierFailure() async {
        let controller = await dischargingController()
        session.stopRestores.value = false
        restoreWorks.value = false
        controller.stopActivity()
        await controller.check()
        session.stopRestores.value = true
        controller.setLED(.green)
        await check(controller)
        controller.setLED(.system)
        await check(controller)
        XCTAssertEqual(journal.steps.suffix(4).filter { $0 != "restoreHardware" }.last, "stop")
        XCTAssertEqual(marker.load()?.sessionOpen, true)
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
    }

    func testLidPermissionIsNotSentWhileRecoveryIsIncomplete() async throws {
        helper.value = .outdated
        settings.settings.battery.enabled = true
        settings.settings.battery.allowLidClosed = true
        try marker.save(BatteryMarker(sleepDisabledByUs: true, originalLimit: 100))
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        XCTAssertEqual(journal.steps, ["capabilities", "limit 80"])

        // The helper is there, but `off` is refused.
        journal.clear()
        helper.value = .current
        session.errors.value = ["clamshell-sleep": .refused(.failed)]
        controller.helperChanged()
        await controller.check()
        controller.startCalibration()
        await controller.check()
        XCTAssertEqual(journal.count("clamshell-sleep on"), 0)
        XCTAssertGreaterThanOrEqual(journal.count("clamshell-sleep off"), 1)
        XCTAssertEqual(marker.load()?.sleepDisabledByUs, true)

        session.errors.value = [:]
        await check(controller, after: 300)
        await check(controller)
        XCTAssertEqual(journal.steps.suffix(3), ["clamshell-sleep off", "stop", "clamshell-sleep on"])
    }

    func testLeftoversAreNotRetriedDuringASession() async throws {
        try marker.save(BatteryMarker(sessionOpen: true, originalLimit: 100))
        restoreWorks.value = false
        settings.settings.battery.enabled = true
        settings.settings.battery.led = .green
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(journal.steps, ["capabilities", "restoreHardware", "limit 80", "magsafe-led green"])
        journal.clear()
        for _ in 0..<5 { await check(controller) }
        XCTAssertEqual(journal.steps, [])
        // The session makes room for it first.
        await check(controller, after: 250)
        XCTAssertEqual(journal.steps, ["stop", "restoreHardware", "magsafe-led green"])
        journal.clear()
        restoreWorks.value = true
        settings.settings.battery.led = .system
        await check(controller)
        XCTAssertEqual(journal.steps, ["stop", "restoreHardware"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
    }

    /// There the limit needs a session all the time, so waiting for a moment without one would never end.
    func testFailedRestoreIsTriedAgainOnADirectMac() async throws {
        for (percent, limit) in [(50, "charge-inhibit off"), (80, "charge-inhibit on")] {
            session = FakeSession(journal)
            journal.clear()
            try marker.save(BatteryMarker(sessionOpen: true))
            capabilities.value = Self.inhibit
            restoreWorks.value = false
            reading.value.percent = percent
            settings.settings.battery.enabled = true
            let controller = makeController()
            await controller.check()
            XCTAssertEqual(journal.steps, ["capabilities", "restoreHardware", limit])
            journal.clear()
            for _ in 0..<29 { await check(controller) }
            XCTAssertEqual(journal.steps, [])
            await check(controller)
            XCTAssertEqual(journal.steps, ["stop", "restoreHardware", limit])
            XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
            restoreWorks.value = true
            // Twice failed, so the next try waits 10 minutes.
            await check(controller, after: 300)
            XCTAssertEqual(journal.count("restoreHardware"), 1)
            await check(controller, after: 300)
            XCTAssertEqual(journal.steps.suffix(3), ["stop", "restoreHardware", limit])
            XCTAssertNil(controller.state.failure)
            for _ in 0..<40 { await check(controller) }
            XCTAssertEqual(journal.count("restoreHardware"), 2)
            controller.stopForQuit()
            XCTAssertNil(marker.load())
        }
    }

    /// Sleep opens no session, so the one that made room has to be back before.
    func testSleepDuringARetriedRestoreStillStopsTheCharge() async throws {
        try marker.save(BatteryMarker(sessionOpen: true))
        capabilities.value = Self.inhibit
        restoreWorks.value = false
        reading.value.percent = 50
        settings.settings.battery.enabled = true
        let controller = makeController()
        await controller.check()
        journal.clear()
        restoreWorks.value = true
        restoreDelay.value = 0.15
        now.value += 300
        let running = Task { await controller.check() }
        await wait { self.journal.count("restoreHardware") == 1 }
        controller.willSleep()
        XCTAssertEqual(journal.steps, ["stop", "restoreHardware", "charge-inhibit off", "charge-inhibit on"])
        await running.value
        XCTAssertEqual(journal.steps.last, "charge-inhibit on")
    }

    func testLeftSleepSettingIsTriedAgainInAnOpenSession() async throws {
        try marker.save(BatteryMarker(sleepDisabledByUs: true, originalLimit: 100))
        session.errors.value = ["clamshell-sleep": .refused(.failed)]
        settings.settings.battery.enabled = true
        settings.settings.battery.led = .green
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(journal.steps.last, "magsafe-led green")
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        journal.clear()
        session.errors.value = [:]
        await check(controller)
        XCTAssertEqual(journal.steps, [])
        await check(controller, after: 300)
        XCTAssertEqual(journal.steps, ["clamshell-sleep off"])
        XCTAssertEqual(journal.count("open"), 0)
        XCTAssertEqual(marker.load(), BatteryMarker(sessionOpen: true, originalLimit: 100))
        XCTAssertNil(controller.state.failure)
    }

    func testLidPermissionIsAskedAgainAfterAFailedWithdrawal() async {
        let controller = await dischargingController { $0.allowLidClosed = true; $0.led = .green }
        session.errors.value = ["clamshell-sleep": .refused(.failed)]
        controller.stopActivity()
        await controller.check()
        XCTAssertEqual(journal.count("clamshell-sleep off"), 1)
        session.errors.value = [:]
        journal.clear()
        controller.startDischarge()
        await controller.check()
        // The first light is the one macOS rewrote when the cut ended.
        XCTAssertEqual(journal.steps, ["magsafe-led green", "clamshell-sleep on", "discharge-on 80"])
    }

    /// The light must not keep the charger off.
    func testSessionMakesRoomWhenTheAdapterMayStillBeOff() async {
        let controller = await dischargingController()
        restoreWorks.value = false
        session.die()
        await settle()
        await check(controller)
        controller.setLED(.green)
        await check(controller)
        XCTAssertEqual(journal.steps.last, "magsafe-led green")
        restoreWorks.value = true
        journal.clear()
        await check(controller, after: 60)
        XCTAssertEqual(journal.steps, [])
        await check(controller, after: 300)
        XCTAssertEqual(journal.steps, ["stop", "restoreHardware", "magsafe-led green"])
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertNil(controller.state.failure)
    }

    func testLeftoversAreUndoneWithControlOff() async throws {
        try marker.save(BatteryMarker(sessionOpen: true, sleepDisabledByUs: true))
        helper.value = .notInstalled
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(journal.steps, ["capabilities"])
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        helper.value = .current
        controller.helperChanged()
        await controller.check()
        XCTAssertEqual(journal.steps, ["capabilities", "restoreHardware", "clamshell-sleep off", "stop"])
        XCTAssertNil(marker.load())
        XCTAssertNil(controller.state.failure)
    }

    // MARK: Checks

    func testChecksNeverOverlap() async {
        let controller = await runningController { $0.led = .green }
        limiter.delay.value = 0.02
        session.delay.value = 0.01
        controller.startTopUp()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<6 {
                group.addTask { @MainActor in
                    controller.setLED(index % 2 == 0 ? .amber : .green)
                    if index == 3 { controller.stopActivity() }
                    await controller.check()
                }
            }
        }
        XCTAssertEqual(journal.overlap, 1)
        XCTAssertEqual(limiter.limit.value, 80)
    }

    func testQuickLimitChangesApplyTheLastOne() async {
        try? marker.save(BatteryMarker(originalLimit: 100))
        settings.settings.battery.enabled = true
        reading.value.isCharging = true
        let controller = makeController(checksByItself: true)
        controller.start(after: nil)
        await wait { self.journal.count("limit 80") == 1 && controller.state.availability == .on }
        journal.clear()
        for percent in [85, 90, 95, 100, 95, 85, 90] { controller.setLimit(percent) }
        await wait { self.limiter.limit.value == 90 }
        await settle()
        XCTAssertEqual(journal.steps, ["limit 90"])
        XCTAssertEqual(controller.state.limit, 90)
        controller.stopForQuit()
    }

    func testStartWaitsForRecovery() async {
        let recovery = Box(false)
        let controller = makeController(checksByItself: true)
        controller.start(after: Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            recovery.value = true
        })
        controller.setEnabled(true)
        journal.observer = { _ in XCTAssertTrue(recovery.value) }
        await wait { controller.state.availability == .on }
        controller.stopForQuit()
    }

    func testEveryCheckKeepsTheSessionAlive() async {
        let controller = await dischargingController()
        for count in 1...3 {
            await check(controller)
            XCTAssertGreaterThanOrEqual(journal.count("keepAlive"), count)
        }
        // Also in the short wakes of a sleeping Mac, and then nothing else happens.
        controller.willSleep()
        journal.clear()
        await check(controller)
        XCTAssertEqual(journal.all, ["keepAlive"])
    }

    func testSessionClosesWhenNothingNeedsIt() async {
        let controller = await dischargingController()
        await check(controller, at: 80)
        XCTAssertEqual(journal.steps, ["discharge-off", "stop"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.heldActivities, [])
    }

    func testActivitiesAreHeldOnlyAsLongAsNeeded() async {
        let controller = await runningController()
        XCTAssertEqual(controller.heldActivities, [])
        controller.startCalibration()
        await controller.check()
        XCTAssertTrue(controller.heldActivities.contains(.idleSystemSleepDisabled))
        XCTAssertTrue(controller.heldActivities.contains(.userInitiatedAllowingIdleSystemSleep))
        controller.stopActivity()
        await controller.check()
        XCTAssertEqual(controller.heldActivities, [])
        XCTAssertEqual(notices, [.calibrationCancelled])
    }

    // MARK: Limit

    func testLimitFailureIsShownAndRetried() async {
        let controller = await runningController()
        limiter.writeFails.value = true
        reading.value.isCharging = true
        controller.setLimit(90)
        await check(controller)
        XCTAssertEqual(controller.state.failure, .limitNotSet)
        await check(controller)
        XCTAssertEqual(journal.steps, ["limit 90", "limit 90"])
        limiter.writeFails.value = false
        await check(controller)
        XCTAssertNil(controller.state.failure)
        await check(controller)
        XCTAssertEqual(journal.steps, ["limit 90", "limit 90", "limit 90"])
    }

    func testSystemSettingsChangeIsAdoptedOnTheSecondCheck() async {
        let controller = await runningController()
        limiter.limit.value = 90
        await check(controller)
        XCTAssertEqual(settings.settings.battery.limit, 80)
        await check(controller)
        XCTAssertEqual(settings.settings.battery.limit, 90)
        XCTAssertEqual(controller.state.limit, 90)
        XCTAssertNil(marker.load())
        XCTAssertEqual(journal.steps, [])
    }

    /// The marker could not be cleared after a Top Up, so it still names the limit from before.
    func testAdoptionForgetsAnOlderLimitToRestore() async throws {
        try marker.save(BatteryMarker(limitToRestore: 80, originalLimit: 100))
        let actuator = BatteryActuator(makeDependencies())
        actuator.loadMarker()
        XCTAssertTrue(actuator.adoptLimit(85))
        _ = await actuator.setLimit(90, own: 90, found: 85)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 85))
    }

    func testAdoptionWaitsForTheMarker() async throws {
        let controller = await runningController()
        limiter.limit.value = 90
        await check(controller)
        try lockMarker()
        await check(controller)
        XCTAssertEqual(settings.settings.battery.limit, 80)
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        unlockMarker()
        await check(controller)
        await check(controller)
        XCTAssertEqual(settings.settings.battery.limit, 90)
        XCTAssertNil(marker.load())
        XCTAssertNil(controller.state.failure)
    }

    func testForeignLimitThatGoesAwayIsNotAdopted() async {
        let controller = await runningController()
        for value in [90, 80, 95, 80] {
            limiter.limit.value = value
            await check(controller)
        }
        XCTAssertEqual(settings.settings.battery.limit, 80)
        XCTAssertEqual(journal.steps, [])
    }

    func testChangeDuringTopUpIsWrittenOver() async {
        let controller = await runningController()
        controller.startTopUp()
        await controller.check()
        limiter.limit.value = 90
        await check(controller)
        XCTAssertEqual(journal.steps, ["limit 100", "limit 100"])
        XCTAssertEqual(settings.settings.battery.limit, 80)
        XCTAssertEqual(marker.load()?.limitToRestore, 80)
    }

    func testCapabilitiesWithoutTheKeysSeenBeforeAreNotBelieved() async {
        let controller = await runningController()
        capabilities.value = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [80, 85, 90, 95, 100], hardware: BatteryHardware()
        )
        controller.willSleep()
        controller.didWake()
        await check(controller, at: 90)
        XCTAssertEqual(controller.state.capabilities, Self.apple)
        XCTAssertNil(controller.state.dischargeBlocker)
    }

    func testBlockersSayWhyAButtonIsOff() async {
        let controller = await runningController()
        await check(controller, at: 90)
        XCTAssertNil(controller.state.topUpBlocker)
        XCTAssertNil(controller.state.calibrationBlocker)
        helper.value = .outdated
        controller.helperChanged()
        await check(controller)
        XCTAssertNil(controller.state.topUpBlocker)
        XCTAssertEqual(controller.state.dischargeBlocker, .helper)
        XCTAssertEqual(controller.state.calibrationBlocker, .helper)
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await check(controller)
        XCTAssertEqual(controller.state.topUpBlocker, .unplugged)
        XCTAssertEqual(controller.state.calibrationBlocker, .unplugged)
        controller.setEnabled(false)
        await controller.check()
        XCTAssertNil(controller.state.topUpBlocker)
        XCTAssertNil(controller.state.calibrationBlocker)
    }

    func testRaisedLimitStartsTheCharge() async {
        let controller = await runningController()
        controller.setLimit(90)
        await check(controller)
        XCTAssertEqual(journal.steps, ["limit 100"])
        XCTAssertEqual(controller.state.status, .waitingToCharge(to: 90))
        XCTAssertEqual(marker.load()?.limitToRestore, 90)
        reading.value.isCharging = true
        await check(controller)
        XCTAssertEqual(journal.steps, ["limit 100", "limit 90"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
    }

    // MARK: Discharge

    func testPausedAdapterIsPublishedOnlyAfterOk() async {
        let controller = await runningController()
        await check(controller, at: 90)
        session.delay.value = 0.1
        controller.startDischarge()
        let running = Task { await controller.check() }
        await wait { self.journal.count("discharge-on 80") == 1 }
        XCTAssertFalse(controller.state.isAdapterPaused)
        await running.value
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.status, .discharging(to: 80))
        controller.stopActivity()
        XCTAssertTrue(controller.state.isAdapterPaused)
        await controller.check()
        XCTAssertFalse(controller.state.isAdapterPaused)
    }

    func testPauseIsAnnouncedBeforeTheCutAndEndedAfterIt() async {
        let controller = await runningController()
        let journal = self.journal!
        controller.onAdapterPause = { journal.add("paused \($0)") }
        await check(controller, at: 90)
        journal.clear()
        controller.startDischarge()
        await controller.check()
        XCTAssertEqual(journal.steps, ["paused true", "discharge-on 80"])
        controller.stopActivity()
        await controller.check()
        XCTAssertEqual(journal.steps.suffix(3), ["discharge-off", "paused false", "stop"])

        // A refused cut.
        journal.clear()
        session.errors.value = ["discharge-on": .refused(.failed)]
        controller.startDischarge()
        await controller.check()
        XCTAssertEqual(journal.steps, ["paused true", "discharge-on 80", "discharge-off", "paused false", "stop"])
        XCTAssertEqual(controller.state.activity, .none)

        // A real unplug.
        session.errors.value = [:]
        controller.startDischarge()
        await controller.check()
        journal.clear()
        reading.value.cableConnected = false
        session.errors.value = ["discharge-off": .refused(.failed)]
        await check(controller)
        XCTAssertEqual(journal.count("paused false"), 0)
        await check(controller)
        XCTAssertEqual(journal.count("paused false"), 1)
    }

    func testPauseEndsWithTheCutThatSleepEnded() async {
        var pauses: [Bool] = []
        let controller = await dischargingController()
        controller.onAdapterPause = { pauses.append($0) }
        controller.willSleep()
        XCTAssertEqual(pauses, [false])
        controller.stopActivity()
        controller.didWake()
        await check(controller)
        XCTAssertEqual(pauses, [false])
    }

    func testPauseEndsAfterWakeWhenSleepCouldNotWait() async {
        var pauses: [Bool] = []
        let controller = await dischargingController(undoLimit: 0.05)
        controller.onAdapterPause = { pauses.append($0) }
        session.delay.value = 0.2
        controller.willSleep()
        XCTAssertEqual(pauses, [])
        controller.stopActivity()
        controller.didWake()
        await check(controller)
        XCTAssertEqual(pauses, [false])
    }

    func testDischargeEndsWhenTheSessionEnds() async {
        let controller = await dischargingController { $0.automaticDischarge = true; $0.led = .green }
        session.die()
        await settle()
        await check(controller)
        XCTAssertEqual(journal.steps, ["restoreHardware", "stop"])
        XCTAssertEqual(notices, [.helperStopped(.backOn)])
        XCTAssertEqual(controller.state.activity, .none)
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.failure, .helperStopped)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        for _ in 0..<5 { await check(controller, after: 400) }
        XCTAssertEqual(journal.steps, ["restoreHardware", "stop"])
        XCTAssertEqual(notices, [.helperStopped(.backOn)])
        // The user may try again.
        controller.startDischarge()
        await check(controller)
        XCTAssertEqual(journal.steps.suffix(2), ["magsafe-led green", "discharge-on 80"])
        XCTAssertNil(controller.state.failure)
    }

    func testCommandAndEventCountAsOneEnd() async {
        for error in [BatterySessionError.ended, .timedOut] {
            let controller = await runningController()
            await check(controller, at: 90)
            notices = []
            journal.clear()
            session.errors.value = ["discharge-on": error]
            controller.startDischarge()
            await controller.check()
            await settle()
            await check(controller)
            XCTAssertEqual(journal.steps, ["discharge-on 80", "restoreHardware", "stop"])
            XCTAssertEqual(notices, [.helperStopped(.backOn)])
            XCTAssertFalse(controller.state.isAdapterPaused)
            controller.stopForQuit()
        }
    }

    func testNoticeSaysWhatHappenedToThePower() async {
        typealias Case = (power: BatteryPowerAfterStop, cuts: Bool, works: Bool, isPluggedIn: Bool)
        let cases: [Case] = [
            (.backOn, true, true, true), (.notConfirmed, true, false, true),
            // Only the light was on, or the charger is out.
            (.notAffected, false, true, true), (.notAffected, false, false, true), (.notAffected, true, false, false)
        ]
        for (power, cuts, works, isPluggedIn) in cases {
            session = FakeSession(journal)
            restoreWorks.value = true
            reading.value.externalConnected = true
            reading.value.cableConnected = true
            let controller = cuts ? await dischargingController { $0.led = .green } : await runningController { $0.led = .green }
            if !isPluggedIn {
                session.errors.value = ["discharge-off": .refused(.failed)]
                reading.value.externalConnected = false
                reading.value.cableConnected = false
                for _ in 0..<3 { await check(controller) }
            }
            notices = []
            restoreWorks.value = works
            session.die()
            await settle()
            await check(controller)
            XCTAssertEqual(notices, [.helperStopped(power)], "\(power) \(cuts) \(works) \(isPluggedIn)")
            controller.stopForQuit()
            try? marker.save(BatteryMarker())
        }
    }

    /// Sleep has put the power back before anybody on the main actor heard of the loss.
    func testNoticeAfterSleepStillKnowsOfTheCut() async {
        let controller = await controllerWithAnUnheardLoss()
        controller.willSleep()
        controller.didWake()
        await settle()
        await check(controller)
        XCTAssertEqual(notices, [.helperStopped(.backOn)])
    }

    /// And when sleep comes in the middle of putting it back.
    func testNoticeIsNotLostWhenSleepInterruptsTheRestore() async {
        let controller = await dischargingController()
        restoreDelay.value = 0.15
        session.die()
        await settle()
        let running = Task { await controller.check() }
        await wait { self.journal.count("restoreHardware") == 1 }
        controller.willSleep()
        await running.value
        XCTAssertEqual(notices, [.helperStopped(.backOn)])
    }

    func testEndedSessionAlsoAllowsSleepAgain() async {
        let controller = await dischargingController { $0.allowLidClosed = true }
        XCTAssertEqual(marker.load()?.sleepDisabledByUs, true)
        session.die()
        await settle()
        await check(controller)
        XCTAssertEqual(journal.steps, ["restoreHardware", "stop", "clamshell-sleep off", "stop"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        XCTAssertEqual(notices, [.helperStopped(.backOn)])
    }

    func testEndedSessionThatCannotBeRestoredSaysSo() async {
        let controller = await dischargingController()
        restoreWorks.value = false
        var failures: [BatteryControlState.Failure?] = []
        controller.onNotice = { _ in failures.append(controller.state.failure) }
        session.die()
        await settle()
        await check(controller)
        XCTAssertEqual(failures, [.recoveryIncomplete])
        XCTAssertEqual(marker.load()?.sessionOpen, true)
        // A new helper would answer `ok` without touching the adapter, so it is not asked.
        for _ in 0..<40 { await check(controller) }
        XCTAssertEqual(journal.count("discharge-off"), 0)
        XCTAssertEqual(journal.count("restoreHardware"), 2)
    }

    /// The cut is not from this session but from the run before, as the marker says. The helper stops, and nobody
    /// knows whether the charger is on.
    func testNoticeKnowsOfACutFromAnEarlierRun() async throws {
        for isKeyReadable in [true, false] {
            session = FakeSession(journal)
            notices = []
            try marker.save(BatteryMarker(sessionOpen: true, originalLimit: 100))
            settings.settings.battery.enabled = true
            settings.settings.battery.led = .green
            restoreWorks.value = false
            reading.value.isAdapterCut = isKeyReadable ? true : nil
            reading.value.externalConnected = false
            let controller = makeController()
            await controller.check()
            XCTAssertEqual(controller.state.isAdapterPaused, isKeyReadable, "only the key says so")
            XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
            session.die()
            await settle()
            await check(controller)
            XCTAssertEqual(notices, [.helperStopped(.notConfirmed)], "readable \(isKeyReadable)")
            controller.stopForQuit()
        }
    }

    /// Without a helper nothing can end it, and the card has to say so.
    func testCutFromAnEarlierRunIsKnownWithoutTheHelper() async throws {
        try marker.save(BatteryMarker(originalLimit: 100))
        settings.settings.battery.enabled = true
        helper.value = .notInstalled
        reading.value.isAdapterCut = true
        reading.value.externalConnected = false
        let controller = makeController()
        await controller.check()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.failure, .recoveryIncomplete)
        XCTAssertEqual(journal.count("restoreHardware"), 0)
        helper.value = .current
        controller.helperChanged()
        await check(controller)
        XCTAssertEqual(journal.count("restoreHardware"), 1)
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertNil(controller.state.failure)
    }

    /// 5, 10, 20 and 40 minutes, then every hour. The failure is shown all the time.
    func testRestoreThatKeepsFailingBacksOff() async {
        let controller = await dischargingController()
        restoreWorks.value = false
        session.die()
        await settle()
        var attempts: [Int] = []
        var failures: [BatteryControlState.Failure?] = []
        for minute in 0..<300 {
            let before = journal.count("restoreHardware")
            await check(controller, after: 60)
            if journal.count("restoreHardware") > before { attempts.append(minute) }
            if !failures.contains(controller.state.failure) { failures.append(controller.state.failure) }
        }
        XCTAssertEqual(attempts, [0, 5, 15, 35, 75, 135, 195, 255])
        XCTAssertEqual(failures, [.recoveryIncomplete])
        // A wake, a user action and a helper that comes back each try again at once, and from the start. The light
        // stays as it is, because a session that closes turns the charger back on, and the key showing that is a
        // reason of its own.
        let events: [() -> Void] = [
            { controller.willSleep(); controller.didWake() },
            { controller.setLED(.system) },
            { self.helper.value = .outdated; controller.helperChanged() }
        ]
        for (index, event) in events.enumerated() {
            event()
            let before = journal.count("restoreHardware")
            await check(controller)
            if index == 2 {
                helper.value = .current
                await check(controller, after: 300)
            }
            XCTAssertEqual(journal.count("restoreHardware"), before + 1, "event \(index)")
            await check(controller, after: 290)
            XCTAssertEqual(journal.count("restoreHardware"), before + 1, "event \(index)")
            await check(controller, after: 10)
            XCTAssertEqual(journal.count("restoreHardware"), before + 2, "event \(index)")
        }
    }

    /// The last quit set the 80% hold, and this run quits before its first check has taken that over. With the option
    /// off the next launch would not know of the hold any more.
    func testHoldFromTheLastRunSurvivesAQuitBeforeTheFirstCheck() async throws {
        capabilities.value = Self.inhibit
        let changes: [(BatteryController) -> Void] = [
            { $0.setEnabled(false) },
            { [settings] _ in settings!.settings.battery = BatteryPreferences() },
            { [settings] _ in settings!.settings.battery.hold80AfterQuit = false }
        ]
        for (index, change) in changes.enumerated() {
            session = FakeSession(journal)
            try marker.save(BatteryMarker(originalLimit: 90))
            settings.settings.battery.enabled = true
            settings.settings.battery.hold80AfterQuit = true
            let controller = makeController()
            change(controller)
            XCTAssertTrue(controller.needsTimeToQuit, "change \(index)")
            await controller.prepareForQuit()
            controller.stopForQuit()
            // A Mac without the Apple limit has nothing to put back there once control is off.
            XCTAssertEqual(marker.load()?.sessionOpen, true, "change \(index)")
        }
        // Nothing was held where there is no hold, and nothing to do where the option stays on.
        for (hardware, option) in [(Self.apple, false), (Self.inhibit, true)] {
            capabilities.value = hardware
            try marker.save(BatteryMarker(originalLimit: 90))
            settings.settings.battery.hold80AfterQuit = true
            let controller = makeController()
            settings.settings.battery.hold80AfterQuit = option
            await controller.prepareForQuit()
            controller.stopForQuit()
            XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 90))
        }
    }

    /// Heat asks for something that cannot be done, so nothing is "stopping the charge".
    func testHeatThatNothingCanStopSaysSo() async throws {
        // Below 80% the cut needs the marker, and at 80% or more the lower limit does.
        for percent in [70, 85] {
            session = FakeSession(journal)
            let controller = await runningController {
                $0.disconnectWhenHot = true
                $0.limit = 100
            }
            reading.value.isCharging = true
            reading.value.temperatureCelsius = 40
            try lockMarker()
            await check(controller, at: percent)
            XCTAssertEqual(controller.state.status, .hotCannotPause, "\(percent)%")
            await check(controller)
            XCTAssertEqual(controller.state.status, .hotCannotPause, "\(percent)%")
            unlockMarker()
            controller.stopForQuit()
            reading.value.temperatureCelsius = 30
        }
        // The lid is closed as far as the helper knows.
        session = FakeSession(journal)
        let controller = await runningController { $0.disconnectWhenHot = true }
        session.errors.value = ["discharge-on": .refused(.lid)]
        reading.value.isCharging = true
        reading.value.temperatureCelsius = 40
        await check(controller, at: 70)
        XCTAssertEqual(controller.state.status, .hotCannotPause)
    }

    func testLostHeatCutIsNotPlannedAgain() async {
        let controller = await runningController { $0.disconnectWhenHot = true }
        reading.value.temperatureCelsius = 40
        await check(controller, at: 70)
        XCTAssertEqual(controller.state.status, .hotStopping)
        await check(controller)
        XCTAssertEqual(controller.state.status, .hotPowerOff(to: 60))
        session.die()
        await settle()
        await check(controller)
        for _ in 0..<5 { await check(controller) }
        XCTAssertEqual(journal.count("discharge-on 60"), 1)
        XCTAssertEqual(controller.state.status, .hotCannotPause)
        // Nor once the user does something else while it is still hot.
        controller.setLED(.green)
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(journal.count("magsafe-led green"), 1)
        XCTAssertEqual(journal.count("discharge-on 60"), 1)
    }

    func testRefusedHeatCutIsNotPlannedAgain() async {
        let controller = await runningController { $0.disconnectWhenHot = true }
        session.errors.value = ["discharge-on": .refused(.failed)]
        reading.value.temperatureCelsius = 40
        await check(controller, at: 70)
        for _ in 0..<5 { await check(controller) }
        XCTAssertEqual(journal.count("discharge-on 60"), 1)
        XCTAssertEqual(controller.state.status, .hotCannotPause)
    }

    func testBusyHelper() async {
        let controller = await runningController()
        await check(controller, at: 90)
        session.errors.value = ["open": .busy]
        journal.clear()
        controller.startDischarge()
        await controller.check()
        XCTAssertEqual(controller.state.failure, .helperBusy)
        XCTAssertEqual(controller.state.status, .paused(.helper))
        XCTAssertEqual(controller.state.activity, .discharge)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        await check(controller)
        XCTAssertEqual(controller.state.failure, .helperBusy)
        XCTAssertEqual(journal.count("open"), 1)
        XCTAssertEqual(journal.steps, [])
        session.errors.value = [:]
        await check(controller, after: 60)
        XCTAssertNil(controller.state.failure)
        XCTAssertTrue(controller.state.isAdapterPaused)
    }

    func testLimitThatFailsAfterALostSessionIsShown() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        let stopped = BatteryControlState.Failure.helperStopped
        session.die()
        await settle()
        await check(controller)
        XCTAssertEqual(controller.state.failure, stopped)
        session.errors.value = ["charge-inhibit": .refused(.failed)]
        await check(controller, after: 300)
        XCTAssertEqual(controller.state.failure, .limitNotSet)
        session.errors.value = [:]
        await check(controller)
        XCTAssertEqual(controller.state.failure, stopped)
    }

    /// The pause after a helper that cannot start changes nothing about why the limit is not set.
    func testLimitThatCannotBeSentAfterALostSessionIsShown() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        session.die()
        await settle()
        await check(controller)
        session.errors.value = ["open": .startFailed("no")]
        await check(controller, after: 300)
        XCTAssertEqual(controller.state.failure, .limitNotSet)
        await check(controller)
        XCTAssertEqual(controller.state.failure, .limitNotSet)
    }

    func testBusyIsForgottenWhenNothingNeedsTheHelper() async {
        let controller = await runningController()
        await check(controller, at: 90)
        session.errors.value = ["open": .busy]
        controller.startDischarge()
        await controller.check()
        XCTAssertEqual(controller.state.failure, .helperBusy)
        controller.stopActivity()
        await controller.check()
        XCTAssertNil(controller.state.failure)
    }

    /// The user has to know why nothing cuts any more, also after the helper was busy with something else.
    func testBusyDoesNotHideWhatIsSwitchedOff() async {
        capabilities.value = Self.inhibit
        let controller = await runningController { $0.automaticDischarge = true }
        let stopped = BatteryControlState.Failure.helperStopped
        session.die()
        await settle()
        await check(controller)
        // On a Mac like this the limit needs the helper, so this says more than that it is not set.
        XCTAssertEqual(controller.state.failure, stopped)
        session.errors.value = ["open": .busy]
        await check(controller, after: 300)
        XCTAssertEqual(controller.state.failure, stopped)
        session.errors.value = [:]
        await check(controller, after: 60)
        XCTAssertEqual(journal.steps.last, "charge-inhibit on")
        XCTAssertEqual(controller.state.failure, stopped)
        controller.setLED(.green)
        await controller.check()
        XCTAssertNil(controller.state.failure)
    }

    func testOutdatedHelperOffersNoCut() async {
        for state in [HelperState.outdated, .notInstalled] {
            helper.value = state
            let controller = await runningController {
                $0.automaticDischarge = true
                $0.led = .green
            }
            await check(controller, at: 90)
            XCTAssertEqual(controller.state.dischargeBlocker, .helper)
            XCTAssertEqual(controller.state.helper, state)
            controller.startDischarge()
            await controller.check()
            XCTAssertEqual(controller.state.activity, .none)
            XCTAssertEqual(journal.steps, [])
            controller.stopForQuit()
        }
    }

    func testHelperThatCannotStartEndsTheDischarge() async {
        let controller = await runningController()
        await check(controller, at: 90)
        session.errors.value = ["open": .startFailed("a password is required")]
        journal.clear()
        controller.startDischarge()
        await controller.check()
        for _ in 0..<5 { await check(controller) }
        XCTAssertEqual(controller.state.failure, .helperNotStarted, "never what sudo said")
        XCTAssertEqual(controller.state.activity, .none)
        XCTAssertEqual(journal.count("open"), 1)
        XCTAssertEqual(journal.steps, [])
    }

    func testRefusedForSleepOrLidTriesAgain() async {
        for (reason, pause) in [(BatteryRefusal.sleep, BatteryPauseReason.helper), (.lid, .lidClosed)] {
            let controller = await runningController()
            await check(controller, at: 90)
            journal.clear()
            session.errors.value = ["discharge-on": .refused(reason)]
            controller.startDischarge()
            await controller.check()
            XCTAssertEqual(journal.steps, ["discharge-on 80", "discharge-off"])
            XCTAssertEqual(controller.state.activity, .discharge)
            XCTAssertEqual(controller.state.status, .paused(pause))
            XCTAssertNil(controller.state.failure)
            session.errors.value = [:]
            await check(controller)
            XCTAssertTrue(controller.state.isAdapterPaused)
            controller.stopForQuit()
        }
    }

    func testLidEventIsConfirmedBeforeTheAdapterCountsAsOn() async {
        let controller = await dischargingController()
        session.say(.lid)
        reading.value.isLidClosed = true
        session.errors.value = ["discharge-off": .refused(.failed)]
        await settle()
        XCTAssertTrue(controller.state.isAdapterPaused)
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.failure, .chargerStuck)
        session.errors.value = [:]
        await check(controller)
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.status, .paused(.lidClosed))
        XCTAssertNil(controller.state.failure)
    }

    func testFloorEventEndsTheDischarge() async {
        let controller = await dischargingController()
        await check(controller, at: 81)
        session.say(.floor)
        await settle()
        await check(controller)
        XCTAssertEqual(journal.steps, ["discharge-off", "stop"])
        XCTAssertEqual(controller.state.activity, .none)
        XCTAssertNil(controller.state.failure)
    }

    func testFloorRefusalFarFromTheFloorPausesTheDischarge() async {
        let controller = await runningController()
        await check(controller, at: 90)
        session.errors.value = ["discharge-on": .refused(.floor)]
        journal.clear()
        controller.startDischarge()
        await controller.check()
        XCTAssertEqual(journal.count("discharge-on 80"), 1)
        XCTAssertEqual(controller.state.activity, .discharge)
        XCTAssertEqual(controller.state.status, .paused(.helper))
        for _ in 0..<5 { await check(controller) }
        XCTAssertEqual(journal.count("discharge-on 80"), 1)
        // A repaired helper may try at once.
        session.errors.value = [:]
        controller.helperChanged()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
    }

    /// The floor the helper reports is the one of the cut before.
    func testLateFloorEventDoesNotCountForALowerFloor() async {
        let controller = await dischargingController { $0.limit = 85 }
        await check(controller, at: 86)
        controller.setLimit(80)
        session.delay.value = 0.1
        journal.clear()
        let running = Task { await controller.check() }
        await wait { self.journal.count("discharge-on 80") == 1 }
        session.say(.floor)
        await settle()
        XCTAssertFalse(controller.memory.helperReachedFloor)
        session.delay.value = 0
        await running.value
        XCTAssertEqual(journal.steps.filter { $0.hasPrefix("discharge") }, ["discharge-on 80", "discharge-on 80"])
        XCTAssertFalse(controller.memory.isHelperInTrouble)
        XCTAssertNil(controller.memory.lastHelperFloor)
        XCTAssertEqual(controller.state.activity, .discharge)
        XCTAssertTrue(controller.state.isAdapterPaused)
        // And no more after that.
        await check(controller)
        XCTAssertEqual(journal.count("discharge-on 80"), 2)
    }

    func testLEDReappliedAfterReplug() async {
        let controller = await runningController { $0.led = .green }
        await check(controller)
        XCTAssertEqual(journal.steps, [])
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        await check(controller)
        reading.value.externalConnected = true
        reading.value.cableConnected = true
        await check(controller)
        XCTAssertEqual(journal.steps, ["magsafe-led green"])
        await check(controller)
        XCTAssertEqual(journal.count("magsafe-led green"), 1)
    }

    // MARK: Automatic light

    private func lightSteps() -> [String] { journal.steps.filter { $0.hasPrefix("magsafe-led") } }

    private func unplug() {
        reading.value.externalConnected = false
        reading.value.cableConnected = false
        reading.value.isCharging = false
    }

    private func plugIn(charging: Bool) {
        reading.value.externalConnected = true
        reading.value.cableConnected = true
        reading.value.isCharging = charging
    }

    func testAutomaticLightFollowsTheCharge() async {
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        XCTAssertEqual(session.sentLights.value, ["amber"])
        // The battery stops charging at the limit.
        reading.value.isCharging = false
        await check(controller)
        XCTAssertEqual(lightSteps(), ["magsafe-led green"])
        // Nothing changed, nothing is sent.
        journal.clear()
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(lightSteps(), [])
    }

    func testAutomaticLightIsOffWhileDischarging() async {
        let controller = await runningController { $0.led = .automatic }
        await check(controller, at: 90)
        journal.clear()
        controller.startDischarge()
        await controller.check()
        XCTAssertTrue(controller.state.isAdapterPaused)
        // The light goes with the cut once the check after it has confirmed the cut.
        await check(controller)
        XCTAssertEqual(lightSteps(), ["magsafe-led off"])
        journal.clear()
        await check(controller)
        XCTAssertEqual(lightSteps(), [])
        // The discharge ends, and the battery charges again.
        controller.stopActivity()
        reading.value.isCharging = true
        await controller.check()
        await check(controller)
        // The cut ended and charging began: macOS rewrote the light, so the off that was sent is sent once more
        // before the colour that now fits.
        XCTAssertEqual(lightSteps(), ["magsafe-led off", "magsafe-led amber"])
    }

    func testAutomaticLightIsOffWhileTheKeyCannotBeRead() async {
        reading.value.isAdapterCut = nil
        _ = await runningController { $0.led = .automatic }
        XCTAssertEqual(session.sentLights.value, ["off"])
    }

    func testAutomaticLightIsLeftToTheSystemWhenUnplugged() async {
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        unplug()
        await check(controller)
        XCTAssertEqual(lightSteps(), ["magsafe-led system"])
        XCTAssertEqual(journal.steps.last, "stop")
        journal.clear()
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(journal.steps, [])
        XCTAssertEqual(journal.count("open"), 0)
    }

    func testAutomaticLightIsSentAgainAfterReplug() async {
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        unplug()
        await check(controller)
        journal.clear()
        plugIn(charging: false)
        await check(controller)
        XCTAssertEqual(lightSteps(), ["magsafe-led green"])
        journal.clear()
        await check(controller)
        XCTAssertEqual(lightSteps(), [])
    }

    func testAutomaticLightSendsNothingWithoutACurrentHelper() async {
        helper.value = .notInstalled
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(lightSteps(), [])
        XCTAssertEqual(journal.count("open"), 0)
        XCTAssertNil(controller.state.failure)
        XCTAssertEqual(settings.settings.battery.led, .automatic)
    }

    func testRefusedAutomaticLightFallsBackAndIsNotSentInALoop() async {
        session.errors.value = ["magsafe-led": .refused(.failed)]
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        XCTAssertEqual(controller.state.failure, .lightFailed)
        // The colour that follows would be another command, and it is refused as well.
        reading.value.isCharging = false
        for _ in 0..<5 { await check(controller) }
        unplug()
        await check(controller)
        plugIn(charging: true)
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(session.sentLights.value, ["amber"])
        XCTAssertEqual(controller.state.failure, .lightFailed)
        // The user acts, and one more try is made.
        session.errors.value = [:]
        controller.setLED(.automatic)
        await controller.check()
        XCTAssertEqual(session.sentLights.value, ["amber", "amber"])
        XCTAssertNil(controller.state.failure)
    }

    /// A session that did not start says nothing about the light. Every replug opens a new one, so a failed start
    /// has to be tried again and not end Automatic for good.
    func testAutomaticLightIsTriedAgainAfterASessionDidNotStart() async {
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        unplug()
        await check(controller)
        journal.clear()
        let before = session.sentLights.value
        session.errors.value = ["open": .startFailed("no")]
        plugIn(charging: true)
        await check(controller)
        XCTAssertNotEqual(controller.state.failure, .lightFailed)
        XCTAssertEqual(session.sentLights.value, before, "nothing could be sent")
        session.errors.value = [:]
        await check(controller, after: 300)
        XCTAssertEqual(session.sentLights.value, before + ["amber"])
        XCTAssertNil(controller.state.failure)
    }

    // MARK: Light that macOS takes back

    /// Finding 7 of the hardware test: during a discharge the light went from off to green when macOS rewrote it as
    /// the battery left "fully charged", and AtoBar, which trusted its last write, never put it back.
    func testAutomaticLightIsSentAgainWhenTheBatteryLeavesFullyCharged() async {
        reading.value.isFullyCharged = true
        let controller = await runningController { $0.led = .automatic }
        await check(controller, at: 100)
        controller.startDischarge()
        await controller.check()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(session.sentLights.value.last, "off")
        let before = session.sentLights.value
        journal.clear()
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(lightSteps(), [], "nothing changed")

        reading.value.isFullyCharged = false
        await check(controller, at: 99)
        XCTAssertEqual(lightSteps(), ["magsafe-led off"], "the same colour, but macOS may have changed it")
        XCTAssertEqual(session.sentLights.value, before + ["off"])
        journal.clear()
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(lightSteps(), [])
    }

    func testALightIsSentAgainWhenWhatMacOSDrivesItWithChanges() async {
        // Each change alone, with a colour that stays the same.
        let changes: [(String, (BatteryControllerTests) -> Void)] = [
            ("charging starts", { $0.reading.value.isCharging = true }),
            ("charging stops", { $0.reading.value.isCharging = false }),
            ("fully charged", { $0.reading.value.isFullyCharged = true }),
            ("no longer fully charged", { $0.reading.value.isFullyCharged = false })
        ]
        let controller = await runningController { $0.led = .amber }
        XCTAssertEqual(session.sentLights.value, ["amber"])
        var expected = ["amber"]
        for (name, change) in changes {
            change(self)
            await check(controller)
            expected.append("amber")
            XCTAssertEqual(session.sentLights.value, expected, name)
            for _ in 0..<3 { await check(controller) }
            XCTAssertEqual(session.sentLights.value, expected, "\(name): once, not on every check")
        }
    }

    func testALightIsSentAgainWhenTheCutStartsAndEnds() async {
        let controller = await runningController { $0.led = .green }
        await check(controller, at: 90)
        XCTAssertEqual(session.sentLights.value, ["green"])
        controller.startDischarge()
        await controller.check()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(session.sentLights.value, ["green", "green"], "the cut changes what macOS shows")
        let before = session.sentLights.value
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(session.sentLights.value, before)
        controller.stopActivity()
        await controller.check()
        await check(controller)
        XCTAssertGreaterThan(session.sentLights.value.count, before.count, "the cut ends")
        let after = session.sentLights.value
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(session.sentLights.value, after)
    }

    /// A failed registry read has no percentage and says "not charging", which is no news about the battery.
    func testAutomaticLightKeepsItsColorThroughAnUnreadableBattery() async {
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        XCTAssertEqual(session.sentLights.value, ["amber"])
        reading.value.percent = nil
        reading.value.isCharging = false
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(session.sentLights.value, ["amber"], "not green for one bad read")
        // The next good read is believed again.
        reading.value.percent = 80
        await check(controller)
        XCTAssertEqual(session.sentLights.value, ["amber", "green"])
    }

    /// Control that was off in between has no colour to keep: the first unreadable battery is left to the system.
    func testAutomaticLightForgetsItsColorWhenControlIsTurnedOff() async {
        reading.value.isCharging = true
        let controller = await runningController { $0.led = .automatic }
        XCTAssertEqual(controller.lastRequestedLight, .amber)
        settings.settings.battery.enabled = false
        await check(controller)
        XCTAssertEqual(controller.lastRequestedLight, .system)
        reading.value.percent = nil
        reading.value.isCharging = false
        settings.settings.battery.enabled = true
        journal.clear()
        await check(controller)
        XCTAssertEqual(lightSteps(), [], "no old amber for a reading without a percentage")
        XCTAssertEqual(controller.lastRequestedLight, .system)
    }

    func testRefusedLEDIsNotAskedAgain() async {
        let controller = await runningController()
        session.errors.value = ["magsafe-led": .refused(.failed)]
        controller.setLED(.amber)
        await controller.check()
        for _ in 0..<5 { await check(controller) }
        XCTAssertEqual(journal.count("magsafe-led amber"), 1)
        XCTAssertEqual(controller.state.failure, .lightFailed)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
    }

    func testCutLeftByAKilledHelperIsRestoredOnce() async {
        try? marker.save(BatteryMarker(originalLimit: 100))
        settings.settings.battery.enabled = true
        reading.value.isAdapterCut = true
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(journal.steps, ["capabilities", "restoreHardware", "limit 80"])
        reading.value.isAdapterCut = true
        await check(controller)
        XCTAssertEqual(journal.count("restoreHardware"), 1)
        controller.willSleep()
        controller.didWake()
        await check(controller)
        XCTAssertEqual(journal.count("restoreHardware"), 2)
    }

    /// Only a reading says whether there is one.
    func testUnreadableKeyIsLookedAtAgainForACutLeftBehind() async {
        try? marker.save(BatteryMarker(originalLimit: 100))
        settings.settings.battery.enabled = true
        reading.value.isAdapterCut = nil
        let controller = makeController()
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(journal.count("restoreHardware"), 0)
        reading.value.isAdapterCut = true
        await check(controller)
        XCTAssertEqual(journal.count("restoreHardware"), 1)
    }

    // MARK: A cut that something else ends

    /// What a second copy of AtoBar, Terminal or the firmware does.
    private func clearKey() { reading.value.isAdapterCut = false }

    /// The cut runs, and on the second reading that says otherwise it is over: told once, undone in the helper, and
    /// not begun again, whatever wants it.
    private func assertEndsWithTheKey(
        _ controller: BatteryController, _ place: String, line: UInt = #line
    ) async {
        XCTAssertTrue(controller.state.isAdapterPaused, place, line: line)
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused, place, line: line)
        notices = []
        journal.clear()
        clearKey()
        await check(controller)
        XCTAssertEqual(journal.steps.filter { $0.hasPrefix("discharge") }, [], "\(place): one reading may be wrong", line: line)
        XCTAssertEqual(notices, [], place, line: line)
        await check(controller)
        XCTAssertEqual(journal.steps.filter { $0.hasPrefix("discharge") }, ["discharge-off"], place, line: line)
        XCTAssertEqual(notices, [.cutEndedElsewhere], place, line: line)
        XCTAssertEqual(controller.state.activity, .none, place, line: line)
        XCTAssertFalse(controller.state.isAdapterPaused, place, line: line)
        XCTAssertEqual(controller.state.failure, .cutEndedElsewhere, place, line: line)
        for _ in 0..<5 { await check(controller, after: 400) }
        controller.willSleep()
        now.value += 3_600
        controller.didWake()
        for _ in 0..<3 { await check(controller) }
        XCTAssertEqual(journal.count("discharge-off"), 1, place, line: line)
        XCTAssertEqual(journal.steps.filter { $0.hasPrefix("discharge-on") }, [], place, line: line)
        XCTAssertEqual(notices, [.cutEndedElsewhere], place, line: line)
        XCTAssertEqual(controller.state.failure, .cutEndedElsewhere, place, line: line)
    }

    func testManualDischargeEndsWithTheKey() async {
        let controller = await dischargingController { $0.automaticDischarge = true }
        var pauses: [Bool] = []
        controller.onAdapterPause = { pauses.append($0) }
        await assertEndsWithTheKey(controller, "manual")
        XCTAssertEqual(pauses, [false])
        // The user may try again.
        controller.startDischarge()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertNil(controller.state.failure)
    }

    func testAutomaticDischargeEndsWithTheKey() async {
        let controller = await runningController { $0.automaticDischarge = true }
        await check(controller, at: 90)
        await assertEndsWithTheKey(controller, "automatic")
    }

    func testHeatCutEndsWithTheKey() async {
        let controller = await runningController { $0.disconnectWhenHot = true }
        reading.value.temperatureCelsius = 40
        await check(controller, at: 70)
        await assertEndsWithTheKey(controller, "heat")
        XCTAssertEqual(controller.state.status, .hotCannotPause)
    }

    func testCalibrationEndsWithTheKey() async {
        for percents in [[100], [100, 15, 100]] {
            session = FakeSession(journal)
            let controller = await runningController()
            controller.startCalibration()
            for percent in percents { await check(controller, at: percent) }
            if percents.count > 1 {
                // The hour at 100%.
                await check(controller)
                await check(controller, after: 3_600)
            }
            await assertEndsWithTheKey(controller, "calibration \(percents)")
            controller.stopForQuit()
            try? marker.save(BatteryMarker())
        }
    }

    /// On a Mac with its own keys a pause of step 2 holds the charge at the limit, and the third one ends it.
    func testInterruptedStep2HoldsTheLimitAndEnds() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        controller.startCalibration()
        await check(controller, at: 100)
        XCTAssertTrue(controller.state.isAdapterPaused)
        for round in 1...3 {
            reading.value.isLidClosed = true
            await check(controller, at: 85)
            XCTAssertFalse(controller.state.isAdapterPaused, "round \(round)")
            XCTAssertEqual(journal.steps.last, "charge-inhibit on", "round \(round)")
            XCTAssertEqual(controller.state.status, .calibrating(.dischargeLow, paused: .lidClosed))
            reading.value.isLidClosed = false
            if round < 3 {
                await check(controller)
                XCTAssertTrue(controller.state.isAdapterPaused, "round \(round)")
            }
        }
        reading.value.isLidClosed = true
        await check(controller)
        XCTAssertEqual(notices, [.calibrationInterrupted(.lidClosed)])
        XCTAssertEqual(controller.state.activity, .none)
        XCTAssertFalse(controller.state.isAdapterPaused)
    }

    func testOneFalseReadingAloneDoesNotEndACut() async {
        let controller = await dischargingController()
        for _ in 0..<4 {
            clearKey()
            await check(controller)
            reading.value.isAdapterCut = true
            await check(controller)
        }
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.activity, .discharge)
        XCTAssertEqual(notices, [])
    }

    func testUnreadableKeyNeitherEndsACutNorExcusesOne() async {
        let controller = await dischargingController()
        reading.value.isAdapterCut = nil
        for _ in 0..<10 { await check(controller) }
        XCTAssertTrue(controller.state.isAdapterPaused)
        clearKey()
        await check(controller)
        reading.value.isAdapterCut = nil
        for _ in 0..<3 { await check(controller) }
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(notices, [])
        clearKey()
        await check(controller)
        XCTAssertEqual(notices, [.cutEndedElsewhere])
    }

    /// A new floor sends the cut again, so what was read before it no longer counts.
    func testReadingsFromBeforeTheCutDoNotCount() async {
        let controller = await dischargingController { $0.limit = 85 }
        clearKey()
        controller.setLimit(80)
        await check(controller)
        XCTAssertEqual(journal.count("discharge-on 80"), 1)
        clearKey()
        await check(controller)
        XCTAssertEqual(notices, [])
        await check(controller)
        XCTAssertEqual(notices, [.cutEndedElsewhere])
    }

    /// A lost session left the cut, and `battery-restore` fails. The key turns out to be cleared, by the command in
    /// Terminal perhaps: the card stops saying that the charger is off, and AtoBar tries again at once.
    func testCutLeftBehindThatTheKeyClearsIsOver() async {
        let controller = await dischargingController()
        restoreWorks.value = false
        session.die()
        await settle()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(journal.count("restoreHardware"), 1)
        clearKey()
        await check(controller)
        XCTAssertTrue(controller.state.isAdapterPaused, "one reading may be wrong")
        restoreWorks.value = true
        await check(controller)
        XCTAssertFalse(controller.state.isAdapterPaused)
        XCTAssertEqual(journal.count("restoreHardware"), 2)
        XCTAssertNil(controller.state.failure == .recoveryIncomplete ? controller.state.failure : nil)
        XCTAssertEqual(notices, [.helperStopped(.notConfirmed)])
    }

    /// The user stopped, and the helper cannot say that the adapter is on.
    func testKeyClearedAfterStopIsNobodyElse() async {
        let controller = await dischargingController()
        session.errors.value = ["discharge-off": .refused(.failed)]
        controller.stopActivity()
        clearKey()
        for _ in 0..<4 { await check(controller) }
        XCTAssertEqual(notices, [])
    }

    // MARK: Direct

    func testDirectLimitNeedsTheHelper() async {
        capabilities.value = Self.inhibit
        helper.value = .notInstalled
        let controller = await runningController()
        XCTAssertEqual(controller.state.failure, .limitNotSet)
        XCTAssertEqual(journal.steps, [])
        helper.value = .current
        controller.helperChanged()
        await controller.check()
        XCTAssertEqual(journal.steps, ["charge-inhibit on"])
        XCTAssertNil(controller.state.failure)
        await check(controller, at: 70)
        XCTAssertEqual(journal.steps, ["charge-inhibit on", "charge-inhibit off"])
        // A limit needs the session, also while charging is allowed.
        XCTAssertEqual(journal.count("stop"), 0)
        XCTAssertEqual(journal.count("read limit"), 0)
    }

    func testDirectLimitComesBackAfterALostSession() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        session.die()
        await settle()
        await check(controller)
        XCTAssertEqual(controller.state.failure, .helperStopped)
        await check(controller)
        XCTAssertEqual(journal.count("charge-inhibit on"), 0)
        await check(controller, after: 300)
        XCTAssertEqual(journal.count("charge-inhibit on"), 1)
        XCTAssertEqual(notices, [.helperStopped(.notAffected)])
    }

    /// The limit that history, the chart and the menu bar show is the ceiling in force, not the user's limit.
    func testRecordedLimitIsTheCeilingInForce() async {
        let controller = await runningController()
        XCTAssertEqual(controller.state.ceiling, 80)
        XCTAssertEqual(controller.state.recordedChargeLimit, 80, "a plain hold")

        // Top Up lets the charger go to 100, while the user's limit stays for the slider.
        controller.startTopUp()
        await check(controller)
        XCTAssertEqual(controller.state.activity, .topUp)
        XCTAssertEqual(limiter.limit.value, 100)
        XCTAssertEqual(controller.state.limit, 80)
        XCTAssertNil(controller.state.recordedChargeLimit)
    }

    func testRecordedLimitIsTheHeatCeiling() async {
        let controller = await runningController { $0.limit = 90 }
        XCTAssertEqual(controller.state.recordedChargeLimit, 90)
        reading.value.isCharging = true
        reading.value.temperatureCelsius = 40
        await check(controller, at: 85)
        XCTAssertEqual(limiter.limit.value, 80)
        XCTAssertEqual(controller.state.limit, 90)
        XCTAssertEqual(controller.state.recordedChargeLimit, 80)
    }

    /// Nothing but the session holds the charge, so it stays open although there is no limit.
    func testHeatHoldsTheChargeWithoutALimit() async {
        capabilities.value = Self.inhibit
        let controller = await runningController { $0.limit = 100 }
        reading.value.temperatureCelsius = 41
        for _ in 0..<3 { await check(controller, at: 70) }
        XCTAssertEqual(journal.steps, ["charge-inhibit on"])
        XCTAssertNil(controller.state.failure)
        reading.value.temperatureCelsius = 25
        await check(controller)
        XCTAssertEqual(journal.steps, ["charge-inhibit on", "charge-inhibit off", "stop"])
    }

    /// Nobody heard that the helper died, and the next command finds out.
    func testDirectLimitIsSentAgainAfterAnUnheardLoss() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        session.die(isHeard: false)
        controller.setLED(.green)
        await controller.check()
        XCTAssertEqual(notices, [.helperStopped(.notAffected)])
        XCTAssertEqual(journal.count("open"), 0)
        XCTAssertEqual(journal.steps, ["restoreHardware", "stop"])
        await check(controller, after: 300)
        XCTAssertEqual(journal.steps.last, "charge-inhibit on")
        XCTAssertEqual(controller.state.status, .holding(at: 80))
    }

    // MARK: What is confirmed

    func testRefusedLimitIsNotConfirmed() async {
        let controller = await runningController()
        XCTAssertTrue(controller.state.isLimitConfirmed)
        limiter.writeFails.value = true
        // Otherwise the charge is started with a limit of 100.
        reading.value.isCharging = true
        controller.setLimit(90)
        await check(controller)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        await check(controller)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        limiter.writeFails.value = false
        await check(controller)
        XCTAssertTrue(controller.state.isLimitConfirmed)

        limiter.writeFails.value = true
        controller.startTopUp()
        await check(controller)
        XCTAssertEqual(controller.state.status, .topUp)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        limiter.writeFails.value = false
        await check(controller)
        XCTAssertEqual(controller.state.status, .topUp)
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    func testLimitIsNotConfirmedBeforeTheAnswer() async {
        let controller = await runningController()
        limiter.delay.value = 0.2
        controller.startTopUp()
        let running = Task { await controller.check() }
        await wait(for: { journal.count("limit 100") == 1 })
        // Publishes while the write is under way.
        controller.startTopUp()
        XCTAssertEqual(controller.state.status, .topUp)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        XCTAssertNil(controller.state.failure)
        await running.value
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    func testDirectLimitIsNotConfirmedBeforeTheAnswer() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        session.delay.value = 0.2
        controller.startTopUp()
        let running = Task { await controller.check() }
        await wait(for: { journal.count("charge-inhibit off") == 1 })
        controller.startTopUp()
        XCTAssertFalse(controller.state.isLimitConfirmed)
        await running.value
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    func testRefusedDirectLimitIsNotConfirmed() async {
        let cap = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [], hardware: BatteryHardware(canCapCharge: true)
        )
        for (hardware, command) in [(Self.inhibit, "charge-inhibit"), (cap, "charge-cap")] {
            capabilities.value = hardware
            session.errors.value = [command: .refused(.failed)]
            let controller = await runningController()
            XCTAssertFalse(controller.state.isLimitConfirmed, command)
            session.errors.value = [:]
            await check(controller)
            XCTAssertTrue(controller.state.isLimitConfirmed, command)
            await controller.prepareForQuit()
            controller.stopForQuit()
        }
    }

    /// Nothing stops the charge until the next session, whatever the battery shows meanwhile.
    func testDirectLimitIsNotConfirmedAfterALostSession() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        XCTAssertTrue(controller.state.isLimitConfirmed)
        session.die()
        await settle()
        for percent in [70, 82] {
            await check(controller, at: percent)
            XCTAssertNotEqual(controller.state.failure, .limitNotSet)
            XCTAssertFalse(controller.state.isLimitConfirmed)
        }
        await check(controller, after: 300)
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    func testDirectLimitIsNotConfirmedWhileTheHelperIsBusy() async {
        capabilities.value = Self.inhibit
        session.errors.value = ["open": .busy]
        let controller = await runningController()
        XCTAssertEqual(controller.state.failure, .helperBusy)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        // Charging is what the plan wants here, but nothing would stop it at the limit.
        await check(controller, at: 70)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(controller.state.status, .topUp)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        session.errors.value = [:]
        await check(controller, after: 60)
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    func testDirectLimitIsNotConfirmedWithoutTheHelper() async {
        capabilities.value = Self.inhibit
        helper.value = .notInstalled
        let controller = await runningController()
        XCTAssertFalse(controller.state.isLimitConfirmed)
        helper.value = .current
        controller.helperChanged()
        await controller.check()
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    func testLimitSkippedForTheMarkerIsNotConfirmed() async throws {
        let controller = await runningController()
        try lockMarker()
        controller.startTopUp()
        await controller.check()
        XCTAssertEqual(controller.state.status, .topUp)
        XCTAssertEqual(limiter.limit.value, 80)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        unlockMarker()
        await check(controller)
        XCTAssertEqual(limiter.limit.value, 100)
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    func testNothingToHoldIsConfirmedOnADirectMac() async {
        capabilities.value = Self.inhibit
        helper.value = .notInstalled
        let controller = await runningController { $0.limit = 100 }
        XCTAssertTrue(controller.state.isLimitConfirmed)
        XCTAssertEqual(journal.count("open"), 0)
        // Heat needs the charge stopped, at any limit.
        reading.value.temperatureCelsius = 41
        for _ in 0..<3 { await check(controller, at: 70) }
        XCTAssertFalse(controller.state.isLimitConfirmed)
        helper.value = .current
        controller.helperChanged()
        await check(controller)
        XCTAssertEqual(journal.steps, ["charge-inhibit on"])
        XCTAssertTrue(controller.state.isLimitConfirmed)
        reading.value.temperatureCelsius = 25
        await check(controller)
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    /// Another limit was set in System Settings, and AtoBar leaves it alone until it has taken it over.
    func testForeignLimitIsNotConfirmedUntilItIsAdopted() async throws {
        let controller = await runningController()
        limiter.limit.value = 90
        await check(controller)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        try lockMarker()
        await check(controller)
        XCTAssertEqual(controller.state.limit, 80)
        XCTAssertFalse(controller.state.isLimitConfirmed)
        unlockMarker()
        await check(controller)
        await check(controller)
        XCTAssertEqual(controller.state.limit, 90)
        XCTAssertTrue(controller.state.isLimitConfirmed)
    }

    /// Control counts as on before the battery was read, and the card must be able to tell.
    func testReadingIsKnownOnlyOnceItWasPlanned() async {
        let controller = makeController()
        let early = Box<BatteryControlState?>(nil)
        let journal = self.journal!
        journal.observer = { item in
            // The first one is for the limit to restore, the second one is part of the first reading.
            guard item == "read limit", journal.count(item) == 2 else { return }
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    controller.stopActivity()
                    early.value = controller.state
                }
            }
        }
        controller.setEnabled(true)
        await controller.check()
        journal.observer = nil
        XCTAssertEqual(early.value?.availability, .on)
        XCTAssertEqual(early.value?.hasReading, false)
        XCTAssertEqual(early.value?.isLimitConfirmed, false)
        XCTAssertTrue(controller.state.hasReading)

        // A reading without a percentage is one as well.
        reading.value.percent = nil
        await check(controller)
        XCTAssertNil(controller.state.percent)
        XCTAssertTrue(controller.state.hasReading)

        controller.setEnabled(false)
        await controller.check()
        XCTAssertFalse(controller.state.hasReading)
        XCTAssertFalse(controller.state.isLimitConfirmed)
    }

    // MARK: Sleep

    func testSleepDuringTopUpRestoresTheLimit() async {
        let controller = await runningController()
        controller.startTopUp()
        await controller.check()
        journal.clear()
        controller.willSleep()
        XCTAssertEqual(journal.steps, ["limit 80"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        await check(controller)
        XCTAssertEqual(journal.steps, ["limit 80"])
        controller.didWake()
        await check(controller)
        XCTAssertEqual(journal.steps.last, "limit 100")
        XCTAssertEqual(controller.state.activity, .topUp)
    }

    /// The write of 100 is under way when the Mac goes to sleep, and the main thread stays blocked until the
    /// user's limit is back.
    func testSleepDuringALateAnswerStillRestoresTheLimit() async {
        let controller = await runningController()
        limiter.delay.value = 0.15
        controller.startTopUp()
        let running = Task { await controller.check() }
        await wait { self.journal.count("limit 100") == 1 }
        XCTAssertEqual(limiter.limit.value, 80)
        controller.willSleep()
        XCTAssertEqual(limiter.limit.value, 80)
        XCTAssertEqual(journal.steps, ["limit 100", "limit 80"])
        XCTAssertEqual(journal.overlap, 1)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        await running.value
        XCTAssertEqual(journal.steps, ["limit 100", "limit 80"])
    }

    func testCheckInterruptedBySleepSendsNothingMore() async {
        let controller = await runningController()
        limiter.delay.value = 0.15
        controller.startTopUp()
        controller.setLED(.green)
        let running = Task { await controller.check() }
        await wait { self.journal.count("limit 100") == 1 }
        controller.willSleep()
        await running.value
        XCTAssertEqual(journal.steps, ["limit 100", "limit 80"])
        XCTAssertNil(controller.state.failure)
    }

    func testSleepTriesALimitThatCouldNotBeSetAgain() async {
        let controller = await runningController()
        reading.value.isCharging = true
        limiter.writeFails.value = true
        controller.setLimit(90)
        await controller.check()
        XCTAssertEqual(controller.state.failure, .limitNotSet)
        limiter.writeFails.value = false
        controller.willSleep()
        XCTAssertEqual(limiter.limit.value, 90)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
    }

    func testSleepWaitsAtMostThreeSeconds() async {
        XCTAssertEqual(BatteryController.Timing().undoLimit, 3)
        let controller = await runningController(undoLimit: 0.2)
        controller.startTopUp()
        await controller.check()
        limiter.delay.value = 0.6
        let began = Date()
        controller.willSleep()
        let waited = Date().timeIntervalSince(began)
        XCTAssertGreaterThan(waited, 0.15)
        XCTAssertLessThan(waited, 0.5)
        // Not undone yet, and the marker still says so.
        XCTAssertEqual(marker.load()?.limitToRestore, 80)
        await wait { self.marker.load()?.limitToRestore == nil }
        XCTAssertEqual(limiter.limit.value, 80)
    }

    func testNothingIsSentBetweenSleepAndWake() async {
        let controller = await runningController()
        await check(controller, at: 90)
        controller.willSleep()
        journal.clear()
        controller.startDischarge()
        controller.setLED(.green)
        controller.helperChanged()
        await check(controller)
        XCTAssertEqual(journal.steps, [])
        controller.didWake()
        await check(controller)
        XCTAssertEqual(journal.steps, ["capabilities", "magsafe-led green", "discharge-on 80"])
    }

    func testWakeResumesTheDischarge() async {
        let controller = await dischargingController()
        controller.willSleep()
        XCTAssertEqual(journal.steps, ["discharge-off"])
        XCTAssertFalse(controller.state.isAdapterPaused)
        session.say(.sleep)
        await settle()
        controller.didWake()
        await check(controller)
        XCTAssertEqual(journal.steps, ["discharge-off", "capabilities", "discharge-on 80"])
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertEqual(controller.state.activity, .discharge)
    }

    func testHold80IsReleasedAfterWake() async {
        capabilities.value = Self.inhibit
        let controller = await runningController { $0.hold80AfterQuit = true }
        reading.value.percent = 60
        await check(controller)
        journal.clear()
        controller.willSleep()
        // Below the limit charging goes on, and the Mac itself stops it at 80%.
        XCTAssertEqual(journal.steps, ["hardware-80 on"])
        controller.didWake()
        await check(controller)
        XCTAssertEqual(journal.steps, ["hardware-80 on", "capabilities", "hardware-80 off"])
        await check(controller)
        XCTAssertEqual(journal.count("hardware-80 off"), 1)
    }

    /// Nobody stops the charge at the limit during sleep, except the 80% hold.
    func testDirectSleepStopsChargingUnlessTheMacHoldsAt80() async {
        capabilities.value = Self.inhibit
        for (limit, holds, isRefused, steps) in [
            (90, false, false, ["charge-inhibit on"]),
            (60, true, false, ["charge-inhibit on"]),
            (90, true, true, ["hardware-80 on", "charge-inhibit on"]),
            (90, true, false, ["hardware-80 on"])
        ] {
            session = FakeSession(journal)
            let controller = await runningController {
                $0.limit = limit
                $0.hold80AfterQuit = holds
            }
            await check(controller, at: 50)
            session.errors.value = isRefused ? ["hardware-80": .refused(.failed)] : [:]
            journal.clear()
            controller.willSleep()
            XCTAssertEqual(journal.steps, steps, "\(limit) \(holds) \(isRefused)")
            controller.stopForQuit()
            reading.value.percent = 80
        }
    }

    func testHoldThatCannotBeReleasedIsMarkedOnceTheOptionIsOff() async {
        capabilities.value = Self.inhibit
        helper.value = .notInstalled
        let controller = await runningController { $0.hold80AfterQuit = true }
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        settings.settings.battery.hold80AfterQuit = false
        await check(controller)
        XCTAssertEqual(marker.load(), BatteryMarker(sessionOpen: true, originalLimit: 100))
        controller.stopForQuit()

        helper.value = .current
        session = FakeSession(journal)
        journal.clear()
        let next = makeController()
        await next.check()
        XCTAssertEqual(journal.count("restoreHardware"), 1)
        XCTAssertEqual(journal.count("hardware-80 off"), 0)
    }

    func testRefusedReleaseOfTheHoldIsMarkedAndNotRepeatedAllTheTime() async {
        capabilities.value = Self.inhibit
        session.errors.value = ["hardware-80": .refused(.failed)]
        let controller = await runningController {
            $0.limit = 100
            $0.hold80AfterQuit = true
        }
        settings.settings.battery.hold80AfterQuit = false
        await check(controller)
        XCTAssertEqual(journal.steps, ["hardware-80 off", "stop"])
        XCTAssertEqual(marker.load(), BatteryMarker(sessionOpen: true, originalLimit: 100))
        journal.clear()
        for _ in 0..<5 { await check(controller) }
        XCTAssertEqual(journal.count("open"), 0)
        XCTAssertEqual(journal.steps, [])
        session.errors.value = [:]
        await check(controller, after: 250)
        XCTAssertEqual(journal.steps, ["hardware-80 off", "stop"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
    }

    func testHoldFromTheLastRunIsReleasedWhateverChangesBeforeTheFirstCheck() async throws {
        capabilities.value = Self.inhibit
        let changes: [(BatteryController) -> Void] = [
            { $0.setEnabled(false) },
            { [settings] _ in settings!.settings.battery = BatteryPreferences() },
            { [settings] _ in settings!.settings.battery.hold80AfterQuit = false }
        ]
        for change in changes {
            for isHelperThere in [true, false] {
                session = FakeSession(journal)
                try marker.save(BatteryMarker())
                helper.value = isHelperThere ? .current : .notInstalled
                settings.settings.battery.enabled = true
                settings.settings.battery.hold80AfterQuit = true
                let controller = makeController()
                change(controller)
                journal.clear()
                await controller.check()
                XCTAssertEqual(journal.count("hardware-80 off"), isHelperThere ? 1 : 0)
                if !isHelperThere { XCTAssertEqual(marker.load()?.sessionOpen, true) }
                controller.stopForQuit()
            }
        }
    }

    func testHoldSwitchedOffRightBeforeQuitIsMarked() async {
        capabilities.value = Self.inhibit
        helper.value = .notInstalled
        let controller = await runningController { $0.hold80AfterQuit = true }
        settings.settings.battery.hold80AfterQuit = false
        await controller.prepareForQuit()
        controller.stopForQuit()
        XCTAssertEqual(marker.load(), BatteryMarker(sessionOpen: true, originalLimit: 100))
    }

    func testDirectSleepHoldsAtTheLimit() async {
        capabilities.value = Self.inhibit
        let controller = await runningController()
        controller.startTopUp()
        await check(controller, at: 85)
        XCTAssertEqual(journal.steps, ["charge-inhibit off"])
        controller.willSleep()
        XCTAssertEqual(journal.steps, ["charge-inhibit off", "charge-inhibit on"])
    }

    /// The hold sits above the user's limit. Sleeping must not write the lower one, which macOS would drain to.
    func testSleepKeepsTheRunOnChargerLimit() async {
        reading.value.percent = 83
        let controller = await runningController { $0.runOnCharger = true; $0.limit = 80 }
        XCTAssertEqual(controller.memory.chargerHold, 85)
        XCTAssertEqual(limiter.limit.value, 85)
        controller.willSleep()
        XCTAssertFalse(journal.steps.contains("limit 80"))
        XCTAssertEqual(limiter.limit.value, 85)
        XCTAssertEqual(marker.load()?.limitToRestore, 80, "the hold is still marked as temporary")
    }

    func testQuitHandsTheUsersLimitBackFromTheRunOnChargerHold() async {
        reading.value.percent = 83
        let controller = await runningController { $0.runOnCharger = true; $0.limit = 80 }
        XCTAssertEqual(limiter.limit.value, 85)
        await controller.prepareForQuit()
        XCTAssertEqual(journal.steps.first, "limit 80")
    }

    func testHold80IsReleasedAtLaunchAndSetOnQuit() async {
        capabilities.value = Self.inhibit
        try? marker.save(BatteryMarker())
        settings.settings.battery.enabled = true
        settings.settings.battery.hold80AfterQuit = true
        let controller = makeController()
        await controller.check()
        XCTAssertEqual(journal.steps, ["capabilities", "charge-inhibit on", "hardware-80 off"])
        journal.clear()
        await controller.prepareForQuit()
        XCTAssertEqual(journal.steps, ["hardware-80 on", "stop"])
        XCTAssertNil(marker.load())
    }

    // MARK: Quit

    func testQuitRestoresAndStartsNothingMore() async {
        let controller = await runningController { $0.automaticDischarge = true }
        XCTAssertFalse(controller.needsTimeToQuit)
        await check(controller, at: 90)
        controller.startCalibration()
        await controller.check()
        await check(controller, at: 100)
        XCTAssertEqual(limiter.limit.value, 100)
        XCTAssertTrue(controller.state.isAdapterPaused)
        XCTAssertTrue(controller.needsTimeToQuit)
        journal.clear()
        await controller.prepareForQuit()
        XCTAssertEqual(journal.steps, ["limit 80", "discharge-off", "stop"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        XCTAssertFalse(controller.needsTimeToQuit)
        XCTAssertFalse(controller.state.isAdapterPaused)
        controller.stopForQuit()
        controller.startTopUp()
        controller.setEnabled(false)
        controller.didWake()
        controller.helperChanged()
        await controller.check()
        XCTAssertEqual(journal.steps, ["limit 80", "discharge-off", "stop", "stopForQuit"])
    }

    func testQuitWaitsAtMostItsTime() async {
        let controller = await runningController(undoLimit: 0.1)
        controller.startTopUp()
        await controller.check()
        limiter.delay.value = 0.5
        let began = Date()
        await controller.prepareForQuit()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.4)
        XCTAssertEqual(marker.load()?.limitToRestore, 80)
    }

    func testQuitWithoutTimeLeavesTheMarkerOnlyForWhatIsLeft() async {
        let controller = await dischargingController()
        controller.stopForQuit()
        XCTAssertEqual(journal.steps, ["stopForQuit"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))

        session.stopRestores.value = false
        let other = await dischargingController()
        other.stopForQuit()
        XCTAssertEqual(marker.load(), BatteryMarker(sessionOpen: true, originalLimit: 100))
    }

    func testHelperLostRightBeforeSleepIsRestored() async {
        let controller = await controllerWithAnUnheardLoss()
        controller.willSleep()
        assertRestoredWithoutANewSession()
    }

    func testHelperLostRightAfterAnEventIsRestoredBeforeSleep() async {
        let controller = await dischargingController()
        reading.value.isAdapterCut = true
        session.say(.floor)
        session.die()
        usleep(100_000)
        controller.willSleep()
        assertRestoredWithoutANewSession()
    }

    /// Nobody heard of it at all.
    func testHelperKilledDuringTheLimitWriteAtQuitIsRestored() async {
        let controller = await dischargingController()
        reading.value.isAdapterCut = true
        let session = self.session!
        journal.observer = { if $0 == "limit 100" { session.die(isHeard: false) } }
        controller.setEnabled(false)
        await controller.prepareForQuit()
        controller.stopForQuit()
        XCTAssertEqual(journal.steps, ["limit 100", "restoreHardware", "stopForQuit"])
        XCTAssertEqual(journal.count("open"), 0)
        XCTAssertEqual(reading.value.isAdapterCut, false)
        XCTAssertNil(marker.load())
    }

    /// The helper puts the adapter back by itself. Nothing else puts the limit back.
    func testLimitComesBeforeTheAdapterAtSleepAndQuit() async {
        let controller = await dischargingController()
        controller.setEnabled(false)
        await controller.prepareForQuit()
        XCTAssertEqual(journal.steps, ["limit 100", "discharge-off", "stop"])
    }

    func testHelperLostRightBeforeQuitIsRestored() async {
        let controller = await controllerWithAnUnheardLoss()
        await controller.prepareForQuit()
        assertRestoredWithoutANewSession()
    }

    /// The helper is gone, but the main actor has been too busy to hear of it.
    private func controllerWithAnUnheardLoss() async -> BatteryController {
        let controller = await dischargingController()
        reading.value.isAdapterCut = true
        session.die()
        usleep(100_000)
        return controller
    }

    /// A new helper would end cleanly without knowing about the cut.
    private func assertRestoredWithoutANewSession(line: UInt = #line) {
        XCTAssertEqual(journal.count("restoreHardware"), 1, line: line)
        XCTAssertEqual(journal.count("open"), 0, line: line)
        XCTAssertEqual(journal.count("discharge-off"), 0, line: line)
        XCTAssertEqual(reading.value.isAdapterCut, false, line: line)
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100), line: line)
    }

    func testQuitTriesOnceMoreWhatASessionLeft() async {
        let controller = await dischargingController()
        restoreWorks.value = false
        session.die()
        await settle()
        await check(controller)
        XCTAssertTrue(controller.needsTimeToQuit)
        restoreWorks.value = true
        journal.clear()
        await controller.prepareForQuit()
        XCTAssertEqual(journal.steps, ["restoreHardware"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
    }

    func testQuitRightAfterDisableStillRestoresTheOriginal() async {
        let controller = await runningController()
        controller.setEnabled(false)
        XCTAssertTrue(controller.needsTimeToQuit)
        await controller.prepareForQuit()
        XCTAssertEqual(limiter.limit.value, 100)
        XCTAssertNil(marker.load())
    }

    func testHelperRemovalLeavesNothingBehind() async {
        let controller = await dischargingController { $0.led = .green }
        await controller.prepareForHelperRemoval()
        XCTAssertEqual(journal.steps, ["discharge-off", "magsafe-led system", "stop"])
        XCTAssertEqual(marker.load(), BatteryMarker(originalLimit: 100))
        // Nothing is sent until the caller says how it went.
        await check(controller)
        XCTAssertEqual(journal.count("stop"), 1)
        XCTAssertEqual(journal.count("magsafe-led green"), 0)
        helper.value = .notInstalled
        controller.helperChanged()
        await check(controller)
        XCTAssertEqual(controller.state.helper, .notInstalled)
        XCTAssertEqual(journal.count("magsafe-led green"), 0)
    }

    /// The password prompt was cancelled and nobody said so.
    func testRemovalThatNeverHappenedEnds() async {
        let controller = await runningController { $0.led = .green }
        await controller.prepareForHelperRemoval()
        journal.clear()
        await check(controller, after: 290)
        XCTAssertEqual(journal.steps, [])
        await check(controller)
        XCTAssertEqual(journal.steps, ["magsafe-led green"])
    }
}
