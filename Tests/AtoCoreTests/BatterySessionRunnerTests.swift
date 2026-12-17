import AtoFanControlKit
import SMCKit
import XCTest

/// What happened, in order, from any thread.
private final class EventLog {
    private let condition = NSCondition()
    private var recorded: [String] = []

    var events: [String] {
        condition.lock()
        defer { condition.unlock() }
        return recorded
    }

    func add(_ event: String) {
        condition.lock()
        recorded.append(event)
        condition.broadcast()
        condition.unlock()
    }

    /// False when `event` did not happen in time.
    func wait(for event: String, seconds: TimeInterval = 3) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        condition.lock()
        defer { condition.unlock() }
        while !recorded.contains(event) {
            guard condition.wait(until: deadline) else { return recorded.contains(event) }
        }
        return true
    }
}

private final class FakeMachine: BatterySessionHardware {
    private struct Boom: Error {}

    let log: EventLog
    private let lock = NSLock()
    private var percent = 90
    private var restoreWorks = true
    private var inhibitDelay: useconds_t = 0

    init(log: EventLog) {
        self.log = log
    }

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func setPercent(_ value: Int) { locked { percent = value } }
    func breakRestore() { locked { restoreWorks = false } }
    func slowDownInhibit(microseconds: useconds_t) { locked { inhibitDelay = microseconds } }

    func setAdapterCut(_ cut: Bool) throws {
        if !cut && !locked({ restoreWorks }) {
            log.add("restore failed")
            throw Boom()
        }
        log.add(cut ? "adapter cut" : "adapter on")
    }

    func setChargeInhibited(_ on: Bool) throws {
        usleep(locked { inhibitDelay })
        log.add("inhibit \(on)")
    }

    func setChargeCap(_ percent: Int) throws { log.add("cap \(percent)") }
    func setHardware80(_ on: Bool) throws { log.add("hardware-80 \(on)") }
    func setLED(_ led: MagSafeLED) throws { log.add("led \(led.rawValue)") }
    func setSleepDisabled(_ on: Bool) throws { log.add("sleep-disabled \(on)") }
    var isSleepDisabled: Bool? { false }
    var batteryPercent: Int? { locked { percent } }
    var isLidClosed: Bool { false }
}

/// The two ends of a pipe. The end a session uses is never closed: its threads outlive the test, and
/// would otherwise read from or write to whatever reuses the number.
private struct TestPipe {
    let readEnd: Int32
    let writeEnd: Int32

    init(readEnd: Int32, writeEnd: Int32) {
        self.readEnd = readEnd
        self.writeEnd = writeEnd
    }

    init() throws {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw POSIXError(.EMFILE) }
        readEnd = ends[0]
        writeEnd = ends[1]
    }

    /// Leaves no room, as when another process shares the pipe and nobody reads it.
    func fill() {
        let flags = fcntl(writeEnd, F_GETFL)
        _ = fcntl(writeEnd, F_SETFL, flags | O_NONBLOCK)
        for size in [4096, 1] {
            let block = [UInt8](repeating: 0x23, count: size)
            while write(writeEnd, block, size) > 0 {}
        }
        _ = fcntl(writeEnd, F_SETFL, flags)
    }
}

private func sendText(_ text: String, to descriptor: Int32) {
    let bytes = Array(text.utf8)
    XCTAssertEqual(write(descriptor, bytes, bytes.count), bytes.count)
}

/// One line without its newline, or nil when none came in time.
private func readLine(from descriptor: Int32, seconds: TimeInterval = 3) -> String? {
    let deadline = Date(timeIntervalSinceNow: seconds)
    var line: [UInt8] = []
    while true {
        var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let left = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
        var byte: UInt8 = 0
        guard poll(&ready, 1, left) > 0, read(descriptor, &byte, 1) == 1 else { return nil }
        if byte == 0x0A { return String(decoding: line, as: UTF8.self) }
        line.append(byte)
    }
}

/// Saves and puts back how this process handles the signals a session takes over.
private final class SignalHandling {
    private var saved: [(Int32, sigaction)] = []

    init() {
        for number in BatterySessionRunner.handledSignals {
            var action = sigaction()
            sigaction(number, nil, &action)
            saved.append((number, action))
        }
        // The tests write to pipes a session may already have left.
        signal(SIGPIPE, SIG_IGN)
    }

    func restore() {
        for (number, action) in saved {
            var action = action
            sigaction(number, &action, nil)
        }
    }
}

/// A session inside the test process, on fake hardware, pipes and power events.
private final class SessionUnderTest {
    static let willSleep: UInt32 = 0xE000_0280
    static let canSleep: UInt32 = 0xE000_0270
    static let hasPoweredOn: UInt32 = 0xE000_0300

    let log = EventLog()
    let machine: FakeMachine
    let commands: TestPipe
    let replies: TestPipe
    private var runner: BatterySessionRunner!
    private let lock = NSLock()
    private var now: TimeInterval = 1000
    private var deliver: ((UInt32) -> Void)?

    init(lockPath: String, input: Int32? = nil, powerEventsAvailable: Bool = true) throws {
        machine = FakeMachine(log: log)
        commands = try TestPipe()
        replies = try TestPipe()
        let log = self.log
        runner = BatterySessionRunner(
            hardware: machine,
            lockPath: lockPath,
            input: input ?? commands.readEnd,
            output: replies.writeEnd,
            tickInterval: .milliseconds(20),
            outputPatience: .milliseconds(100),
            pauseBetweenRestores: {},
            awakeSeconds: { [unowned self] in
                self.lock.lock()
                defer { self.lock.unlock() }
                return self.now
            },
            registerForPowerEvents: { [unowned self] queue, handler in
                guard powerEventsAvailable else { return false }
                self.deliver = { message in
                    queue.async { handler(message) { log.add("power change allowed") } }
                }
                return true
            },
            exitProcess: { code in
                log.add("exit \(code)")
                // Holds the session queue like a process that is gone, so nothing more can happen on it.
                while true { sleep(1000) }
            }
        )
        // The session's threads never end, so what they use must not go away either.
        _ = Unmanaged.passRetained(self)
    }

    func start() throws { try runner.start() }

    func advanceClock(by seconds: TimeInterval) {
        lock.lock()
        now += seconds
        lock.unlock()
    }

    func deliverPowerMessage(_ message: UInt32) { deliver?(message) }

    func reply() -> String? { readLine(from: replies.readEnd) }

    func startDischarging() throws {
        try start()
        XCTAssertEqual(reply(), "ready")
        sendText("discharge-on 50\n", to: commands.writeEnd)
        XCTAssertEqual(reply(), "ok")
        XCTAssertEqual(log.events, ["adapter cut"])
    }
}

final class BatterySessionRunnerTests: XCTestCase {
    private var directory: URL!
    private var signalHandling: SignalHandling!
    private var lockPath: String { directory.appendingPathComponent("session.lock").path }

    override func setUpWithError() throws {
        signalHandling = SignalHandling()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("atobar-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        signalHandling.restore()
        try FileManager.default.removeItem(at: directory)
    }

    // MARK: Ways out

    func testClosedInputRestoresAndExits0() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        try session.startDischarging()
        close(session.commands.writeEnd)
        XCTAssertTrue(session.log.wait(for: "exit 0"))
        XCTAssertEqual(session.log.events, ["adapter cut", "adapter on", "exit 0"])
    }

    func testReadErrorEndsTheSessionLikeAClosedInput() throws {
        let unreadable = open("/dev/null", O_WRONLY)
        let session = try SessionUnderTest(lockPath: lockPath, input: unreadable)
        try session.start()
        XCTAssertTrue(session.log.wait(for: "exit 0"))
    }

    func testSilencePastTheLimitRestoresAndExits() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        try session.startDischarging()
        session.advanceClock(by: 31)
        XCTAssertTrue(session.log.wait(for: "exit 0"))
        XCTAssertEqual(session.log.events, ["adapter cut", "adapter on", "exit 0"])
    }

    func testFailedRestoreExits1() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        try session.startDischarging()
        session.machine.breakRestore()
        close(session.commands.writeEnd)
        XCTAssertTrue(session.log.wait(for: "exit 1"))
        XCTAssertFalse(session.log.events.contains("adapter on"))
    }

    // MARK: Output

    func testUnreadOutputStopsNeitherTheFloorCheckNorTheRestore() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        session.replies.fill()
        try session.start()
        sendText("charge-inhibit on\ndischarge-on 50\n", to: session.commands.writeEnd)
        XCTAssertTrue(session.log.wait(for: "adapter cut"))
        session.machine.setPercent(50)
        XCTAssertTrue(session.log.wait(for: "adapter on"), "the floor check is stuck")
        close(session.commands.writeEnd)
        XCTAssertTrue(session.log.wait(for: "exit 0"), "the exit is stuck")
        XCTAssertEqual(session.log.events, ["inhibit true", "adapter cut", "adapter on", "inhibit false", "exit 0"])
    }

    func testClosedOutputStopsNeitherTheFloorCheckNorTheRestore() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        try session.startDischarging()
        close(session.replies.readEnd)
        sendText("charge-inhibit on\n", to: session.commands.writeEnd)
        XCTAssertTrue(session.log.wait(for: "inhibit true"))
        session.machine.setPercent(50)
        XCTAssertTrue(session.log.wait(for: "adapter on"))
        close(session.commands.writeEnd)
        XCTAssertTrue(session.log.wait(for: "exit 0"))
        XCTAssertEqual(session.log.events, ["adapter cut", "inhibit true", "adapter on", "inhibit false", "exit 0"])
    }

    /// A pipe can look writable and still block: another process may fill it between the check and the
    /// write. A line longer than the room left has the same effect every time.
    func testSendReturnsWhileTheWriteIsBlocked() throws {
        let pipe = try TestPipe()
        pipe.fill()
        var room = [UInt8](repeating: 0, count: 1024)
        XCTAssertEqual(read(pipe.readEnd, &room, room.count), room.count)
        let output = SessionOutput(descriptor: pipe.writeEnd)
        let log = EventLog()
        Thread.detachNewThread {
            output.send(String(repeating: "x", count: 4096))
            log.add("sent")
            output.flush(within: .milliseconds(50))
            log.add("flushed")
        }
        XCTAssertTrue(log.wait(for: "sent"))
        XCTAssertTrue(log.wait(for: "flushed"))
    }

    func testOutputNobodyReadsIsBoundedAndDroppedForGood() throws {
        let pipe = try TestPipe()
        pipe.fill()
        let output = SessionOutput(descriptor: pipe.writeEnd)
        let sent = 10_000
        let log = EventLog()
        Thread.detachNewThread {
            for number in 0..<sent { output.send("line \(number)") }
            log.add("sent")
        }
        guard log.wait(for: "sent") else { return XCTFail("the caller is stuck") }

        // The reader comes back: it gets an unbroken start, and nothing sent after the first drop.
        let first = readLine(from: pipe.readEnd)
        XCTAssertEqual(first?.drop { $0 == "#" }, "line 0")
        var lines = 1
        while let line = readLine(from: pipe.readEnd, seconds: 0.2) {
            XCTAssertEqual(line, "line \(lines)")
            lines += 1
        }
        XCTAssertLessThan(lines, sent)
        XCTAssertLessThanOrEqual(lines * "line 0\n".utf8.count, SessionOutput.maxWaitingBytes)
        output.send("late")
        XCTAssertNil(readLine(from: pipe.readEnd, seconds: 0.1))
    }

    // MARK: Start

    func testSecondSessionIsRefused() throws {
        let first = try SessionUnderTest(lockPath: lockPath)
        try first.start()
        XCTAssertEqual(first.reply(), "ready")
        let second = try SessionUnderTest(lockPath: lockPath)
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual((error as? SessionStartFailure)?.exitCode, 75)
        }
        XCTAssertNil(readLine(from: second.replies.readEnd, seconds: 0.1))
        XCTAssertEqual(second.log.events, [])
    }

    func testLockThatIsALinkIsRefused() throws {
        let target = directory.appendingPathComponent("target").path
        try FileManager.default.createSymbolicLink(atPath: lockPath, withDestinationPath: target)
        XCTAssertThrowsError(try SessionUnderTest(lockPath: lockPath).start()) { error in
            XCTAssertEqual((error as? SessionStartFailure)?.exitCode, 1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target))
    }

    func testFailedPowerRegistrationDoesNotStart() throws {
        let session = try SessionUnderTest(lockPath: lockPath, powerEventsAvailable: false)
        sendText("discharge-on 50\n", to: session.commands.writeEnd)
        XCTAssertThrowsError(try session.start()) { error in
            XCTAssertEqual((error as? SessionStartFailure)?.exitCode, 1)
        }
        XCTAssertNil(readLine(from: session.replies.readEnd, seconds: 0.1))
        XCTAssertEqual(session.log.events, [])
    }

    // MARK: Power

    func testWillSleepRestoresBeforeThePowerChangeIsAllowed() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        try session.startDischarging()
        session.deliverPowerMessage(SessionUnderTest.willSleep)
        XCTAssertEqual(session.reply(), "event sleep")
        XCTAssertTrue(session.log.wait(for: "power change allowed"))
        XCTAssertEqual(session.log.events, ["adapter cut", "adapter on", "power change allowed"])

        sendText("discharge-on 50\n", to: session.commands.writeEnd)
        XCTAssertEqual(session.reply(), "error sleep")
        session.deliverPowerMessage(SessionUnderTest.hasPoweredOn)
        sendText("discharge-on 50\n", to: session.commands.writeEnd)
        XCTAssertEqual(session.reply(), "ok")
    }

    func testPowerChangeIsAllowedEvenIfTheRestoreFails() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        try session.startDischarging()
        session.machine.breakRestore()
        session.deliverPowerMessage(SessionUnderTest.willSleep)
        XCTAssertTrue(session.log.wait(for: "power change allowed"))
        XCTAssertTrue(session.log.events.contains("restore failed"))
    }

    func testCanSleepIsAllowedWithoutARestore() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        try session.startDischarging()
        session.deliverPowerMessage(SessionUnderTest.canSleep)
        XCTAssertTrue(session.log.wait(for: "power change allowed"))
        XCTAssertEqual(session.log.events, ["adapter cut", "power change allowed"])
    }

    func testWillSleepGetsInBetweenSlowCommandsSentTogether() throws {
        let session = try SessionUnderTest(lockPath: lockPath)
        session.machine.slowDownInhibit(microseconds: 50_000)
        try session.startDischarging()
        // Ten commands that arrive in one read and take half a second.
        sendText(String(repeating: "charge-inhibit on\n", count: 10), to: session.commands.writeEnd)
        XCTAssertTrue(session.log.wait(for: "inhibit true"))
        session.deliverPowerMessage(SessionUnderTest.willSleep)
        XCTAssertTrue(session.log.wait(for: "power change allowed"))
        XCTAssertLessThan(session.log.events.filter { $0 == "inhibit true" }.count, 5)
        // The rest still runs, in order.
        for _ in 0..<11 { XCTAssertNotNil(session.reply()) }
        XCTAssertEqual(session.log.events.filter { $0 == "inhibit true" }.count, 10)
    }

    // MARK: Sleep setting

    func testSleepSettingWaitsUntilTheSystemTookIt() throws {
        var reads = 0
        var written: [Bool] = []
        let setting = SleepSetting(
            write: { written.append($0) },
            read: {
                reads += 1
                return reads < 4
            }
        )
        try setting.set(false)
        XCTAssertEqual(written, [false])
        XCTAssertEqual(reads, 4)
    }

    func testSleepSettingThatNeverMatchesThrows() {
        let readings: [Bool?] = [true, nil]
        for reading in readings {
            let setting = SleepSetting(write: { _ in }, read: { reading }, confirmationLimit: 0.1)
            XCTAssertThrowsError(try setting.set(false), "\(String(describing: reading))") { error in
                XCTAssertEqual(error as? SleepSetting.Failure, .notConfirmed)
            }
        }
    }

    func testRefusedSleepSettingThrowsEvenIfTheValueAlreadyMatches() {
        let setting = SleepSetting(write: { _ in throw SleepSetting.Failure.refused }, read: { false })
        XCTAssertThrowsError(try setting.set(false)) { error in
            XCTAssertEqual(error as? SleepSetting.Failure, .refused)
        }
    }

    // MARK: Signals, in a process of its own

    /// A session in another process, with the real exit and real signals but fake hardware.
    private final class Host {
        let process = Process()
        let commands = Pipe()
        let replies = Pipe()
        private let calls = Pipe()

        init(_ arguments: [String], fullOutput: Bool = false) throws {
            process.executableURL = Bundle(for: BatterySessionRunnerTests.self).bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent("BatterySessionTestHost")
            process.arguments = arguments
            process.standardInput = commands
            process.standardOutput = replies
            process.standardError = calls
            if fullOutput {
                let end = replies.fileHandleForWriting.fileDescriptor
                TestPipe(readEnd: replies.fileHandleForReading.fileDescriptor, writeEnd: end).fill()
            }
            try process.run()
        }

        func send(_ text: String) {
            sendText(text, to: commands.fileHandleForWriting.fileDescriptor)
        }

        func reply() -> String? { readLine(from: replies.fileHandleForReading.fileDescriptor) }
        func call() -> String? { readLine(from: calls.fileHandleForReading.fileDescriptor) }
        func raise(_ number: Int32) { kill(process.processIdentifier, number) }

        /// Exit code, or nil when the process died from a signal or did not end in time.
        func exitCode(seconds: TimeInterval = 3) -> Int32? {
            let deadline = Date(timeIntervalSinceNow: seconds)
            while process.isRunning && Date() < deadline { usleep(5_000) }
            guard !process.isRunning else {
                raise(SIGKILL)
                process.waitUntilExit()
                return nil
            }
            return process.terminationReason == .exit ? process.terminationStatus : nil
        }
    }

    private func dischargingHost(_ arguments: String...) throws -> Host {
        let host = try Host([lockPath] + arguments)
        XCTAssertEqual(host.reply(), "ready")
        host.send("discharge-on 50\n")
        XCTAssertEqual(host.reply(), "ok")
        XCTAssertEqual(host.call(), "adapter cut")
        return host
    }

    func testEveryEndingSignalRestoresAndExits0() throws {
        let signals = [
            SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGXCPU, SIGALRM, SIGVTALRM, SIGPROF, SIGUSR1, SIGUSR2
        ]
        for number in signals {
            let host = try dischargingHost()
            host.raise(number)
            XCTAssertEqual(host.call(), "adapter on", "signal \(number)")
            XCTAssertEqual(host.exitCode(), 0, "signal \(number)")
        }
    }

    func testSignalsDuringTheRestoreDoNotCutItShort() throws {
        let host = try dischargingHost("slow-restore")
        host.raise(SIGTERM)
        XCTAssertEqual(host.call(), "restoring")
        for number in [SIGTERM, SIGINT, SIGQUIT, SIGHUP] { host.raise(number) }
        XCTAssertEqual(host.call(), "adapter on")
        XCTAssertEqual(host.exitCode(), 0)
        XCTAssertNil(host.call())
    }

    func testStopAndWriteSignalsAreIgnored() throws {
        let host = try dischargingHost()
        for number in [SIGTSTP, SIGTTIN, SIGTTOU, SIGPIPE, SIGXFSZ] {
            host.raise(number)
            host.send("ping\n")
            XCTAssertEqual(host.reply(), "ok", "signal \(number)")
        }
        host.commands.fileHandleForWriting.closeFile()
        XCTAssertEqual(host.call(), "adapter on")
        XCTAssertEqual(host.exitCode(), 0)
    }

    func testProcessRestoresAndExitsWhileAWriteIsStuck() throws {
        let host = try Host([lockPath], fullOutput: true)
        host.send("discharge-on 50\n")
        XCTAssertEqual(host.call(), "adapter cut")
        host.raise(SIGTERM)
        XCTAssertEqual(host.call(), "adapter on")
        XCTAssertEqual(host.exitCode(), 0)
    }
}
