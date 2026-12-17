@testable import AtoCore
import SMCKit
import XCTest

/// A shell script that plays the helper. `log` in its body adds a line to `logged`.
private final class StandIn {
    let path: String
    private let directory: URL
    private var logPath: String { path + ".log" }

    init(_ body: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("battery-client-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("helper").path
        let script = "#!/bin/sh\nlog() { echo \"$1\" >> \"$0.log\"; }\nlog start\n\(body)\n"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    var pings: Int { logged.filter { $0 == "ping" }.count }

    var logged: [String] {
        ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func client(
        pingInterval: TimeInterval = 10,
        replyTimeout: TimeInterval = 5,
        closeLimit: TimeInterval = 5,
        renewalLimit: TimeInterval = 25
    ) -> BatterySessionClient {
        BatterySessionClient(
            // Through the shell, because macOS takes a while to check a new executable file.
            command: ["/bin/sh", path, "battery-session"], helperPath: path,
            pingInterval: pingInterval, replyTimeout: replyTimeout, closeLimit: closeLimit,
            renewalLimit: renewalLimit
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

extension BatterySessionClient {
    /// As a caller without a session of its own does it.
    func send(_ command: BatteryCommand) async throws {
        try await send(command, in: try await open())
    }
}

/// Reads a client's events from the moment it is made. `all` returns once the client is gone.
private final class EventReader: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [BatterySessionEvent] = []
    private var task: Task<Void, Never>?

    init(_ client: BatterySessionClient) {
        let events = client.events
        task = Task { [weak self] in
            for await report in events { self?.add(report.event) }
        }
    }

    private func add(_ event: BatterySessionEvent) {
        lock.withLock { received.append(event) }
    }

    var soFar: [BatterySessionEvent] { lock.withLock { received } }

    func all() async -> [BatterySessionEvent] {
        await task?.value
        return soFar
    }
}

final class BatterySessionClientTests: XCTestCase {
    /// Answers every line with `ok`, then notes that its input closed.
    private static let obedient = """
        echo ready
        while read -r line; do log "$line"; echo ok; done
        log eof
        """

    private var standIns: [StandIn] = []

    override func tearDown() {
        standIns.forEach { $0.remove() }
        standIns = []
        super.tearDown()
    }

    private func standIn(_ body: String) throws -> StandIn {
        let made = try StandIn(body)
        standIns.append(made)
        return made
    }

    private func waitUntil(
        _ what: String, seconds: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("never happened: \(what)", file: file, line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func assertThrows(
        _ expected: BatterySessionError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("did not throw", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? BatterySessionError, expected, file: file, line: line)
        }
    }

    /// For a send that would never return if the client lost it: fails the test instead of hanging it.
    private func outcome(
        of send: Task<Void, Error>, file: StaticString = #filePath, line: UInt = #line
    ) async -> Result<Void, Error>? {
        let returned = expectation(description: "send returned")
        let lock = NSLock()
        var result: Result<Void, Error>?
        Task {
            let value = await send.result
            lock.withLock { result = value }
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 5)
        return lock.withLock { result }
    }

    private func seconds(_ body: () async throws -> Void) async rethrows -> TimeInterval {
        let began = DispatchTime.now().uptimeNanoseconds
        try await body()
        return TimeInterval(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000_000
    }

    // MARK: Commands and replies

    func testSendStartsOnceAndReturnsOnOk() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client()
        XCTAssertEqual(helper.logged, [])
        try await client.send(.dischargeOn(floor: 40))
        try await client.send(.dischargeOff)
        XCTAssertEqual(helper.logged, ["start", "discharge-on 40", "discharge-off"])
        await client.stop()
    }

    func testErrorReplyThrowsRefused() async throws {
        let client = try standIn("echo ready; read -r line; echo 'error range'; read -r line; echo ok; read -r line").client()
        await assertThrows(.refused(.range)) { try await client.send(.chargeCap(80)) }
        // A refusal does not end the session: the script has an answer for one more line only.
        try await client.send(.ping)
        await client.stop()
    }

    /// The words come from the helper's own session, so a change there shows up here.
    func testEveryRefusalOfTheHelperHasAType() {
        final class Machine: BatterySessionHardware {
            var batteryPercent: Int? = 90
            var isLidClosed = false
            var isSleepDisabled: Bool? { false }
            func setAdapterCut(_ cut: Bool) throws {}
            func setChargeInhibited(_ on: Bool) throws { throw SMCBatteryError.writeFailed("CHTE") }
            func setChargeCap(_ percent: Int) throws { throw SMCBatteryError.unsupported }
            func setHardware80(_ on: Bool) throws {}
            func setLED(_ led: MagSafeLED) throws {}
            func setSleepDisabled(_ on: Bool) throws {}
        }
        let machine = Machine()
        var reply = ""
        let session = BatterySession(hardware: machine, awakeSeconds: { 0 }, pause: {}, emit: { reply = $0 })
        func refusal(of line: String) -> BatteryRefusal {
            session.receive(Array("\(line)\n".utf8))
            XCTAssertTrue(reply.hasPrefix("error "), reply)
            return BatteryRefusal(String(reply.dropFirst("error ".count)))
        }
        XCTAssertEqual(refusal(of: "discharge-on 14"), .range)
        XCTAssertEqual(refusal(of: "discharge-on 95"), .floor)
        XCTAssertEqual(refusal(of: "charge-inhibit on"), .failed)
        XCTAssertEqual(refusal(of: "charge-cap 80"), .unsupported)
        XCTAssertEqual(refusal(of: "nonsense"), .other("unknown"))
        machine.isLidClosed = true
        XCTAssertEqual(refusal(of: "discharge-on 80"), .lid)
        session.willSleep()
        XCTAssertEqual(refusal(of: "discharge-on 80"), .sleep)
    }

    func testEventsAreNotTakenAsReplies() async throws {
        let client = try standIn("""
            echo ready
            read -r line; echo 'event floor'; echo 'error lid'
            read -r line; echo 'event lid'; echo 'event sleep'; echo ok
            read -r line
            """).client()
        let events = EventReader(client)
        await assertThrows(.refused(.lid)) { try await client.send(.dischargeOn(floor: 40)) }
        try await client.send(.dischargeOff)
        await waitUntil("three events") { events.soFar.count == 3 }
        XCTAssertEqual(events.soFar, [.floor, .lid, .sleep])
        await client.stop()
    }

    func testUnknownAndOverlongLinesAreIgnored() async throws {
        let client = try standIn("""
            echo 'a warning'; echo ready; read -r line
            echo hello; echo 'event unheard-of'; echo
            head -c 200000 /dev/zero | tr '\\0' x; echo ok
            echo 'error floor'; read -r line
            """).client()
        let events = EventReader(client)
        // The `ok` ends the overlong line, so it is part of it and not a reply.
        await assertThrows(.refused(.floor)) { try await client.send(.dischargeOn(floor: 40)) }
        XCTAssertEqual(events.soFar, [])
        await client.stop()
    }

    func testQueuedCommandsGoOneAtATimeAndInOrder() async throws {
        // Looks, before the first reply, whether a second command has already been sent.
        let helper = try standIn("""
            echo ready
            while read -r line; do
                if [ "$line" = 'charge-cap 20' ] && read -t 1 -r early; then log "early $early"; fi
                log "$line"; echo ok
                [ "$line" = 'charge-cap 22' ] && break
            done
            read -r line
            """)
        let client = helper.client()
        let sends = (20...22).map { percent in
            let task = Task { try await client.send(.chargeCap(percent)) }
            // Lets each task reach the client's queue before the next one.
            usleep(20_000)
            return task
        }
        for send in sends {
            guard case .success = await outcome(of: send) else { return XCTFail("a command was not answered") }
        }
        XCTAssertEqual(helper.logged, ["start", "charge-cap 20", "charge-cap 21", "charge-cap 22"])
        await client.stop()
    }

    // MARK: Which session

    func testSendNeverOpensASession() async throws {
        let helper = try standIn("echo ready; while read -r line; do log \"$line\"; echo ok; [ \"$line\" = ping ] && exit 1; done")
        let client = helper.client()
        let events = EventReader(client)
        let first = try await client.open()
        let same = try await client.open()
        XCTAssertEqual(first, same)
        try await client.send(.dischargeOff, in: first)
        try await client.send(.ping, in: first)
        await waitUntil("end") { events.soFar == [.ended] }
        await assertThrows(.ended) { try await client.send(.dischargeOff, in: first) }
        XCTAssertEqual(helper.logged, ["start", "discharge-off", "ping"])
        // Nor does it reach the session that came after.
        let second = try await client.open()
        XCTAssertNotEqual(first, second)
        await assertThrows(.ended) { try await client.send(.dischargeOff, in: first) }
        try await client.send(.chargeCap(50), in: second)
        XCTAssertEqual(helper.logged, ["start", "discharge-off", "ping", "start", "charge-cap 50"])
        await client.stop()
    }

    func testEventsSayWhichSessionTheyCameFrom() async throws {
        let client = try standIn("echo ready; read -r line; echo 'event lid'; echo ok").client()
        let reports = Task { [events = client.events] in
            var all: [BatterySessionReport] = []
            for await report in events {
                all.append(report)
                if all.count == 4 { break }
            }
            return all
        }
        var sessions: [BatterySessionID] = []
        for _ in 0..<2 {
            let session = try await client.open()
            sessions.append(session)
            try await client.send(.dischargeOff, in: session)
            await assertThrows(.ended) { try await client.send(.dischargeOff, in: session) }
        }
        let all = await reports.value
        XCTAssertEqual(all, sessions.flatMap { session in
            [BatterySessionEvent.lid, .ended].map { BatterySessionReport(session: session, event: $0) }
        })
    }

    // MARK: Pings

    func testPingsWhileIdle() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client(pingInterval: 0.1)
        try await client.send(.dischargeOff)
        await waitUntil("two pings") { helper.logged.filter { $0 == "ping" }.count >= 2 }
        XCTAssertEqual(helper.logged.prefix(2), ["start", "discharge-off"])
        await client.stop()
    }

    func testPingWaitsForAnIdleInterval() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client(pingInterval: 0.6)
        // Busy for longer than the interval, but never idle for that long.
        for _ in 0..<9 {
            try await client.send(.dischargeOff)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(helper.logged.contains("ping"))
        await waitUntil("a ping soon after the interval", seconds: 1) { helper.logged.contains("ping") }
        await client.stop()
    }

    func testRefusedPingEndsTheSession() async throws {
        let helper = try standIn("echo ready; read -r line; echo ok; read -r line; echo 'error unknown'; read -r line; log eof")
        var client: BatterySessionClient? = helper.client(pingInterval: 0.05)
        let events = EventReader(client!)
        try await client!.send(.dischargeOff)
        await waitUntil("closed input") { helper.logged.contains("eof") }
        client = nil
        let all = await events.all()
        XCTAssertEqual(all, [.ended])
    }

    // MARK: Renewal

    private func pause(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func testPingsStopWithoutRenewalAndResumeWithIt() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client(pingInterval: 0.05, renewalLimit: 0.3)
        try await client.send(.dischargeOff)
        await waitUntil("a ping") { helper.pings >= 1 }
        try await pause(0.5)
        let silentAt = helper.pings
        XCTAssertLessThanOrEqual(silentAt, 6, "one ping per interval until the renewal is too old")
        try await pause(0.2)
        XCTAssertEqual(helper.pings, silentAt, "pings went on although nobody renewed the session")

        client.keepAlive()
        await waitUntil("pings again") { helper.pings >= silentAt + 2 }
        XCTAssertEqual(helper.logged.filter { $0 == "start" }.count, 1, "still the same session")
        await client.stop()
    }

    func testPingsGoOnWithRenewal() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client(pingInterval: 0.05, renewalLimit: 0.3)
        try await client.send(.dischargeOff)
        for _ in 0..<12 {
            try await pause(0.05)
            client.keepAlive()
        }
        let pings = helper.pings
        await waitUntil("more pings") { helper.pings >= pings + 2 }
        await client.stop()
    }

    func testACallersCommandRenewsToo() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client(pingInterval: 0.05, renewalLimit: 0.3)
        try await client.send(.dischargeOff)
        await waitUntil("a ping") { helper.pings >= 1 }
        try await pause(0.5)
        let silentAt = helper.pings
        try await client.send(.dischargeOff)
        await waitUntil("pings again") { helper.pings >= silentAt + 2 }
        await client.stop()
    }

    func testKeepAliveNeverOpensASession() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client(pingInterval: 0.02)
        client.keepAlive()
        try await client.send(.dischargeOff)
        await client.stop()
        let before = helper.logged
        client.keepAlive()
        try await pause(0.1)
        XCTAssertEqual(helper.logged, before)
    }

    /// The whole way with the real session rules: an app that hangs stops renewing, its pings stop, and the
    /// helper's own limit puts the adapter back.
    func testSessionEndsWhenTheCallerHangs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("battery-hang-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("BatterySessionTestHost").path
        let client = BatterySessionClient(
            command: [host, directory.appendingPathComponent("lock").path, "fast-clock"], helperPath: host,
            pingInterval: 0.1, replyTimeout: 5, closeLimit: 5, renewalLimit: 0.3
        )
        let events = EventReader(client)
        try await client.send(.dischargeOn(floor: 50))
        // Longer than the helper waits in silence, so only pings can have kept it going.
        for _ in 0..<16 {
            try await pause(0.05)
            client.keepAlive()
        }
        XCTAssertEqual(events.soFar, [])
        // From here on nobody renews.
        await waitUntil("the helper gave up", seconds: 3) { events.soFar == [.ended] }
        let restored = await client.stop()
        XCTAssertTrue(restored)
    }

    // MARK: Failures

    func testSilentHelperTimesOutAndIsClosed() async throws {
        // Only the first run is silent.
        let helper = try standIn("""
            echo ready
            if [ ! -e "$0.silent" ]; then
                touch "$0.silent"
                while read -r line; do log "$line"; done
                log eof
                exit 0
            fi
            \(Self.obedient.replacingOccurrences(of: "echo ready", with: ""))
            """)
        var client: BatterySessionClient? = helper.client(replyTimeout: 1)
        let events = EventReader(client!)
        let first = Task { [client] in try await client!.send(.chargeCap(20)) }
        await waitUntil("first command") { helper.logged.contains("charge-cap 20") }
        let second = Task { [client] in try await client!.send(.chargeCap(21)) }
        await assertThrows(.timedOut) { try await first.value }
        await assertThrows(.ended) { try await second.value }
        // The next command gets a fresh helper, once the old one has let go, and nothing is sent again.
        try await client!.send(.chargeCap(22))
        XCTAssertEqual(helper.logged, ["start", "charge-cap 20", "eof", "start", "charge-cap 22"])
        await client!.stop()
        client = nil
        let all = await events.all()
        XCTAssertEqual(all, [.ended])
    }

    func testHelperThatNeverGetsReadyTimesOut() async throws {
        let helper = try standIn("read -r line; log eof")
        let client = helper.client(replyTimeout: 0.3)
        await assertThrows(.timedOut) { try await client.send(.ping) }
        await waitUntil("closed input") { helper.logged.contains("eof") }
    }

    func testWritingToADeadHelperThrowsEnded() async throws {
        // The default action, so that only the client's own care keeps this process alive.
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }
        // Nobody reads the pipe any more, but the exit that would end the session has not come yet.
        let client = try standIn("echo ready; read -r line; echo ok; exec 0<&-; echo 'event floor'; sleep 1").client()
        let events = EventReader(client)
        try await client.send(.dischargeOff)
        await waitUntil("closed pipe") { events.soFar == [.floor] }
        await assertThrows(.ended) { try await client.send(.dischargeOff) }
        await waitUntil("end") { events.soFar == [.floor, .ended] }
    }

    func testUnexpectedExitEmitsEnded() async throws {
        let helper = try standIn("echo ready; read -r line; log \"$line\"; echo ok")
        var client: BatterySessionClient? = helper.client()
        let events = EventReader(client!)
        // The reply counts although the helper is gone right after it.
        try await client!.send(.dischargeOff)
        await waitUntil("end") { events.soFar == [.ended] }
        try await client!.send(.dischargeOff)
        XCTAssertEqual(helper.logged.filter { $0 == "start" }.count, 2)
        await waitUntil("second end") { events.soFar.count == 2 }
        client = nil
        let all = await events.all()
        XCTAssertEqual(all, [.ended, .ended])
    }

    func testExitWithoutAReplyThrowsEnded() async throws {
        let client = try standIn("echo ready; read -r line").client()
        await assertThrows(.ended) { try await client.send(.dischargeOff) }
    }

    // MARK: Start

    func testExit75IsBusy() async throws {
        var client: BatterySessionClient? = try standIn("echo 'atobar-fanctl: another battery session is running' >&2; exit 75").client()
        let events = EventReader(client!)
        await assertThrows(.busy) { try await client!.send(.ping) }
        client = nil
        // No session was open, so none ended.
        let all = await events.all()
        XCTAssertEqual(all, [])
    }

    func testFailedStartCarriesTheHelpersMessage() async throws {
        let loud = try standIn("""
            head -c 200000 /dev/zero | tr '\\0' x >&2; echo >&2
            echo 'atobar-fanctl: cannot open AppleSMC' >&2; exit 69
            """).client()
        do {
            try await loud.send(.ping)
            XCTFail("did not throw")
        } catch BatterySessionError.startFailed(let message) {
            XCTAssertTrue(message.hasSuffix("\ncannot open AppleSMC"))
            XCTAssertLessThanOrEqual(message.utf8.count, 4096)
        }
        let plain = try standIn("echo 'atobar-fanctl: cannot open AppleSMC' >&2; exit 69").client()
        await assertThrows(.startFailed("cannot open AppleSMC")) { try await plain.send(.ping) }
        let mute = try standIn("exit 1").client()
        await assertThrows(.startFailed("The battery helper did not start.")) { try await mute.send(.ping) }
    }

    func testMissingHelperIsNotInstalled() async throws {
        let helper = try standIn(Self.obedient)
        let client = BatterySessionClient(command: [helper.path], helperPath: helper.path + "-missing")
        await assertThrows(.notInstalled) { try await client.send(.ping) }
        // A directory has the executable bit too.
        let folder = BatterySessionClient(command: [helper.path], helperPath: NSTemporaryDirectory())
        await assertThrows(.notInstalled) { try await folder.send(.ping) }
        XCTAssertEqual(helper.logged, [])
    }

    // MARK: Closing

    func testStopClosesStdinAndEmitsNothing() async throws {
        let helper = try standIn(Self.obedient + "\necho 'event floor'")
        var client: BatterySessionClient? = helper.client()
        let events = EventReader(client!)
        await client!.stop()
        XCTAssertEqual(helper.logged, [], "nothing to stop")
        try await client!.send(.dischargeOff)
        let elapsed = await seconds { await client!.stop() }
        XCTAssertLessThan(elapsed, 2, "waited on although the helper had exited")
        XCTAssertEqual(helper.logged, ["start", "discharge-off", "eof"])
        client = nil
        let all = await events.all()
        XCTAssertEqual(all, [])
    }

    @MainActor
    func testStopForQuitOnTheMainThreadWithASendInFlight() async throws {
        let helper = try standIn("echo ready; while read -r line; do log \"$line\"; done; log eof")
        let client = helper.client()
        // The send belongs to the main actor, which `stopForQuit` blocks.
        let send = Task { @MainActor in try await client.send(.dischargeOff) }
        await waitUntil("command") { helper.logged.contains("discharge-off") }
        let elapsed = await seconds { Self.quit(client) }
        XCTAssertLessThan(elapsed, 2, "waited on although the helper had exited")
        XCTAssertEqual(helper.logged, ["start", "discharge-off", "eof"])
        await assertThrows(.ended) { try await send.value }
    }

    @MainActor
    func testNoSessionOpensAfterStopForQuit() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client()
        // On its way while the client quits: it may reach the client before or after that.
        async let racing: Void = client.send(.dischargeOn(floor: 40))
        Self.quit(client)
        do {
            try await racing
            XCTFail("a session opened while quitting")
        } catch {
            XCTAssertEqual(error as? BatterySessionError, .ended)
        }
        await assertThrows(.ended) { try await client.send(.dischargeOn(floor: 41)) }
        XCTAssertFalse(helper.logged.contains { $0.hasPrefix("discharge-on") })
    }

    func testStopWhileStarting() async throws {
        try await closeWhileStarting { await $0.stop() }
    }

    func testStopForQuitWhileStarting() async throws {
        try await closeWhileStarting { await Self.quit($0) }
    }

    private func closeWhileStarting(_ close: (BatterySessionClient) async -> Void) async throws {
        // Never says `ready`.
        let helper = try standIn("read -r line; log \"${line:-eof}\"")
        let client = helper.client()
        let first = Task { try await client.send(.chargeCap(20)) }
        await waitUntil("start") { helper.logged == ["start"] }
        let second = Task { try await client.send(.chargeCap(21)) }
        // Lets the second command reach the client's queue.
        try await Task.sleep(nanoseconds: 100_000_000)
        let elapsed = await seconds { await close(client) }
        XCTAssertLessThan(elapsed, 2)
        for send in [first, second] {
            guard case .failure(let error)? = await outcome(of: send) else { return XCTFail("did not throw") }
            XCTAssertEqual(error as? BatterySessionError, .ended)
        }
        XCTAssertEqual(helper.logged, ["start", "eof"])
    }

    /// Not async, like the app's termination handler.
    @MainActor
    private static func quit(_ client: BatterySessionClient) {
        XCTAssertTrue(Thread.isMainThread)
        client.stopForQuit()
    }

    func testHelperThatIsSlowToExitIsLeftRunning() async throws {
        let helper = try standIn("echo ready; while read -r line; do echo ok; done; log closing; sleep 1; log restored")
        let client = helper.client(closeLimit: 0.2)
        try await client.send(.dischargeOff)
        await client.stop()
        XCTAssertFalse(helper.logged.contains("restored"))
        await waitUntil("restore") { helper.logged.contains("restored") }
    }

    // MARK: Whether closing restored the machine

    private enum Ending { case stop, quit }

    /// What closing an open session says about a helper that does `ending` once its input has closed.
    private func closing(
        _ ending: Ending, after script: String, closeLimit: TimeInterval = 5
    ) async throws -> Bool {
        let client = try standIn("\(Self.obedient)\n\(script)").client(closeLimit: closeLimit)
        try await client.send(.dischargeOff)
        switch ending {
        case .stop: return await client.stop()
        case .quit: return client.stopForQuit()
        }
    }

    func testClosingSaysWhetherTheHelperRestored() async throws {
        for ending in [Ending.stop, .quit] {
            let restored = try await closing(ending, after: "exit 0")
            XCTAssertTrue(restored, "\(ending)")
            let failed = try await closing(ending, after: "exit 1")
            XCTAssertFalse(failed, "\(ending)")
            let signalled = try await closing(ending, after: "kill -9 $$")
            XCTAssertFalse(signalled, "\(ending)")
            let late = try await closing(ending, after: "sleep 0.6; exit 0", closeLimit: 0.1)
            XCTAssertFalse(late, "\(ending)")
        }
    }

    func testClosingWithoutASessionHasNothingToRestore() async throws {
        let unused = try standIn(Self.obedient).client()
        let stopped = await unused.stop()
        XCTAssertTrue(stopped)
        XCTAssertTrue(unused.stopForQuit())
        // This one never opened, so it changed nothing, whatever its exit code.
        let busy = try standIn("exit 75").client()
        await assertThrows(.busy) { try await busy.send(.ping) }
        let afterBusy = await busy.stop()
        XCTAssertTrue(afterBusy)
    }

    func testStopAfterASessionThatEndedByItself() async throws {
        for (code, restored) in [("0", true), ("1", false)] {
            let client = try standIn("echo ready; read -r line; echo ok; exit \(code)").client()
            let events = EventReader(client)
            try await client.send(.dischargeOff)
            await waitUntil("end") { events.soFar == [.ended] }
            let result = await client.stop()
            XCTAssertEqual(result, restored, "exit \(code)")
        }
    }

    func testStopKeepsSayingNoUntilASlowHelperHasRestored() async throws {
        let helper = try standIn("\(Self.obedient)\nwhile [ ! -e \"$0.go\" ]; do sleep 0.02; done; exit 0")
        let client = helper.client(closeLimit: 0.1)
        try await client.send(.dischargeOff)
        for _ in 0..<2 {
            let restored = await client.stop()
            XCTAssertFalse(restored)
        }
        FileManager.default.createFile(atPath: helper.path + ".go", contents: nil)
        var restored = false
        for _ in 0..<200 where !restored {
            try await Task.sleep(nanoseconds: 10_000_000)
            restored = await client.stop()
        }
        XCTAssertTrue(restored)
    }

    func testReleasingTheClientClosesStdin() async throws {
        let helper = try standIn(Self.obedient)
        var client: BatterySessionClient? = helper.client(pingInterval: 0.05)
        let isReleased = { [weak client] in client == nil }
        try await client!.send(.dischargeOff)
        client = nil
        await waitUntil("closed input") { helper.logged.last == "eof" }
        XCTAssertTrue(isReleased())
    }

    func testOtherChildProcessesDoNotHoldStdinOpen() async throws {
        let helper = try standIn(Self.obedient)
        let client = helper.client()
        try await client.send(.dischargeOff)
        // A plain spawn hands down every descriptor that is not close-on-exec.
        var other: pid_t = 0
        let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { arguments.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&other, "/bin/sleep", nil, nil, arguments, environ), 0)
        defer {
            kill(other, SIGKILL)
            waitpid(other, nil, 0)
        }
        await client.stop()
        XCTAssertEqual(helper.logged.last, "eof")
    }
}
