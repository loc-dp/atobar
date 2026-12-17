import Combine
import Foundation
import XCTest
import SettingsKit
@testable import RulesKit
@testable import AtoCore

final class SnapshotBox { var items: [TelemetrySnapshot] = [] }

final class FakeIOReport: IOReportSampling, @unchecked Sendable {
    static let reading = IOReportReading(
        eClusterMHz: 1500, pClusterMHz: 4000, gpuMHz: 400, gpuWatts: 0.5,
        energy: EnergyRails(cpu: 2.5, neuralEngine: nil, memory: 0.7)
    )

    private let lock = NSLock()
    private var samples = 0
    private var resets = 0
    private var available = true

    var sampleCalls: Int { lock.lock(); defer { lock.unlock() }; return samples }
    var resetCalls: Int { lock.lock(); defer { lock.unlock() }; return resets }

    /// When false, `sample()` returns nil like a priming call.
    var returnsReading: Bool {
        get { lock.lock(); defer { lock.unlock() }; return available }
        set { lock.lock(); defer { lock.unlock() }; available = newValue }
    }

    func sample() -> IOReportReading? {
        lock.lock(); defer { lock.unlock() }
        samples += 1
        return available ? Self.reading : nil
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        resets += 1
    }
}

/// Drives a real coordinator with only the CPU module enabled and a 0.5 s interval.
@MainActor
final class TelemetryCoordinatorModeTests: XCTestCase {
    private var tempDir: URL!
    private var settingsStore: SettingsStore!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeCoordinator(
        enabled: Set<ModuleID> = [.cpu],
        smartReader: SMARTReading = FakeSMARTReader(),
        ioReport: IOReportSampling = FakeIOReport(),
        keepHistory: Bool = false,
        historyStore: HistoryStoring? = nil,
        historyExtraInterval: TimeInterval? = nil,
        batteryReader: ((Bool) -> BatterySample)? = nil
    ) -> TelemetryCoordinator {
        let store = SettingsStore(fileURL: tempDir.appendingPathComponent("config.json"))
        for i in store.settings.modules.indices {
            store.settings.modules[i].enabled = enabled.contains(store.settings.modules[i].id)
        }
        store.settings.theme.combinedMode = false
        store.settings.rules = []
        store.settings.sampleIntervalSeconds = 0.5
        // Off keeps these tests on the user's own modules; the history tick has its own test.
        store.settings.history.keepHistory = keepHistory
        settingsStore = store
        let coord = TelemetryCoordinator(
            settingsStore: store, smartReader: smartReader, ioReport: ioReport, historyStore: historyStore,
            batteryReader: batteryReader
        )
        if let historyExtraInterval { coord.historyExtraInterval = historyExtraInterval }
        return coord
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testProcessSearchRunsOnlyWhileAQueryIsSetAndIsClearedWithTheFocus() async throws {
        let coord = makeCoordinator()
        defer { coord.stop() }
        coord.start()
        coord.focusedModule = .cpu
        try await waitUntil(timeout: 5) { coord.snapshot.cpu.topProcesses.count > 0 }
        XCTAssertNil(coord.snapshot.processSearch, "no query, no search")

        // The test process itself is always sampled; match it by PID.
        coord.processSearchQuery = String(getpid())
        try await waitUntil(timeout: 5) { coord.snapshot.processSearch != nil }
        let result = try XCTUnwrap(coord.snapshot.processSearch)
        XCTAssertEqual(result.query, String(getpid()))
        XCTAssertTrue(result.cpu.contains { $0.primaryPID == getpid() })

        coord.processSearchQuery = ""
        try await waitUntil(timeout: 5) { coord.snapshot.processSearch == nil }
        XCTAssertNil(coord.snapshot.processSearch, "clearing the query drops the matches")

        coord.processSearchQuery = String(getpid())
        coord.focusedModule = .memory
        XCTAssertEqual(coord.processSearchQuery, "", "a search belongs to the popover that set it")
    }

    func testQueryTickPublishesMatchesButAddsNoChartPoint() async throws {
        let coord = makeCoordinator()
        defer { coord.stop() }
        // Only the start and focus ticks run during the test; the regular one is 60 s away.
        settingsStore.settings.sampleIntervalSeconds = 60
        coord.start()
        coord.focusedModule = .cpu
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let points = coord.cpuHistory.count
        XCTAssertGreaterThan(points, 0)

        coord.processSearchQuery = String(getpid())
        try await waitUntil(timeout: 5) { coord.snapshot.processSearch != nil }
        XCTAssertNotNil(coord.snapshot.processSearch, "the extra tick published the matches")
        XCTAssertEqual(coord.cpuHistory.count, points, "an extra tick must not add an irregular chart point")
    }

    func testTimerLeewayIsTenPercentOfTheIntervalWithAFiftyMillisecondFloor() {
        func nanos(_ i: TimeInterval) -> Int? { TelemetryCoordinator.timerLeeway(forInterval: i).nanoseconds }
        XCTAssertEqual(nanos(0.5), 50_000_000)
        XCTAssertEqual(nanos(1), 100_000_000)
        XCTAssertEqual(nanos(5), 500_000_000)
        XCTAssertEqual(nanos(0.1), 50_000_000)
    }

    func testHistoryGrowsInPlaceAndEachPublishNotifiesObservers() async throws {
        let coord = makeCoordinator()
        defer { coord.stop() }
        var notifications = 0
        let token = coord.objectWillChange.sink { notifications += 1 }
        defer { token.cancel() }
        coord.start()
        try await waitUntil { coord.cpuHistory.count >= 2 }
        XCTAssertGreaterThanOrEqual(coord.cpuHistory.count, 2)
        XCTAssertNotNil(coord.history.cpu.latest)
        XCTAssertEqual(coord.history.cpu.values(.minute).count, coord.cpuHistory.count)
        XCTAssertGreaterThanOrEqual(notifications, 2)
    }

    func testPublishedSensorsCarryTheKeyCountWhileTheSampleIsReduced() async throws {
        let coord = makeCoordinator(enabled: [.sensors])
        defer { coord.stop() }
        coord.start()
        try await waitUntil { coord.snapshot.freshModules?.contains(.sensors) == true }
        let sensors = coord.snapshot.sensors
        try XCTSkipIf((sensors.temperatureSensorCount ?? 0) == 0, "this machine has no readable SMC temperature keys")
        XCTAssertFalse(sensors.sensors.contains { $0.kind == .temperature && !$0.isSimple }, "no popover is open: no per-key rows")
        XCTAssertGreaterThan(sensors.temperatureSensorCount ?? 0, 2)
    }

    func testModeChangeNotifiesOnlyWhenTheModeChanges() {
        let coord = makeCoordinator()
        var changes: [String] = []
        coord.onSamplingModeChange = { changes.append("\($0)->\($1)") }

        coord.setCondition(.sessionLocked, active: true)
        coord.setCondition(.screensAsleep, active: true)    // still reduced
        coord.setCondition(.systemSleeping, active: true)
        coord.setCondition(.systemSleeping, active: false)  // wake while locked
        coord.setCondition(.screensAsleep, active: false)   // still reduced
        coord.setCondition(.sessionLocked, active: false)

        XCTAssertEqual(changes, ["normal->reduced", "reduced->stopped", "stopped->reduced", "reduced->normal"])
        XCTAssertEqual(coord.samplingMode, .normal)
    }

    func testReducedCarriesForwardWithoutHistoryAndUnlockPrimesFirst() async throws {
        let coord = makeCoordinator()
        defer { coord.stop() }
        coord.ruleModules = []
        coord.setCondition(.sessionLocked, active: true)
        coord.start()

        // Reduced, no rule modules: a snapshot is published with nothing fresh, no history.
        try await waitUntil { coord.snapshot.freshModules == [] }
        XCTAssertEqual(coord.snapshot.freshModules, [])
        XCTAssertEqual(coord.cpuHistory.count, 0)
        XCTAssertNil(coord.history.cpu.latest)

        // Unlock: the immediate tick only primes; the next one (0.5 s later) publishes.
        let unlocked = Date()
        coord.setCondition(.sessionLocked, active: false)
        try await waitUntil { coord.snapshot.freshModules == [.cpu] }
        XCTAssertEqual(coord.snapshot.freshModules, [.cpu], "normal mode also reports what it sampled")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(unlocked), 0.4, "the priming sample was published")
        XCTAssertEqual(coord.cpuHistory.count, 1)
        XCTAssertFalse(coord.snapshot.cpu.cores.isEmpty, "the published sample has CPU deltas from the primed baseline")
    }

    // MARK: - Adapter paused by AtoBar

    /// The battery the coordinator reads in these tests: whatever `sample` holds, and, once armed, one
    /// read that waits for `release()`.
    private final class FakeBattery: @unchecked Sendable {
        private let lock = NSLock()
        private var current = BatterySample()
        private var gate: DispatchSemaphore?
        private var waiting = 0

        init(pluggedIn: Bool) { set(pluggedIn: pluggedIn) }

        func set(pluggedIn: Bool) {
            lock.lock(); defer { lock.unlock() }
            current.hasBattery = true
            current.chargePercent = 80
            current.isPluggedIn = pluggedIn
            current.state = pluggedIn ? .charging : .draining
        }

        func arm() -> DispatchSemaphore {
            lock.lock(); defer { lock.unlock() }
            let semaphore = DispatchSemaphore(value: 0)
            gate = semaphore
            return semaphore
        }

        var waitingReads: Int { lock.lock(); defer { lock.unlock() }; return waiting }

        func read() -> BatterySample {
            lock.lock()
            let sample = current
            let semaphore = gate
            gate = nil
            if semaphore != nil { waiting += 1 }
            lock.unlock()
            _ = semaphore?.wait(timeout: .now() + 5)
            return sample
        }
    }

    private final class FakeClock {
        var now = Date(timeIntervalSince1970: 5000)
    }

    /// Feeds every published snapshot to a real rule evaluator watching the power source.
    @MainActor
    private final class PowerWatch {
        private let evaluator = RuleEvaluator()
        private let rule = RuleDefinition(
            name: "Power source", enabled: true, metric: .powerSourceChanged, op: .changed,
            threshold: 0, durationSeconds: 0, cooldownSeconds: 0
        )
        private var token: AnyCancellable?
        private(set) var snapshots: [TelemetrySnapshot] = []
        private(set) var alerts = 0

        init(_ coord: TelemetryCoordinator) {
            token = coord.$snapshot.dropFirst().sink { [unowned self] snap in
                snapshots.append(snap)
                let time = Date(timeIntervalSince1970: 1000 + Double(snapshots.count))
                alerts += evaluator.evaluate(rules: [rule], snapshot: snap, now: time).count
            }
        }

        /// Snapshots from `index` on that show the battery as running without outside power.
        func onBattery(from index: Int) -> Int {
            snapshots.dropFirst(index).filter { $0.battery.hasBattery && !$0.battery.hasExternalPower }.count
        }
    }

    /// Waits until `count` more power snapshots arrived after now, so the last one was sampled after
    /// whatever the test just changed.
    private func settle(_ watch: PowerWatch, _ count: Int = 3) async throws {
        let target = watch.snapshots.count + count
        try await waitUntil(timeout: 8) { watch.snapshots.count >= target }
        XCTAssertGreaterThanOrEqual(watch.snapshots.count, target)
    }

    private struct PowerRig {
        let coord: TelemetryCoordinator
        let battery: FakeBattery
        let clock: FakeClock
        let watch: PowerWatch
    }

    /// A running coordinator, in normal or reduced sampling, whose battery starts plugged in.
    private func makePowerRig(reduced: Bool) async throws -> PowerRig {
        let battery = FakeBattery(pluggedIn: true)
        let clock = FakeClock()
        let coord = makeCoordinator(enabled: reduced ? [.cpu] : [.cpu, .power], batteryReader: { _ in battery.read() })
        coord.clock = { clock.now }
        if reduced {
            coord.ruleModules = [.power]
            coord.reducedInterval = 0.05
            coord.setCondition(.sessionLocked, active: true)
        }
        let watch = PowerWatch(coord)
        coord.start()
        try await settle(watch)
        XCTAssertEqual(watch.alerts, 0)
        XCTAssertEqual(watch.snapshots.last?.freshModules?.contains(.power), true)
        return PowerRig(coord: coord, battery: battery, clock: clock, watch: watch)
    }

    /// The cut itself: the Mac now runs on the battery with the cable in, and AtoBar says why.
    private func pause(_ rig: PowerRig) async throws {
        rig.battery.set(pluggedIn: false)
        rig.coord.adapterPausedByAtoBar = true
        try await settle(rig.watch)
        let last = try XCTUnwrap(rig.watch.snapshots.last)
        XCTAssertTrue(last.battery.adapterPausedByAtoBar)
        XCTAssertFalse(last.battery.isPluggedIn)
        XCTAssertEqual(rig.watch.alerts, 0)
    }

    func testChargeLimitReachesEverySample() async throws {
        let rig = try await makePowerRig(reduced: false)
        defer { rig.coord.stop() }
        XCTAssertNil(try XCTUnwrap(rig.watch.snapshots.last).battery.chargeLimit)

        rig.coord.chargeLimit = 80
        try await settle(rig.watch)
        XCTAssertEqual(try XCTUnwrap(rig.watch.snapshots.last).battery.chargeLimit, 80)

        rig.coord.chargeLimit = nil
        try await settle(rig.watch)
        XCTAssertNil(try XCTUnwrap(rig.watch.snapshots.last).battery.chargeLimit)
    }

    private func checkResumeIsNoUnplug(reduced: Bool) async throws {
        let rig = try await makePowerRig(reduced: reduced)
        defer { rig.coord.stop() }
        let start = rig.watch.snapshots.count
        try await pause(rig)

        // Resumed: macOS still says battery power for a few samples.
        rig.coord.adapterPausedByAtoBar = false
        try await settle(rig.watch)
        XCTAssertTrue(try XCTUnwrap(rig.watch.snapshots.last).battery.adapterPausedByAtoBar, "kept until a sample shows the cable")
        // Then the adapter is back.
        rig.battery.set(pluggedIn: true)
        try await settle(rig.watch)
        let last = try XCTUnwrap(rig.watch.snapshots.last)
        XCTAssertTrue(last.battery.isPluggedIn)
        XCTAssertFalse(last.battery.adapterPausedByAtoBar, "the cable settles it")

        XCTAssertEqual(rig.watch.alerts, 0, "pause and resume is not a change of power source")
        XCTAssertEqual(rig.watch.onBattery(from: start), 0, "no sample showed battery power")
    }

    private func checkNoCableAfterTheWaitIsAnUnplug(reduced: Bool) async throws {
        let rig = try await makePowerRig(reduced: reduced)
        defer { rig.coord.stop() }
        try await pause(rig)

        rig.coord.adapterPausedByAtoBar = false
        rig.clock.now.addTimeInterval(4.9)
        try await settle(rig.watch)
        XCTAssertTrue(try XCTUnwrap(rig.watch.snapshots.last).battery.adapterPausedByAtoBar)
        XCTAssertEqual(rig.watch.alerts, 0)

        // Five seconds after the clear and still no cable: the owner pulled it.
        rig.clock.now.addTimeInterval(0.2)
        try await settle(rig.watch)
        let last = try XCTUnwrap(rig.watch.snapshots.last)
        XCTAssertFalse(last.battery.adapterPausedByAtoBar)
        XCTAssertFalse(last.battery.hasExternalPower)
        XCTAssertEqual(rig.watch.alerts, 1)
        try await settle(rig.watch)
        XCTAssertEqual(rig.watch.alerts, 1, "exactly one alert")
    }

    func testResumingTheAdapterIsNoUnplugInNormalSampling() async throws {
        try await checkResumeIsNoUnplug(reduced: false)
    }

    func testResumingTheAdapterIsNoUnplugInReducedSampling() async throws {
        try await checkResumeIsNoUnplug(reduced: true)
    }

    func testNoCableFiveSecondsAfterTheClearIsOneUnplugInNormalSampling() async throws {
        try await checkNoCableAfterTheWaitIsAnUnplug(reduced: false)
    }

    func testNoCableFiveSecondsAfterTheClearIsOneUnplugInReducedSampling() async throws {
        try await checkNoCableAfterTheWaitIsAnUnplug(reduced: true)
    }

    func testPausingAgainCancelsTheWaitAndACarriedSampleNeverEndsIt() {
        let coord = makeCoordinator(enabled: [.cpu, .power])
        let clock = FakeClock()
        coord.clock = { clock.now }
        var fresh = TelemetrySnapshot()
        fresh.freshModules = [.cpu, .power]
        fresh.battery.hasBattery = true
        var carried = fresh
        carried.freshModules = [.cpu]

        XCTAssertFalse(coord.batteryMarkedPaused(for: fresh), "never paused: nothing changes")
        coord.adapterPausedByAtoBar = true
        XCTAssertTrue(coord.batteryMarkedPaused(for: fresh))
        coord.adapterPausedByAtoBar = false
        clock.now.addTimeInterval(1)
        // Paused again and cleared again: the five seconds count from the last clear.
        coord.adapterPausedByAtoBar = true
        clock.now.addTimeInterval(1)
        coord.adapterPausedByAtoBar = false
        clock.now.addTimeInterval(4)
        XCTAssertTrue(coord.batteryMarkedPaused(for: fresh), "6 s after the first clear, 4 s after the last")
        clock.now.addTimeInterval(10)
        XCTAssertTrue(coord.batteryMarkedPaused(for: carried), "a carried battery sample settles nothing")
        XCTAssertFalse(coord.batteryMarkedPaused(for: fresh))
        XCTAssertFalse(coord.batteryMarkedPaused(for: fresh), "settled")
    }

    /// A sample whose tick began before the flag was set must still carry it when it is published.
    private func checkFlagSetWhileASampleIsInFlight(reduced: Bool) async throws {
        let rig = try await makePowerRig(reduced: reduced)
        defer { rig.coord.stop() }
        let gate = rig.battery.arm()
        try await waitUntil { rig.battery.waitingReads == 1 }
        XCTAssertEqual(rig.battery.waitingReads, 1)
        rig.coord.adapterPausedByAtoBar = true
        let published = rig.watch.snapshots.count
        gate.signal()
        try await waitUntil { rig.watch.snapshots.count > published }
        XCTAssertGreaterThan(rig.watch.snapshots.count, published)
        let next = rig.watch.snapshots[published]
        XCTAssertEqual(next.freshModules?.contains(.power), true, "a genuinely new battery sample")
        XCTAssertTrue(next.battery.adapterPausedByAtoBar)
    }

    func testFlagReachesASampleInFlightInNormalSampling() async throws {
        try await checkFlagSetWhileASampleIsInFlight(reduced: false)
    }

    func testFlagReachesASampleInFlightInReducedSampling() async throws {
        try await checkFlagSetWhileASampleIsInFlight(reduced: true)
    }

    func testNormalModeSnapshotNamesTheModulesItSampled() async throws {
        let coord = makeCoordinator()
        defer { coord.stop() }
        coord.start()
        // Only CPU is enabled and no rule reads another module, so a rule on any other module
        // (just enabled, rule modules not yet updated) must be skipped on this tick.
        try await waitUntil { coord.cpuHistory.count >= 1 }
        XCTAssertEqual(coord.snapshot.freshModules, [.cpu])
    }

    /// Collects every snapshot the coordinator publishes.
    private func collectSnapshots(_ coord: TelemetryCoordinator) -> (box: SnapshotBox, token: AnyCancellable) {
        let box = SnapshotBox()
        let token = coord.$snapshot.dropFirst().sink { box.items.append($0) }
        return (box, token)
    }

    func testHistoryOnlyModulesFeedTheStoreButNeverTheUIOrRules() async throws {
        let store = FakeHistoryStore()
        // Every tick is a history tick, so the second published sample (the first is skipped
        // for lacking rate baselines) already carries the extra modules.
        let coord = makeCoordinator(keepHistory: true, historyStore: store, historyExtraInterval: 0)
        let (published, token) = collectSnapshots(coord)
        defer { token.cancel(); coord.stop() }
        coord.start()
        try await waitUntil { published.items.count >= 4 }
        XCTAssertGreaterThanOrEqual(published.items.count, 4)

        for snap in published.items {
            XCTAssertEqual(snap.freshModules, [.cpu], "history-only modules are not reported as sampled")
            XCTAssertTrue(snap.sensors.sensors.isEmpty)
            XCTAssertTrue(snap.sensors.fans.isEmpty)
            XCTAssertEqual(snap.gpu, GPUSample())
            XCTAssertEqual(snap.battery, BatterySample())
        }
        XCTAssertEqual(coord.gpuHistory.count, 0, "the per-tick charts skip history-only modules")
        XCTAssertEqual(coord.history.gpu.values(.minute).count, 0)
        XCTAssertEqual(coord.cpuHistory.count, published.items.count, "CPU is the user's module")

        coord.longHistory.flushPartial()
        await coord.longHistory.waitForPendingWrites()
        let buckets = await store.writes.flatMap { $0 }
        XCTAssertFalse(buckets.isEmpty)
        let metrics = Set(buckets.flatMap { $0.means.keys })
        // The values come from the real samplers, so assert only that each module was recorded.
        XCTAssertTrue(metrics.contains(.cpu))
        XCTAssertTrue(metrics.contains(.gpu), "GPU was sampled for history only")
        XCTAssertTrue(metrics.contains(.netDown), "Network was sampled for history only")
        XCTAssertFalse(metrics.contains(.ping), "no probes run for a history-only Network")
        // The first published sample has no baseline and is left out: n - 1 CPU samples at most.
        let cpuCount = buckets.reduce(0) { $0 + ($1.counts[.cpu] ?? 0) }
        XCTAssertLessThanOrEqual(cpuCount, published.items.count - 1)
        XCTAssertGreaterThanOrEqual(cpuCount, 1)
    }

    func testHistoryTickIsOnlyEveryTenSeconds() async throws {
        let store = FakeHistoryStore()
        let coord = makeCoordinator(keepHistory: true, historyStore: store)
        let (published, token) = collectSnapshots(coord)
        defer { token.cancel(); coord.stop() }
        coord.start()
        try await waitUntil { published.items.count >= 3 }
        XCTAssertGreaterThanOrEqual(published.items.count, 3)
        coord.longHistory.flushPartial()
        await coord.longHistory.waitForPendingWrites()
        let metrics = Set(await store.writes.flatMap { $0 }.flatMap { $0.means.keys })
        // The first tick was the history tick and it was skipped; the later ones sample CPU only.
        XCTAssertTrue(metrics.contains(.cpu))
        XCTAssertFalse(metrics.contains(.gpu))
    }

    func testLeavingNormalModeFlushesTheOpenMinute() async throws {
        let store = FakeHistoryStore()
        let coord = makeCoordinator(keepHistory: true, historyStore: store)
        defer { coord.stop() }
        coord.start()
        try await waitUntil { coord.cpuHistory.count >= 2 }

        coord.setCondition(.sessionLocked, active: true)
        await coord.longHistory.waitForPendingWrites()
        let buckets = await store.writes.flatMap { $0 }
        XCTAssertFalse(buckets.isEmpty)
        XCTAssertTrue(buckets.contains { $0.means[.cpu] != nil })
    }

    func testRecorderFollowsKeepHistorySetting() async throws {
        let store = FakeHistoryStore()
        let coord = makeCoordinator(keepHistory: true, historyStore: store)
        defer { coord.stop() }
        coord.start()
        try await waitUntil { coord.cpuHistory.count >= 2 }
        XCTAssertTrue(coord.longHistory.isEnabled)

        settingsStore.settings.history.keepHistory = false
        let seen = coord.cpuHistory.count
        try await waitUntil { !coord.longHistory.isEnabled && coord.cpuHistory.count > seen }
        XCTAssertFalse(coord.longHistory.isEnabled)
        await coord.longHistory.waitForPendingWrites()
        let buckets = await store.writes.flatMap { $0 }
        XCTAssertTrue(buckets.contains { $0.means[.cpu] != nil }, "turning history off writes the open minute")
    }

    func testStoppedPublishesNothing() async throws {
        let coord = makeCoordinator()
        defer { coord.stop() }
        coord.start()
        try await waitUntil { coord.cpuHistory.count >= 1 }
        XCTAssertGreaterThanOrEqual(coord.cpuHistory.count, 1)

        coord.setCondition(.systemSleeping, active: true)
        let frozen = coord.snapshot.timestamp
        let count = coord.cpuHistory.count
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(coord.snapshot.timestamp, frozen)
        XCTAssertEqual(coord.cpuHistory.count, count)
    }

    func testSMARTReadWithDisksModuleOff() async throws {
        let fake = FakeSMARTReader()
        let drive = SMARTDiskStatus(id: "A", deviceName: "Drive A", hasHealthData: true)
        fake.disks = [drive]
        let coord = makeCoordinator(enabled: [], smartReader: fake)
        defer { coord.stop() }
        coord.start()
        try await waitUntil { !coord.snapshot.disk.smartDisks.isEmpty }
        XCTAssertEqual(coord.snapshot.disk.smartDisks, [drive])
        XCTAssertEqual(coord.snapshot.freshModules, [], "the Disks module itself was not sampled")
    }

    func testIOReportOnlyWhileCPUFocused() async throws {
        let fake = FakeIOReport()
        let coord = makeCoordinator(ioReport: fake)
        defer { coord.stop() }
        coord.start()
        try await waitUntil { coord.cpuHistory.count >= 2 }
        XCTAssertGreaterThanOrEqual(coord.cpuHistory.count, 2)
        XCTAssertEqual(fake.sampleCalls, 0, "no popover open and no rule needs it")
        XCTAssertGreaterThanOrEqual(fake.resetCalls, 1)
        XCTAssertNil(coord.snapshot.cpu.pClusterMHz)

        coord.focusedModule = .cpu
        try await waitUntil { coord.snapshot.cpu.pClusterMHz != nil }
        XCTAssertEqual(coord.snapshot.cpu.pClusterMHz, 4000)
        XCTAssertEqual(coord.snapshot.cpu.eClusterMHz, 1500)

        // Sampled on the priming tick and the one after it, then on every second tick; the ticks
        // in between carry the last reading forward.
        try await waitUntil(timeout: 5) { coord.cpuHistory.count >= 8 }
        let ticks = coord.cpuHistory.count - 2
        XCTAssertGreaterThanOrEqual(ticks, 4)
        XCTAssertLessThanOrEqual(fake.sampleCalls, (ticks + 2) / 2 + 2)
        XCTAssertGreaterThanOrEqual(fake.sampleCalls, ticks / 2 - 1)
        XCTAssertEqual(coord.snapshot.cpu.pClusterMHz, 4000, "a skipped tick keeps the last reading")

        // Closing the popover resets the sampler and the next tick shows no reading.
        let resets = fake.resetCalls
        coord.focusedModule = nil
        try await waitUntil { coord.snapshot.cpu.pClusterMHz == nil }
        XCTAssertNil(coord.snapshot.cpu.pClusterMHz)
        XCTAssertGreaterThan(fake.resetCalls, resets)
    }

    /// The first sample only primes the counters, so the next tick reads too; then every second tick.
    nonisolated func testIOReportCadence() {
        let sampled = (0..<10).filter { IOReportCadence.samples(onTick: $0) }
        XCTAssertEqual(sampled, [0, 1, 2, 4, 6, 8])
    }

    func testIOReportForGPURule() async throws {
        let fake = FakeIOReport()
        let coord = makeCoordinator(enabled: [], ioReport: fake)
        defer { coord.stop() }
        coord.ruleModules = [.gpu]
        coord.ruleExtras = [.ioReport]
        coord.setCondition(.sessionLocked, active: true)
        coord.start()
        try await waitUntil { coord.snapshot.gpu.powerWatts != nil }
        XCTAssertEqual(coord.snapshot.freshModules, [.gpu])
        XCTAssertEqual(coord.snapshot.gpu.powerWatts, 0.5)
        XCTAssertEqual(coord.snapshot.gpu.frequencyMHz, 400)
        XCTAssertEqual(coord.snapshot.energy, EnergyRails(cpu: 2.5, neuralEngine: nil, memory: 0.7))
        XCTAssertEqual(coord.snapshot.cpu.pClusterMHz, nil, "CPU was not sampled, so it takes no reading")
    }

    /// The rails go with the GPU's power: a reduced tick that does not sample the GPU keeps both.
    func testEnergyRailsCarryOverLikeGPUPower() async throws {
        let fake = FakeIOReport()
        let coord = makeCoordinator(enabled: [], ioReport: fake)
        defer { coord.stop() }
        coord.reducedInterval = 0.05
        coord.ruleModules = [.gpu]
        coord.ruleExtras = [.ioReport]
        coord.setCondition(.sessionLocked, active: true)
        coord.start()
        try await waitUntil { coord.snapshot.gpu.powerWatts != nil }
        let rails = coord.snapshot.energy
        XCTAssertNotEqual(rails, EnergyRails())

        // No IOReport reading and no GPU sample on the next ticks.
        coord.ruleModules = [.cpu]
        coord.ruleExtras = []
        try await waitUntil { coord.snapshot.freshModules == [.cpu] }
        XCTAssertEqual(coord.snapshot.freshModules, [.cpu])
        XCTAssertEqual(coord.snapshot.gpu.powerWatts, 0.5)
        XCTAssertEqual(coord.snapshot.energy, rails)
    }

    /// The Power card shows the GPU and the rails with the GPU module off: sampling Power is enough.
    func testPowerFocusFillsGPUWattsAndRailsWithoutTheGPUModule() async throws {
        let coord = makeCoordinator(enabled: [.power])
        defer { coord.stop() }
        coord.start()
        coord.focusedModule = .power
        try await waitUntil { coord.snapshot.gpu.powerWatts != nil }
        XCTAssertEqual(coord.snapshot.gpu.powerWatts, 0.5)
        XCTAssertEqual(coord.snapshot.energy, FakeIOReport.reading.energy)
    }

    func testIOReportSensorReadings() async throws {
        let coord = makeCoordinator(enabled: [.sensors])
        defer { coord.stop() }
        coord.start()
        coord.focusedModule = .sensors
        let ids = ["ioreport.freq.e", "ioreport.freq.p", "ioreport.freq.gpu", "ioreport.power.gpu"]
        try await waitUntil { ids.allSatisfy { id in coord.snapshot.sensors.sensors.contains { $0.id == id } } }
        let readings = Dictionary(uniqueKeysWithValues: coord.snapshot.sensors.sensors
            .filter { ids.contains($0.id) }.map { ($0.id, $0) })
        XCTAssertEqual(readings.count, 4)
        XCTAssertEqual(readings["ioreport.freq.e"]?.value, 1500)
        XCTAssertEqual(readings["ioreport.freq.e"]?.kind, .frequency)
        XCTAssertEqual(readings["ioreport.freq.p"]?.value, 4000)
        XCTAssertEqual(readings["ioreport.freq.gpu"]?.value, 400)
        XCTAssertEqual(readings["ioreport.power.gpu"]?.value, 0.5)
        XCTAssertEqual(readings["ioreport.power.gpu"]?.kind, .power)
        XCTAssertEqual(readings["ioreport.freq.p"]?.label, "P-cluster")
    }

    func testModeChangeClearsCarriedIOReportReading() async throws {
        let fake = FakeIOReport()
        let coord = makeCoordinator(ioReport: fake)
        defer { coord.stop() }
        coord.ruleModules = [.cpu]
        coord.ruleExtras = [.ioReport]
        coord.start()
        try await waitUntil { coord.snapshot.cpu.pClusterMHz != nil }
        XCTAssertEqual(coord.snapshot.cpu.pClusterMHz, 4000)

        // From here every sample() primes (nil). A reading that survives the mode change would be stale.
        fake.returnsReading = false
        let resets = fake.resetCalls
        coord.setCondition(.sessionLocked, active: true)
        try await waitUntil { coord.snapshot.cpu.pClusterMHz == nil }
        XCTAssertNil(coord.snapshot.cpu.pClusterMHz, "the carried reading was dropped on the mode change")
        XCTAssertEqual(coord.snapshot.freshModules, [.cpu])
        XCTAssertGreaterThan(fake.resetCalls, resets, "the mode change reset the sampler")
    }
}

private extension DispatchTimeInterval {
    var nanoseconds: Int? {
        if case .nanoseconds(let n) = self { return n }
        return nil
    }
}
