import Foundation
import SMCKit

/// What a session reports without being asked.
///
/// `floor`, `lid` and `sleep` only mean that the helper stopped the discharge on its own. They do not
/// say that the adapter is back on: if that write failed, the helper is still retrying it.
public enum BatterySessionEvent: Equatable, Sendable {
    case floor, lid, sleep
    /// An open session is over although nobody called `stop`. A session that never opened does not
    /// report this, because the `open` that tried to start it throws the reason.
    case ended
}

/// One run of the helper. What a session changed is undone by that session, or by `battery-restore`; the
/// answer of another one says nothing about it.
public struct BatterySessionID: Hashable, Sendable {
    private let number: Int
    public init(_ number: Int) { self.number = number }
}

/// An event and the session it came from, which may be over by the time somebody reads this.
public struct BatterySessionReport: Equatable, Sendable {
    public let session: BatterySessionID
    public let event: BatterySessionEvent

    public init(session: BatterySessionID, event: BatterySessionEvent) {
        self.session = session
        self.event = event
    }
}

/// Why the helper refused a command.
public enum BatteryRefusal: Equatable, Sendable {
    /// The Mac is going to sleep, or the helper has not heard yet that it woke up.
    case sleep
    /// The lid is closed and `clamshell-sleep on` was not sent.
    case lid
    /// The charge is at or below the floor, or cannot be read.
    case floor
    /// The number is outside the range the helper accepts.
    case range
    /// This Mac lacks the key.
    case unsupported
    /// The change was tried and did not work.
    case failed
    /// Anything else the helper said.
    case other(String)

    init(_ text: String) {
        switch text {
        case "sleep": self = .sleep
        case "lid": self = .lid
        case "floor": self = .floor
        case "range": self = .range
        case "unsupported": self = .unsupported
        case "failed": self = .failed
        default: self = .other(text)
        }
    }
}

public enum BatterySessionError: Error, Equatable {
    /// There is no executable file where the helper belongs.
    case notInstalled
    /// Another session holds the helper's lock.
    case busy
    /// The helper, or `sudo`, gave up before it was ready. Carries what it said.
    case startFailed(String)
    /// The helper answered `error` with this reason. The session goes on.
    case refused(BatteryRefusal)
    case timedOut
    /// The session ended before this command was answered. It may or may not have been carried out.
    case ended
}

/// The battery session calls the app needs, so tests can use a recording fake.
public protocol BatterySessionControlling: Sendable {
    /// The session that is open now, or a new one.
    func open() async throws -> BatterySessionID
    /// Sends one command and returns once the helper has carried it out. Never opens a session: when `session`
    /// is over, whether or not another one is open, this throws `.ended` and nothing is sent.
    func send(_ command: BatteryCommand, in session: BatterySessionID) async throws
    /// Closes the session, which makes the helper restore everything. Waits up to 5 s for it to finish.
    ///
    /// A later `open` starts a new session, and one that another task has only just called may arrive later
    /// too. So a caller that wants the session to stay closed must first finish what it has begun.
    ///
    /// True speaks only for the last session that opened: its helper has exited with 0, so what that session
    /// changed is put back, also when it ended by itself. Also true when none has opened yet. It says nothing
    /// about an earlier session.
    ///
    /// After false, keep the recovery marker. The answer stays false until a helper exits with 0, so putting
    /// the machine back some other way does not change it, and only the result of that other way counts.
    @discardableResult
    func stop() async -> Bool
    /// Closes the session like `stop`, but for good and blocking the calling thread. Every call the
    /// helper has not answered by then, and every later one, throws `.ended`. Returns what `stop` does.
    @discardableResult
    func stopForQuit() -> Bool
    /// Says that whoever owns the session is still working. Call it from what could hang, at least every 20 s
    /// awake: without it the session falls silent 25 s after the last call or `send`, and the helper then
    /// ends it and restores everything. Never opens a session.
    func keepAlive()
    /// One stream for a single consumer.
    var events: AsyncStream<BatterySessionReport> { get }
}

/// Runs `atobar-fanctl battery-session` through `sudo -n` and talks to it over its standard streams.
///
/// The helper restores the machine as soon as its input closes. This process holds the only write end of
/// that pipe, so any end of the app, even a crash, undoes what the session changed.
///
/// An app that hangs keeps its pipe, and this client would go on without it. So it pings only while its
/// caller renews the session, and leaves the rest to the helper's own limit of 30 s without a line.
///
/// All state lives on one serial queue, and nothing on it blocks: writes fail rather than wait, and the
/// helper's exit is collected elsewhere. So `stopForQuit` can wait for that queue from the main thread.
/// Every time limit counts awake time only, because the helper does not run while the Mac sleeps either.
public final class BatterySessionClient: BatterySessionControlling, @unchecked Sendable {
    private enum State {
        case closed
        /// Started, but `ready` has not come yet.
        case starting(HelperProcess)
        case open(HelperProcess)
        /// Its input is closed and it is restoring. A new session would find the lock taken, so commands wait.
        case closing(HelperProcess)
    }

    private struct Request {
        let command: BatteryCommand
        /// Nil for the client's own pings.
        let caller: CheckedContinuation<Void, Error>?
    }

    /// The helper's exit code when another session is running.
    private static let busyExitCode: Int32 = 75
    private static let generalStartFailure = "The battery helper did not start."

    public let events: AsyncStream<BatterySessionReport>
    private let eventSink: AsyncStream<BatterySessionReport>.Continuation

    private let command: [String]
    private let helperPath: String
    private let pingInterval: TimeInterval
    private let replyTimeout: TimeInterval
    private let closeLimit: TimeInterval
    private let renewalLimit: TimeInterval

    // Quitting waits for this queue, so it runs at the priority of something the user waits for.
    private let queue = DispatchQueue(label: "app.atolab.bar.battery-session-client", qos: .userInitiated)
    private var state = State.closed
    /// The last session that opened, until its helper has exited with 0. That exit code is the only word
    /// that everything was put back; until `ready` nothing is sent, so nothing can have changed.
    private var unrestored: HelperProcess?
    /// Set for good by `stopForQuit`: a command still on its way must not open a session in an app that
    /// is about to be gone.
    private var isQuitting = false
    private var lastID = 0
    /// Wait for a session to open, oldest first.
    private var openers: [CheckedContinuation<BatterySessionID, Error>] = []
    /// For the open session and not sent yet, oldest first.
    private var waiting: [Request] = []
    /// Sent and not answered. Never more than one, because replies do not say what they answer.
    private var inFlight: Request?
    private var lastSentAt = DispatchTime.now()
    /// When the caller last showed that it is not hanging. The client's own pings do not count.
    private var lastRenewedAt = DispatchTime.now()
    /// Runs while `ready` or a reply is due.
    private var replyTimer: DispatchSourceTimer?
    /// Nil while a command is on its way, and once the session has gone silent for want of a renewal.
    private var pingTimer: DispatchSourceTimer?
    private var closeTimer: DispatchSourceTimer?
    private var closeObservers: [() -> Void] = []

    /// `helperPath` is only checked for an executable file; `command` is what runs.
    public convenience init(
        command: [String] = ["/usr/bin/sudo", "-n", FanHelperInstaller.helperPath, "battery-session"],
        helperPath: String = FanHelperInstaller.helperPath,
        pingInterval: TimeInterval = 10,
        replyTimeout: TimeInterval = 5
    ) {
        self.init(
            command: command, helperPath: helperPath,
            pingInterval: pingInterval, replyTimeout: replyTimeout, closeLimit: 5
        )
    }

    /// `closeLimit`: how long closing waits for the helper to exit. `renewalLimit`: how old the last renewal
    /// may be for a ping, in awake seconds. Only tests change them.
    init(
        command: [String], helperPath: String,
        pingInterval: TimeInterval, replyTimeout: TimeInterval, closeLimit: TimeInterval,
        renewalLimit: TimeInterval = 25
    ) {
        self.command = command
        self.helperPath = helperPath
        self.pingInterval = pingInterval
        self.replyTimeout = replyTimeout
        self.closeLimit = closeLimit
        self.renewalLimit = renewalLimit
        (events, eventSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
    }

    deinit {
        eventSink.finish()
        switch state {
        case .starting(let process), .open(let process):
            // On the queue, where the process may be handling its exit right now.
            queue.async { process.closeInput() }
        case .closed, .closing:
            break
        }
    }

    // MARK: Calls

    public func open() async throws -> BatterySessionID {
        try await withCheckedThrowingContinuation { caller in
            queue.async {
                guard !self.isQuitting else { return caller.resume(throwing: BatterySessionError.ended) }
                self.openers.append(caller)
                self.advance()
            }
        }
    }

    /// Commands are sent one at a time, in the order of the calls. A command is never sent twice, and
    /// cancelling the task that waits for it does not take it back.
    public func send(_ command: BatteryCommand, in session: BatterySessionID) async throws {
        try await withCheckedThrowingContinuation { (caller: CheckedContinuation<Void, Error>) in
            queue.async {
                guard case .open(let process) = self.state, process.id == session else {
                    return caller.resume(throwing: BatterySessionError.ended)
                }
                self.lastRenewedAt = .now()
                self.waiting.append(Request(command: command, caller: caller))
                self.advance()
            }
        }
    }

    @discardableResult
    public func stop() async -> Bool {
        await withCheckedContinuation { (caller: CheckedContinuation<Bool, Never>) in
            queue.async { self.close { caller.resume(returning: self.unrestored == nil) } }
        }
    }

    @discardableResult
    public func stopForQuit() -> Bool {
        let closed = DispatchSemaphore(value: 0)
        queue.sync {
            isQuitting = true
            close { closed.signal() }
        }
        _ = closed.wait(timeout: .now() + closeLimit)
        return queue.sync { unrestored == nil }
    }

    public func keepAlive() {
        queue.async {
            self.lastRenewedAt = .now()
            // Silent since the last renewal got too old: the helper may still be there.
            if case .open = self.state, self.inFlight == nil, self.pingTimer == nil { self.schedulePing() }
        }
    }

    /// Calls `done` once no session is left, or the helper has used up its time to exit.
    private func close(then done: @escaping () -> Void) {
        switch state {
        case .starting(let process), .open(let process): beginClosing(process)
        case .closed, .closing: break
        }
        failRequests(with: .ended)
        if case .closing = state {
            closeObservers.append(done)
        } else {
            done()
        }
    }

    // MARK: Session

    /// Does whatever the callers need next.
    private func advance() {
        switch state {
        case .closed:
            if !openers.isEmpty { start() }
        case .starting, .closing:
            break
        case .open(let process):
            let opened = openers
            openers = []
            opened.forEach { $0.resume(returning: process.id) }
            if inFlight == nil, !waiting.isEmpty { write(waiting.removeFirst(), to: process) }
        }
    }

    private func start() {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: helperPath, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: helperPath)
        else { return failRequests(with: .notInstalled) }
        do {
            lastID += 1
            state = .starting(try HelperProcess(
                id: BatterySessionID(lastID),
                command: command,
                queue: queue,
                onLine: { [weak self] in self?.receive($1, from: $0) },
                onExit: { [weak self] in self?.handleExit(of: $0, code: $1, message: $2) }
            ))
            awaitReply()
        } catch {
            let code = (error as? ChildProcessSpawn.Failure)?.code
            failRequests(with: .startFailed(code.map { String(cString: strerror($0)) } ?? Self.generalStartFailure))
        }
    }

    private func write(_ request: Request, to process: HelperProcess) {
        pingTimer?.cancel()
        pingTimer = nil
        inFlight = request
        lastSentAt = .now()
        if process.write(request.command.line) {
            awaitReply()
        } else {
            endSession(process, error: .ended)
        }
    }

    private func receive(_ line: String, from process: HelperProcess) {
        switch state {
        case .starting(let current) where current === process:
            guard line == "ready" else { return }
            replyTimer?.cancel()
            state = .open(process)
            unrestored = process
            lastRenewedAt = .now()
            advance()
        case .open(let current) where current === process:
            switch line {
            case "ok": finishRequest(.success(()), from: process)
            case "event floor": report(.floor, of: process)
            case "event lid": report(.lid, of: process)
            case "event sleep": report(.sleep, of: process)
            case _ where line.hasPrefix("error "):
                finishRequest(.failure(.refused(BatteryRefusal(String(line.dropFirst("error ".count))))), from: process)
            default: break
            }
        default:
            break
        }
    }

    private func finishRequest(_ result: Result<Void, BatterySessionError>, from process: HelperProcess) {
        guard let request = inFlight else { return }
        replyTimer?.cancel()
        inFlight = nil
        if let caller = request.caller {
            caller.resume(with: result.mapError { $0 as Error })
        } else if case .failure = result {
            // A helper that refuses a ping is not one this app can keep alive.
            return endSession(process, error: .ended)
        }
        if waiting.isEmpty {
            schedulePing()
        } else {
            advance()
        }
    }

    private func schedulePing() {
        pingTimer?.cancel()
        pingTimer = makeTimer(at: lastSentAt + pingInterval) { [weak self] in
            guard let self, case .open = self.state, self.inFlight == nil else { return }
            self.pingTimer = nil
            guard .now() <= self.lastRenewedAt + self.renewalLimit else { return }
            self.waiting.append(Request(command: .ping, caller: nil))
            self.advance()
        }
    }

    private func awaitReply() {
        replyTimer?.cancel()
        replyTimer = makeTimer(at: .now() + replyTimeout) { [weak self] in self?.handleReplyTimeout() }
    }

    private func handleReplyTimeout() {
        replyTimer = nil
        // The reply may have come in time and still be unread if this app was held up itself.
        switch state {
        case .starting(let process), .open(let process): process.readPendingOutput()
        case .closed, .closing: return
        }
        // A new timer means that the reply was there and the next command has been sent.
        guard replyTimer == nil else { return }
        switch state {
        case .starting(let process):
            beginClosing(process)
            failRequests(with: .timedOut, others: .ended)
        case .open(let process) where inFlight != nil:
            endSession(process, error: .timedOut)
        case .open, .closed, .closing:
            break
        }
    }

    private func handleExit(of process: HelperProcess, code: Int32?, message: String) {
        if code == 0, unrestored === process { unrestored = nil }
        switch state {
        case .starting(let current) where current === process:
            becomeClosed()
            // Everyone who waits here waits for this start, so they all get its reason.
            failRequests(with: code == Self.busyExitCode
                ? .busy
                : .startFailed(message.isEmpty ? Self.generalStartFailure : message))
        case .open(let current) where current === process:
            becomeClosed()
            report(.ended, of: process)
            failRequests(with: .ended)
        case .closing(let current) where current === process:
            becomeClosed()
            advance()
        default:
            // It outlived its time limit, and nobody waits for it any more.
            break
        }
    }

    // MARK: Ending

    /// Ends an open session that went wrong. `error` goes to the command in flight.
    private func endSession(_ process: HelperProcess, error: BatterySessionError) {
        beginClosing(process)
        report(.ended, of: process)
        failRequests(with: error, others: .ended)
    }

    private func report(_ event: BatterySessionEvent, of process: HelperProcess) {
        eventSink.yield(BatterySessionReport(session: process.id, event: event))
    }

    /// The helper is never killed, not even when it takes too long: it is putting the machine back. It is
    /// left running then, and `HelperProcess` still collects its exit.
    private func beginClosing(_ process: HelperProcess) {
        cancelTimers()
        state = .closing(process)
        process.closeInput()
        closeTimer = makeTimer(at: .now() + closeLimit) { [weak self] in
            self?.becomeClosed()
            self?.advance()
        }
    }

    private func becomeClosed() {
        cancelTimers()
        state = .closed
        let observers = closeObservers
        closeObservers = []
        observers.forEach { $0() }
    }

    private func cancelTimers() {
        for timer in [replyTimer, pingTimer, closeTimer] { timer?.cancel() }
        (replyTimer, pingTimer, closeTimer) = (nil, nil, nil)
    }

    /// Fails the command in flight, all waiting ones and everyone who waits for a session. The oldest gets
    /// `first`; the rest get `others`, or the same error when that is nil.
    private func failRequests(with first: BatterySessionError, others: BatterySessionError? = nil) {
        let requests = (inFlight.map { [$0] } ?? []) + waiting
        let failures = requests.map { request in { request.caller?.resume(throwing: $0) } }
            + openers.map { opener in { opener.resume(throwing: $0) } } as [(BatterySessionError) -> Void]
        inFlight = nil
        waiting = []
        openers = []
        for (index, fail) in failures.enumerated() { fail(index == 0 ? first : others ?? first) }
    }

    /// `DispatchTime` stops while the Mac sleeps. Strict, because a ping that App Nap holds back for
    /// 30 s would end the session.
    private func makeTimer(at time: DispatchTime, _ handler: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: time)
        timer.setEventHandler(handler: handler)
        timer.activate()
        return timer
    }
}

// MARK: - Process

/// One run of the helper. Everything but `init` happens on `queue`, and both callbacks come on it.
///
/// It keeps itself alive until the helper has exited, so the exit is collected and the output is read to
/// the end even when the client is gone or has given up waiting.
private final class HelperProcess {
    /// Longer than any line the helper prints. The rest of a longer one is dropped.
    private static let maxLineBytes = 256
    private static let maxErrorBytes = 4096

    let id: BatterySessionID
    private let queue: DispatchQueue
    private let onLine: (HelperProcess, String) -> Void
    private let onExit: (HelperProcess, Int32?, String) -> Void
    /// Negative once closed.
    private var input: Int32
    private var output: PipeReader?
    private var errors: PipeReader?
    private var line: [UInt8] = []
    private var lineIsTooLong = false
    /// The newest part of what the helper wrote to stderr: the reason for an exit comes last.
    private var errorText: [UInt8] = []

    /// `onExit` gets the exit code, nil after a signal, and the text from stderr.
    init(
        id: BatterySessionID,
        command: [String],
        queue: DispatchQueue,
        onLine: @escaping (HelperProcess, String) -> Void,
        onExit: @escaping (HelperProcess, Int32?, String) -> Void
    ) throws {
        self.id = id
        self.queue = queue
        self.onLine = onLine
        self.onExit = onExit

        var opened: [Int32] = []
        func makePipe() throws -> (readEnd: Int32, writeEnd: Int32) {
            var ends: [Int32] = [0, 0]
            guard pipe(&ends) == 0 else { throw ChildProcessSpawn.Failure(code: errno) }
            // At once: another process that inherits the write end of the input would keep the helper from
            // noticing that this app is gone.
            for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            opened += ends
            return (ends[0], ends[1])
        }

        let child: pid_t
        let readEnds: (output: Int32, errors: Int32)
        do {
            let (childInput, ownInput) = try makePipe()
            let (ownOutput, childOutput) = try makePipe()
            let (ownErrors, childErrors) = try makePipe()
            guard let path = command.first else { throw ChildProcessSpawn.Failure(code: EINVAL) }
            // A session of its own: launchd ends what is left of an app's process group once the app is
            // gone, and the helper must outlive the app to restore the machine.
            child = try ChildProcessSpawn.start(
                path: path, arguments: Array(command.dropFirst()),
                input: childInput, output: childOutput, errors: childErrors,
                separation: .session
            )
            for end in [childInput, childOutput, childErrors] { close(end) }
            for end in [ownInput, ownOutput, ownErrors] { _ = fcntl(end, F_SETFL, fcntl(end, F_GETFL) | O_NONBLOCK) }
            // A write to a helper that has just died must fail, not end this app.
            _ = fcntl(ownInput, F_SETNOSIGPIPE, 1)
            input = ownInput
            readEnds = (ownOutput, ownErrors)
        } catch {
            opened.forEach { close($0) }
            throw error
        }

        output = PipeReader(readEnds.output, queue: queue) { [weak self] in self?.receiveOutput($0) }
        errors = PipeReader(readEnds.errors, queue: queue) { [weak self] in self?.receiveErrors($0) }
        let exit = DispatchSource.makeProcessSource(
            identifier: child, eventMask: .exit, queue: .global(qos: .userInitiated)
        )
        // The handler holds `self` and the source until the helper has exited.
        exit.setEventHandler {
            exit.cancel()
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0, errno == EINTR {}
            self.queue.async { self.finish(status: status) }
        }
        exit.activate()
    }

    /// False when the line could not be written whole. Never waits: the pipe only fills up when the
    /// helper has stopped reading.
    func write(_ line: String) -> Bool {
        let bytes = Array("\(line)\n".utf8)
        var count: Int
        repeat { count = Darwin.write(input, bytes, bytes.count) } while count < 0 && errno == EINTR
        return count == bytes.count
    }

    /// The helper takes this as the end of the session.
    func closeInput() {
        guard input >= 0 else { return }
        close(input)
        input = -1
    }

    func readPendingOutput() {
        output?.readPending()
    }

    private func finish(status: Int32) {
        // What the helper said last may still be in the pipes.
        output?.readPending()
        errors?.readPending()
        output?.stop()
        errors?.stop()
        closeInput()
        let exitCode = status & 0x7f == 0 ? (status >> 8) & 0xff : nil
        let message = String(decoding: errorText, as: UTF8.self)
            .replacingOccurrences(of: "atobar-fanctl: ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        onExit(self, exitCode, message)
    }

    private func receiveOutput(_ bytes: ArraySlice<UInt8>) {
        for byte in bytes {
            if byte == 0x0A {
                let complete = line
                let isWhole = !lineIsTooLong
                line = []
                lineIsTooLong = false
                if isWhole { onLine(self, String(decoding: complete, as: UTF8.self)) }
            } else if line.count < Self.maxLineBytes {
                line.append(byte)
            } else {
                lineIsTooLong = true
            }
        }
    }

    private func receiveErrors(_ bytes: ArraySlice<UInt8>) {
        errorText = (errorText + bytes).suffix(Self.maxErrorBytes)
    }
}

/// Reads a non-blocking pipe as data arrives, on `queue`, and closes it when told to stop or at its end.
private final class PipeReader {
    /// The most a pipe holds. More than that is not something written before `readPending` was called.
    private static let pipeCapacity = 65_536

    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let receive: (ArraySlice<UInt8>) -> Void
    private var isOpen = true

    init(_ descriptor: Int32, queue: DispatchQueue, receive: @escaping (ArraySlice<UInt8>) -> Void) {
        self.descriptor = descriptor
        self.receive = receive
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in _ = self?.readChunk() }
        source.setCancelHandler { close(descriptor) }
        source.activate()
    }

    /// Takes what is in the pipe now, without waiting for more.
    func readPending() {
        var total = 0
        while total < Self.pipeCapacity, case let count = readChunk(), count > 0 { total += count }
    }

    func stop() {
        guard isOpen else { return }
        isOpen = false
        source.cancel()
    }

    /// Returns the number of bytes read, 0 when there are none.
    private func readChunk() -> Int {
        guard isOpen else { return 0 }
        var chunk = [UInt8](repeating: 0, count: 4096)
        let count = read(descriptor, &chunk, chunk.count)
        if count > 0 {
            receive(chunk[..<count])
            return count
        }
        if count == 0 || (errno != EAGAIN && errno != EINTR) { stop() }
        return 0
    }
}
