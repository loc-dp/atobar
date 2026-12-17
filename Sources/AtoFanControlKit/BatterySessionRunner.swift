import Foundation
import IOKit
import IOKit.pwr_mgt
import SMCKit

// MARK: - Hardware

/// The system-wide "never sleep" setting.
///
/// Writing it only saves a preference; the power daemon hands it to IOPMrootDomain a moment later, and
/// that is where it is read. So a write counts only once the read agrees. Otherwise a value still on its
/// way out could be taken for the user's own and written back when the session ends.
package struct SleepSetting {
    package enum Failure: Error { case refused, notConfirmed }

    private let write: (Bool) throws -> Void
    private let readValue: () -> Bool?
    private let confirmationLimit: TimeInterval

    package init(
        write: @escaping (Bool) throws -> Void,
        read: @escaping () -> Bool?,
        confirmationLimit: TimeInterval = BatterySession.sleepSettingLimit
    ) {
        self.write = write
        self.readValue = read
        self.confirmationLimit = confirmationLimit
    }

    /// Nil when the setting cannot be read.
    package var isSleepDisabled: Bool? { readValue() }

    package func set(_ disabled: Bool) throws {
        try write(disabled)
        let deadline = DispatchTime.now() + confirmationLimit
        while readValue() != disabled {
            guard DispatchTime.now() < deadline else { throw Failure.notConfirmed }
            usleep(20_000)
        }
    }
}

extension SleepSetting {
    private typealias SetSystemPowerSetting = @convention(c) (CFString, CFTypeRef) -> IOReturn

    /// `IOPMSetSystemPowerSetting` is exported by IOKit but not in its headers; resolved once, nil when missing.
    private static let setSystemPowerSetting: SetSystemPowerSetting? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let symbol = dlsym(handle, "IOPMSetSystemPowerSetting") else { return nil }
        return unsafeBitCast(symbol, to: SetSystemPowerSetting.self)
    }()

    package static let system = SleepSetting(
        write: { disabled in
            guard let set = setSystemPowerSetting else { throw SMCBatteryError.unsupported }
            let value: CFBoolean = disabled ? kCFBooleanTrue : kCFBooleanFalse
            guard set(SystemSleepSetting.key as CFString, value) == kIOReturnSuccess else { throw Failure.refused }
        },
        read: { SystemSleepSetting.isDisabled() }
    )
}

private enum Registry {
    static func withService<Value>(_ name: String, _ read: (io_registry_entry_t) -> Value?) -> Value? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        return read(entry)
    }

    static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

/// The real machine behind a session: `SMCBatteryControl` for the SMC, the IOKit registry for the
/// battery percentage, the lid and the sleep setting.
package final class MacBatteryHardware: BatterySessionHardware {
    private let control: SMCBatteryControl
    private let sleepSetting = SleepSetting.system

    package init(control: SMCBatteryControl) {
        self.control = control
    }

    package func setAdapterCut(_ cut: Bool) throws { try control.setAdapterCut(cut) }
    package func setChargeInhibited(_ on: Bool) throws { try control.setChargeInhibited(on) }
    package func setChargeCap(_ percent: Int) throws { try control.setChargeCap(percent) }
    package func setHardware80(_ on: Bool) throws { try control.setHardware80(on) }
    package func setLED(_ led: MagSafeLED) throws { try control.setLED(led) }
    package func setSleepDisabled(_ on: Bool) throws { try sleepSetting.set(on) }

    package var isSleepDisabled: Bool? { sleepSetting.isSleepDisabled }

    package var isLidClosed: Bool {
        Registry.withService("IOPMrootDomain") { Registry.property($0, "AppleClamshellState") as? Bool } ?? false
    }

    package var batteryPercent: Int? {
        Registry.withService("AppleSmartBattery") { entry in
            guard let current = Registry.property(entry, "CurrentCapacity") as? Int,
                  let maximum = Registry.property(entry, "MaxCapacity") as? Int, maximum > 0 else { return nil }
            // Double, because an absurd reading must not overflow: a crash here would leave the adapter cut.
            return Int(min(max(Double(current) * 100 / Double(maximum), 0), 100))
        }
    }
}

// MARK: - Power events

/// Receives a message from IOKit/IOMessage.h and the action that lets that power change go ahead.
package typealias PowerMessageHandler = (_ message: UInt32, _ allow: () -> Void) -> Void

/// Registers a handler that is then called on the queue. Returns false when it could not.
package typealias PowerRegistration = (_ queue: DispatchQueue, _ handler: @escaping PowerMessageHandler) -> Bool

/// Sleep and wake messages from IOKit.
package final class SystemPowerEvents {
    private let handler: PowerMessageHandler
    private var rootPort: io_connect_t = 0

    private init(handler: @escaping PowerMessageHandler) {
        self.handler = handler
    }

    package static func register(on queue: DispatchQueue, handler: @escaping PowerMessageHandler) -> Bool {
        let events = SystemPowerEvents(handler: handler)
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        // Retained for good: the registration lasts as long as the process.
        let context = Unmanaged.passRetained(events).toOpaque()
        events.rootPort = IORegisterForSystemPower(context, &port, { context, _, message, argument in
            guard let context else { return }
            let events = Unmanaged<SystemPowerEvents>.fromOpaque(context).takeUnretainedValue()
            events.handler(message) { IOAllowPowerChange(events.rootPort, Int(bitPattern: argument)) }
        }, &notifier)
        guard events.rootPort != 0, let port else { return false }
        // No message is delivered before the port has its queue.
        IONotificationPortSetDispatchQueue(port, queue)
        return true
    }
}

// MARK: - Output

/// Writes lines to a descriptor from a queue of its own, so a reader that stops reading can block that
/// queue but never the caller. Once too much is waiting the reader counts as gone and the rest is
/// dropped for good, which never leaves a gap in the middle of what it does read.
package final class SessionOutput {
    /// Thousands of replies. The app waits for each one, so it never comes near.
    package static let maxWaitingBytes = 16 * 1024

    private let descriptor: Int32
    private let writer = DispatchQueue(label: "app.atolab.bar.battery-session.output")
    private let lock = NSLock()
    private var waitingBytes = 0
    private var acceptsLines = true
    /// Used on `writer` only.
    private var hasFailed = false

    package init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    package func send(_ line: String) {
        let bytes = Array("\(line)\n".utf8)
        lock.lock()
        defer { lock.unlock() }
        guard acceptsLines else { return }
        guard waitingBytes + bytes.count <= Self.maxWaitingBytes else {
            acceptsLines = false
            return
        }
        waitingBytes += bytes.count
        writer.async { self.write(bytes) }
    }

    /// Waits until everything sent so far is written, but no longer than `limit`.
    package func flush(within limit: DispatchTimeInterval) {
        let written = DispatchSemaphore(value: 0)
        writer.async { written.signal() }
        _ = written.wait(timeout: .now() + limit)
    }

    private func write(_ bytes: [UInt8]) {
        var rest = bytes[...]
        while !hasFailed, !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                rest = rest.dropFirst(count)
            } else if count == 0 || errno != EINTR {
                hasFailed = true
            }
        }
        lock.lock()
        waitingBytes -= bytes.count
        lock.unlock()
    }
}

// MARK: - Runner

/// Why a session did not start. Nothing has been changed on the machine.
package struct SessionStartFailure: Error {
    package let message: String
    package let exitCode: Int32
}

/// Connects a `BatterySession` to its input, a timer, signals and system power events.
///
/// Everything that touches the session runs on one serial queue, and nothing on that queue waits for the
/// caller. Every way out is `finish`, which restores the machine on that queue before the process exits,
/// so nothing can cut a restore short.
package final class BatterySessionRunner {
    /// Every signal a caller can cause that would otherwise end the process without a restore.
    private static let endingSignals = [
        SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGXCPU, SIGALRM, SIGVTALRM, SIGPROF, SIGUSR1, SIGUSR2
    ]
    /// Signals that would freeze the process with the adapter cut, or end it over a failed write.
    private static let ignoredSignals = [SIGTSTP, SIGTTIN, SIGTTOU, SIGPIPE, SIGXFSZ]
    /// Everything `start` changes the handling of, so tests can put it back.
    package static let handledSignals = endingSignals + ignoredSignals

    private static let chunkBytes = 256

    // Power messages from IOKit/IOMessage.h. They are macros built with iokit_common_msg(), which Swift
    // does not import.
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let systemHasPoweredOn: UInt32 = 0xE000_0300

    private let queue = DispatchQueue(label: "app.atolab.bar.battery-session")
    private let session: BatterySession
    private let lockPath: String
    private let input: Int32
    private let output: SessionOutput
    private let tickInterval: DispatchTimeInterval
    private let outputPatience: DispatchTimeInterval
    private let registerForPowerEvents: PowerRegistration
    private let exitProcess: (Int32) -> Never
    private var sources: [DispatchSourceProtocol] = []

    /// The defaults are what the helper uses. The other values are for tests; the helper takes none of
    /// them from its arguments or environment.
    ///
    /// - `outputPatience`: how long the exit waits for the last lines to be written.
    /// - `pauseBetweenRestores`: runs between two attempts of a restore that nothing can retry later.
    /// - `awakeSeconds`: uptime, which stops while the Mac sleeps, as the silence limit needs.
    /// - `exitProcess`: `_exit` by default, because exit handlers could wait for a blocked stream.
    package init(
        hardware: BatterySessionHardware,
        lockPath: String = "/var/run/app.atolab.bar.battery.lock",
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        tickInterval: DispatchTimeInterval = .seconds(5),
        outputPatience: DispatchTimeInterval = .milliseconds(500),
        pauseBetweenRestores: @escaping () -> Void = BatterySession.pauseBetweenAttempts,
        awakeSeconds: @escaping () -> TimeInterval = {
            TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        },
        registerForPowerEvents: @escaping PowerRegistration = SystemPowerEvents.register,
        exitProcess: @escaping (Int32) -> Never = { _exit($0) }
    ) {
        let lines = SessionOutput(descriptor: output)
        self.session = BatterySession(
            hardware: hardware, awakeSeconds: awakeSeconds, pause: pauseBetweenRestores, emit: lines.send
        )
        self.lockPath = lockPath
        self.input = input
        self.output = lines
        self.tickInterval = tickInterval
        self.outputPatience = outputPatience
        self.registerForPowerEvents = registerForPowerEvents
        self.exitProcess = exitProcess
    }

    /// Runs the session until its input closes, a signal arrives or the app goes silent. Throws a
    /// `SessionStartFailure` when it cannot start.
    package func run() throws -> Never {
        try start()
        dispatchMain()
    }

    /// Nothing is written to the machine before `ready`, so failing to start needs no restore.
    package func start() throws {
        try takeLock()
        for number in Self.ignoredSignals { signal(number, SIG_IGN) }
        // Without these events nothing would turn the adapter back on before sleep.
        guard registerForPowerEvents(queue, { [self] in handlePowerMessage($0, allow: $1) }) else {
            throw SessionStartFailure(message: "cannot register for system power events", exitCode: 1)
        }
        startSources()
        output.send("ready")
        Thread.detachNewThread { self.readInput() }
    }

    private func finish() -> Never {
        dispatchPrecondition(condition: .onQueue(queue))
        let restored = session.end()
        output.flush(within: outputPatience)
        exitProcess(restored ? 0 : 1)
    }

    // MARK: Start

    /// One session at a time. The descriptor stays open until the process ends, which releases the lock.
    private func takeLock() throws {
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw SessionStartFailure(message: "cannot open \(lockPath): \(String(cString: strerror(errno)))", exitCode: 1)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let reason = errno
            close(descriptor)
            if reason == EWOULDBLOCK {
                throw SessionStartFailure(message: "another battery session is running", exitCode: 75)
            }
            throw SessionStartFailure(message: "cannot lock \(lockPath): \(String(cString: strerror(reason)))", exitCode: 1)
        }
    }

    /// Starts the timer and the signal sources and waits until the system has them.
    private func startSources() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + tickInterval, repeating: tickInterval)
        timer.setEventHandler { [self] in
            if !session.tick() { finish() }
        }
        let signals = Self.endingSignals.map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [self] in finish() }
            return source
        }
        sources = [timer] + signals

        let registered = DispatchGroup()
        for source in sources {
            registered.enter()
            source.setRegistrationHandler { registered.leave() }
            source.activate()
        }
        registered.wait()
        // Only now: a signal ignored before its source is registered would be lost. Until here the default
        // action ends the process, and nothing has been changed yet.
        for number in Self.endingSignals { signal(number, SIG_IGN) }
    }

    // MARK: Events

    private func handlePowerMessage(_ message: UInt32, allow: () -> Void) {
        switch message {
        case Self.canSystemSleep:
            // Another app can still refuse this sleep, so the session is left alone.
            allow()
        case Self.systemWillSleep:
            session.willSleep()
            // Allowed even if the restore failed: this sleep cannot be refused, only delayed.
            allow()
        case Self.systemHasPoweredOn:
            session.didWake()
        default:
            break
        }
    }

    /// Blocks its own thread on the input. The next bytes are taken only after the session is done with
    /// the last, so the order is kept and input cannot pile up in memory. A read error ends the session
    /// like a closed input.
    private func readInput() {
        var chunk = [UInt8](repeating: 0, count: Self.chunkBytes)
        while true {
            let count = read(input, &chunk, chunk.count)
            if count > 0 {
                var rest = chunk[..<count]
                // One line at a time: a command can take seconds when the SMC confirms nothing, and sleep,
                // signals and ticks must get in between.
                while !rest.isEmpty {
                    let end = rest.firstIndex(of: 0x0A).map { $0 + 1 } ?? rest.endIndex
                    let line = Array(rest[..<end])
                    queue.sync { session.receive(line) }
                    rest = rest[end...]
                }
            } else if count == 0 || errno != EINTR {
                queue.sync { finish() }
            }
        }
    }
}
