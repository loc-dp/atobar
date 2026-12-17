@testable import AtoCore
import SMCKit
import SettingsKit
import XCTest

/// What the fakes were asked to do, in order, across all of them.
private final class Journal: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    /// Told about each item right after it is added, for a test that looks at something at that moment.
    var observer: ((String) -> Void)?

    func add(_ item: String) {
        lock.withLock { items.append(item) }
        observer?(item)
    }
    var all: [String] { lock.withLock { items } }
}

private final class FakeLimiter: ChargeLimiting, @unchecked Sendable {
    let journal: Journal
    var fails = false

    init(_ journal: Journal) { self.journal = journal }

    func availableLimits() async -> [Int] {
        journal.add("availableLimits")
        return [80, 100]
    }

    func currentLimit() async throws -> Int {
        journal.add("currentLimit")
        return 100
    }

    func setLimit(_ percent: Int) async throws {
        journal.add("limit \(percent)")
        if fails { throw ChargeLimitError.notConfirmed }
    }
}

private final class FakeSession: BatterySessionControlling, @unchecked Sendable {
    let journal: Journal
    var sendFails = false
    var stopRestores = true
    let events = AsyncStream<BatterySessionReport> { _ in }

    init(_ journal: Journal) { self.journal = journal }

    func open() async throws -> BatterySessionID { BatterySessionID(1) }

    func send(_ command: BatteryCommand, in session: BatterySessionID) async throws {
        journal.add("send \(command.line)")
        if sendFails { throw BatterySessionError.ended }
    }

    func keepAlive() { journal.add("keepAlive") }

    func stop() async -> Bool {
        journal.add("stop")
        return stopRestores
    }

    func stopForQuit() -> Bool {
        journal.add("stopForQuit")
        return stopRestores
    }
}

final class BatteryRecoveryTests: XCTestCase {
    private var directory: URL!
    private var markerURL: URL { directory.appendingPathComponent("AtoBar").appendingPathComponent("battery-recovery.json") }
    private var store: BatteryMarkerStore { BatteryMarkerStore(url: markerURL) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("battery-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        // A test may have made the folder read-only.
        for url in [markerURL.deletingLastPathComponent(), directory!] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private func recover(
        _ helper: HelperState = .current,
        limiter: FakeLimiter? = nil,
        session: FakeSession? = nil,
        journal: Journal = Journal(),
        restoreSucceeds: Bool = true
    ) async -> (done: Bool, journal: Journal) {
        let done = await BatteryRecovery.run(
            store: store, helper: helper,
            limiter: limiter ?? FakeLimiter(journal), session: session ?? FakeSession(journal),
            restoreHardware: {
                journal.add("restoreHardware")
                return restoreSucceeds
            }
        )
        return (done, journal)
    }

    private let everything = BatteryMarker(sessionOpen: true, sleepDisabledByUs: true, limitToRestore: 80)

    // MARK: Marker file

    func testMarkerRoundTrip() throws {
        try store.save(everything)
        XCTAssertEqual(store.load(), everything)
        XCTAssertEqual(markerURL.lastPathComponent, "battery-recovery.json")
    }

    func testDefaultFileSitsBesideTheConfigFile() {
        XCTAssertEqual(
            BatteryMarkerStore.defaultURL().deletingLastPathComponent(),
            SettingsStore.defaultConfigURL().deletingLastPathComponent()
        )
    }

    func testMissingFieldsTakeTheirDefaults() throws {
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"limitToRestore": 90}"#.utf8).write(to: markerURL)
        XCTAssertEqual(store.load(), BatteryMarker(limitToRestore: 90))
        try Data("{}".utf8).write(to: markerURL)
        XCTAssertEqual(store.load(), BatteryMarker())
    }

    func testLimitOutsideTheRangeCountsAsNone() throws {
        for value in [0, -5, 101, 1000] {
            try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"sessionOpen": true, "limitToRestore": \#(value)}"#.utf8).write(to: markerURL)
            XCTAssertEqual(store.load(), BatteryMarker(sessionOpen: true), "\(value)")
        }
        XCTAssertEqual(BatteryRecovery.steps(for: BatteryMarker(limitToRestore: 0)), [])
        XCTAssertEqual(BatteryRecovery.steps(for: BatteryMarker(limitToRestore: 101)), [])
        XCTAssertEqual(BatteryRecovery.steps(for: BatteryMarker(limitToRestore: 1)), [.setAppleLimit(1)])
        XCTAssertEqual(BatteryRecovery.steps(for: BatteryMarker(limitToRestore: 100)), [.setAppleLimit(100)])
    }

    /// Written by a version that did not know the field.
    func testMarkerWithoutAnOriginalLimitStillLoads() throws {
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"limitToRestore":80,"sessionOpen":true,"sleepDisabledByUs":true}"#.utf8).write(to: markerURL)
        XCTAssertEqual(store.load(), everything)
        try Data(#"{"originalLimit":0,"sessionOpen":true}"#.utf8).write(to: markerURL)
        XCTAssertEqual(store.load(), BatteryMarker(sessionOpen: true))
    }

    func testSavingAnEmptyMarkerRemovesTheFile() throws {
        try store.save(everything)
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
        try store.save(BatteryMarker())
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
        XCTAssertNil(store.load())
        // Nothing to remove is not an error.
        XCTAssertNoThrow(try store.save(BatteryMarker()))
        XCTAssertNoThrow(try store.save(BatteryMarker(limitToRestore: 0)))
    }

    func testSavingAnEmptyMarkerCreatesNothing() throws {
        try store.save(BatteryMarker())
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.deletingLastPathComponent().path))
    }

    // MARK: Steps

    func testStepsInOrder() {
        XCTAssertEqual(BatteryRecovery.steps(for: everything), [.restoreHardware, .allowSleep, .setAppleLimit(80)])
        XCTAssertEqual(BatteryRecovery.steps(for: BatteryMarker()), [])
        XCTAssertEqual(BatteryRecovery.steps(for: BatteryMarker(sleepDisabledByUs: true)), [.allowSleep])
    }

    func testRunsTheStepsInOrder() async throws {
        try store.save(everything)
        let (done, journal) = await recover()
        XCTAssertTrue(done)
        XCTAssertEqual(journal.all, ["restoreHardware", "send clamshell-sleep off", "stop", "limit 80"])
    }

    // MARK: Run

    func testOriginalLimitSurvivesRecovery() async throws {
        var marker = everything
        marker.originalLimit = 95
        try store.save(marker)
        let (done, journal) = await recover()
        XCTAssertTrue(done)
        XCTAssertEqual(journal.all, ["restoreHardware", "send clamshell-sleep off", "stop", "limit 80"])
        XCTAssertEqual(store.load(), BatteryMarker(originalLimit: 95))

        // With nothing else to do it stays as well.
        let (isDone, second) = await recover()
        XCTAssertTrue(isDone)
        XCTAssertEqual(second.all, [])
        XCTAssertEqual(store.load(), BatteryMarker(originalLimit: 95))
        XCTAssertEqual(BatteryRecovery.steps(for: BatteryMarker(originalLimit: 95)), [])
        let atLaunch = await BatteryRecovery.runAtLaunch(store: store)
        XCTAssertTrue(atLaunch)
        XCTAssertEqual(store.load(), BatteryMarker(originalLimit: 95))
    }

    func testNoMarkerDoesNothing() async {
        let (done, journal) = await recover()
        XCTAssertTrue(done)
        XCTAssertEqual(journal.all, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.deletingLastPathComponent().path))
    }

    func testRunAtLaunchWithoutMarkerCreatesNothing() async {
        let done = await BatteryRecovery.runAtLaunch(store: store)
        XCTAssertTrue(done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.deletingLastPathComponent().path))
    }

    func testFinishedRecoveryRemovesTheFile() async throws {
        try store.save(everything)
        let (done, _) = await recover()
        XCTAssertTrue(done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
    }

    func testAnEmptyMarkerFileIsRemovedWithoutTouchingTheHardware() async throws {
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: markerURL)
        let (done, journal) = await recover()
        XCTAssertTrue(done)
        XCTAssertEqual(journal.all, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
    }

    func testFailedStepStaysAndOthersRun() async throws {
        try store.save(everything)
        let (done, journal) = await recover(restoreSucceeds: false)
        XCTAssertFalse(done)
        XCTAssertEqual(journal.all, ["restoreHardware", "send clamshell-sleep off", "stop", "limit 80"])
        XCTAssertEqual(store.load(), BatteryMarker(sessionOpen: true))
    }

    func testFailedLimitStays() async throws {
        try store.save(everything)
        let journal = Journal()
        let limiter = FakeLimiter(journal)
        limiter.fails = true
        let (done, _) = await recover(limiter: limiter, journal: journal)
        XCTAssertFalse(done)
        XCTAssertEqual(store.load(), BatteryMarker(limitToRestore: 80))
    }

    func testFailedSleepStepStaysAndStillStopsTheSession() async throws {
        try store.save(everything)
        let journal = Journal()
        let session = FakeSession(journal)
        session.sendFails = true
        let (done, _) = await recover(session: session, journal: journal)
        XCTAssertFalse(done)
        XCTAssertEqual(journal.all, ["restoreHardware", "send clamshell-sleep off", "stop", "limit 80"])
        XCTAssertEqual(store.load(), BatteryMarker(sleepDisabledByUs: true))
    }

    func testSleepStepStaysWhenClosingTheSessionDidNotRestore() async throws {
        try store.save(everything)
        let journal = Journal()
        let session = FakeSession(journal)
        session.stopRestores = false
        let (done, _) = await recover(session: session, journal: journal)
        XCTAssertFalse(done)
        XCTAssertEqual(journal.all, ["restoreHardware", "send clamshell-sleep off", "stop", "limit 80"])
        XCTAssertEqual(store.load(), BatteryMarker(sleepDisabledByUs: true))
    }

    func testOutdatedHelperKeepsHardwareSteps() async throws {
        for helper in [HelperState.outdated, .notInstalled] {
            try store.save(everything)
            let (done, journal) = await recover(helper)
            XCTAssertFalse(done, "\(helper)")
            // The limit needs no helper; nothing else is sent anywhere.
            XCTAssertEqual(journal.all, ["limit 80"], "\(helper)")
            XCTAssertEqual(store.load(), BatteryMarker(sessionOpen: true, sleepDisabledByUs: true), "\(helper)")
        }
    }

    func testOutdatedHelperWithOnlyALimitIsDone() async throws {
        try store.save(BatteryMarker(limitToRestore: 90))
        let (done, journal) = await recover(.outdated)
        XCTAssertTrue(done)
        XCTAssertEqual(journal.all, ["limit 90"])
        XCTAssertNil(store.load())
    }

    func testCorruptMarkerCountsAsSessionOpen() async throws {
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json {".utf8).write(to: markerURL)
        XCTAssertEqual(store.load(), BatteryMarker(sessionOpen: true))
        let (done, journal) = await recover()
        XCTAssertTrue(done)
        // The user's own sleep setting is not ours to clear.
        XCTAssertEqual(journal.all, ["restoreHardware"])
        XCTAssertNil(store.load())
    }

    func testWrongTypedFieldCountsAsCorrupt() throws {
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"sleepDisabledByUs": true, "sessionOpen": "yes"}"#.utf8).write(to: markerURL)
        XCTAssertEqual(store.load(), BatteryMarker(sessionOpen: true))
    }

    func testUnknownKeyInTheFileIsIgnored() async throws {
        try FileManager.default.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"sessionOpen":true,"futureField":1}"#.utf8).write(to: markerURL)
        XCTAssertEqual(store.load(), BatteryMarker(sessionOpen: true))
        let (done, journal) = await recover()
        XCTAssertTrue(done)
        XCTAssertEqual(journal.all, ["restoreHardware"])
        XCTAssertNil(store.load())
    }

    func testEachFinishedStepLeavesTheFileBeforeTheNextOneRuns() async throws {
        try store.save(everything)
        let journal = Journal()
        let seen = Journal()
        func describe(_ marker: BatteryMarker?) -> String {
            guard let marker else { return "no file" }
            return "open \(marker.sessionOpen), sleep \(marker.sleepDisabledByUs), limit \(marker.limitToRestore ?? 0)"
        }
        journal.observer = { [store] item in seen.add("\(item): \(describe(store.load()))") }
        let (done, _) = await recover(journal: journal)
        XCTAssertTrue(done)
        // Each step sees the file as the earlier ones left it. The call that follows a send is `stop`,
        // which belongs to the same step.
        XCTAssertEqual(seen.all, [
            "restoreHardware: open true, sleep true, limit 80",
            "send clamshell-sleep off: open false, sleep true, limit 80",
            "stop: open false, sleep true, limit 80",
            "limit 80: open false, sleep false, limit 80"
        ])
        XCTAssertNil(store.load())
    }

    func testFailedUpdateOfTheFileCarriesOn() async throws {
        try store.save(everything)
        // Removing and rewriting the file needs the folder to be writable.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: markerURL.deletingLastPathComponent().path)
        let (done, journal) = await recover()
        XCTAssertFalse(done)
        XCTAssertEqual(journal.all, ["restoreHardware", "send clamshell-sleep off", "stop", "limit 80"])
        XCTAssertEqual(store.load(), everything)
    }

    // MARK: Restoring the hardware

    /// A script that plays `sudo <helper> battery-restore`.
    private func script(_ body: String) throws -> [String] {
        let path = directory.appendingPathComponent("restore-\(UUID().uuidString)").path
        try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        return ["/bin/sh", path, "battery-restore"]
    }

    func testRestoreSucceedsOnExitZero() async throws {
        let ok = await BatteryRecovery.restoreHardware(command: try script("exit 0"))
        XCTAssertTrue(ok)
    }

    func testRestoreFailsOnOtherExitCodes() async throws {
        let failed = await BatteryRecovery.restoreHardware(command: try script("exit 1"))
        XCTAssertFalse(failed)
        let signalled = await BatteryRecovery.restoreHardware(command: try script("kill -9 $$"))
        XCTAssertFalse(signalled)
        let missing = await BatteryRecovery.restoreHardware(command: ["/nonexistent/atobar-test"])
        XCTAssertFalse(missing)
        let empty = await BatteryRecovery.restoreHardware(command: [])
        XCTAssertFalse(empty)
    }

    func testRestoreIsNotBlockedByOutput() async throws {
        let ok = await BatteryRecovery.restoreHardware(
            command: try script("yes | head -c 500000; yes | head -c 500000 >&2; exec >&- 2>&-; exit 0"),
            timeout: 10
        )
        XCTAssertTrue(ok)
    }

    func testRestoreThatTakesTooLongFailsButIsLeftRunning() async throws {
        let marker = directory.appendingPathComponent("finished").path
        let started = Date()
        let ok = await BatteryRecovery.restoreHardware(
            command: try script("sleep 1; echo done > '\(marker)'; exit 0"),
            timeout: 0.2
        )
        XCTAssertFalse(ok)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.9)
        // Not killed: it carries on and finishes its work.
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: marker), Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
    }
}
