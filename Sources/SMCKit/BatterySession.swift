import Foundation

/// One line of the helper's session protocol. The app sends `line` and the helper parses it back, so
/// both sides share this one definition.
public enum BatteryCommand: Equatable, Sendable {
    case dischargeOn(floor: Int)
    case dischargeOff
    case chargeInhibit(Bool)
    case chargeCap(Int)
    case hardware80(Bool)
    case magsafeLED(MagSafeLED)
    case clamshellSleep(Bool)
    case ping

    /// Lowest and highest discharge floor the helper accepts, in percent.
    public static let floorRange = 15...95
    /// Lowest and highest charge cap the helper accepts, in percent.
    public static let capRange = 20...100

    public init?(line: String) {
        guard case .success(let command) = Self.parse(line) else { return nil }
        self = command
    }

    /// Why a line was refused. `range` means the command was well formed and only its number was not.
    public static func parse(_ line: String) -> Result<BatteryCommand, BatteryCommandError> {
        let words = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        switch (words.first, words.count) {
        case ("ping", 1):
            return .success(.ping)
        case ("discharge-off", 1):
            return .success(.dischargeOff)
        case ("discharge-on", 2):
            return number(words[1], in: floorRange).map { .dischargeOn(floor: $0) }
        case ("charge-cap", 2):
            return number(words[1], in: capRange).map { .chargeCap($0) }
        case ("charge-inhibit", 2):
            return switchValue(words[1]).map { .chargeInhibit($0) }
        case ("hardware-80", 2):
            return switchValue(words[1]).map { .hardware80($0) }
        case ("clamshell-sleep", 2):
            return switchValue(words[1]).map { .clamshellSleep($0) }
        case ("magsafe-led", 2):
            guard let led = MagSafeLED(rawValue: words[1]) else { return .failure(.unknown) }
            return .success(.magsafeLED(led))
        default:
            return .failure(.unknown)
        }
    }

    public var line: String {
        switch self {
        case .dischargeOn(let floor): return "discharge-on \(floor)"
        case .dischargeOff: return "discharge-off"
        case .chargeInhibit(let on): return "charge-inhibit \(on ? "on" : "off")"
        case .chargeCap(let percent): return "charge-cap \(percent)"
        case .hardware80(let on): return "hardware-80 \(on ? "on" : "off")"
        case .magsafeLED(let led): return "magsafe-led \(led.rawValue)"
        case .clamshellSleep(let on): return "clamshell-sleep \(on ? "on" : "off")"
        case .ping: return "ping"
        }
    }

    /// Plain ASCII digits only: `Int(_:)` would also take a sign.
    private static func number(_ text: String, in range: ClosedRange<Int>) -> Result<Int, BatteryCommandError> {
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return .failure(.unknown) }
        // More digits than Int holds is still a number, only not one in range.
        guard let value = Int(text), range.contains(value) else { return .failure(.range) }
        return .success(value)
    }

    private static func switchValue(_ text: String) -> Result<Bool, BatteryCommandError> {
        switch text {
        case "on": return .success(true)
        case "off": return .success(false)
        default: return .failure(.unknown)
        }
    }
}

public enum BatteryCommandError: Error, Equatable {
    case unknown, range
}

/// What a session does to the machine. The helper backs it with `SMCBatteryControl` and IOKit, tests
/// with a recording fake.
///
/// There is deliberately no "is the adapter cut" property: that key cannot always be read, so a restore
/// must never depend on it. The session keeps its own account of what it changed.
public protocol BatterySessionHardware: AnyObject {
    func setAdapterCut(_ cut: Bool) throws
    func setChargeInhibited(_ on: Bool) throws
    func setChargeCap(_ percent: Int) throws
    func setHardware80(_ on: Bool) throws
    func setLED(_ led: MagSafeLED) throws
    /// Must return or throw within `BatterySession.sleepSettingLimit`.
    func setSleepDisabled(_ on: Bool) throws
    /// Nil when the setting cannot be read.
    var isSleepDisabled: Bool? { get }
    /// Nil when the percentage cannot be read.
    var batteryPercent: Int? { get }
    /// False when the Mac has no lid.
    var isLidClosed: Bool { get }
}

/// The helper's side of a battery session: parses command lines, applies them, and puts everything
/// back on every way out (`end`, a floor or lid event, sleep).
///
/// Pure logic with no I/O. The caller feeds it bytes, calls `tick` every 5 s and runs everything on one
/// serial queue, so nothing here is locked. `awakeSeconds` must not advance while the Mac sleeps: the
/// 30 s limit counts awake time only.
public final class BatterySession {
    /// Longest command line in bytes, without the newline.
    public static let maxLineBytes = 64
    /// Awake seconds without a complete line before the session must end.
    public static let silenceLimit: TimeInterval = 30
    /// The longest a change of the sleep setting may take. The time limit of `end` counts on it.
    public static let sleepSettingLimit: TimeInterval = 2

    private let hardware: BatterySessionHardware
    private let awakeSeconds: () -> TimeInterval
    private let pause: () -> Void
    private let emit: (String) -> Void

    private var pending: [UInt8] = []
    /// True from an overlong line's 65th byte to its newline.
    private var discarding = false
    private var lastLineAt: TimeInterval
    private var finished = false
    /// Between `willSleep` and `didWake`.
    private var asleep = false
    private var endResult = true

    // What the session changed. Each flag is set before the write is attempted, because a setter can
    // throw after a partial write.
    /// The adapter may be cut. Cleared only by a restore that succeeded.
    private var adapterMayBeCut = false
    private var inhibitChanged = false
    private var capChanged = false
    private var ledChanged = false

    /// A discharge is wanted and its floor.
    private var dischargeFloor: Int?
    private var clamshellAllowed = false
    /// The sleep setting found before the first `clamshell-sleep on`, so `end` puts the user's own back.
    private var sleepOriginal: Bool?
    private var sleepDiffersFromOriginal = false

    /// `pause` runs between two attempts of the restores that nothing can retry later.
    public init(
        hardware: BatterySessionHardware,
        awakeSeconds: @escaping () -> TimeInterval,
        pause: @escaping () -> Void = BatterySession.pauseBetweenAttempts,
        emit: @escaping (String) -> Void
    ) {
        self.hardware = hardware
        self.awakeSeconds = awakeSeconds
        self.pause = pause
        self.emit = emit
        self.lastLineAt = awakeSeconds()
    }

    /// 200 ms, long enough for a short fault of the SMC to pass.
    public static func pauseBetweenAttempts() {
        RestoreAttempts.realPause()
    }

    // MARK: Input

    /// Splits `bytes` into lines of at most 64 bytes and answers each. A partial line waits for more
    /// bytes and does not count as a sign of life.
    public func receive(_ bytes: [UInt8]) {
        for byte in bytes {
            guard !finished else { return }
            if byte == 0x0A {
                lastLineAt = awakeSeconds()
                if discarding {
                    discarding = false
                } else {
                    let line = pending
                    pending = []
                    handle(line)
                }
            } else if discarding {
                continue
            } else if pending.count == Self.maxLineBytes {
                pending = []
                discarding = true
                emit("error too-long")
            } else {
                pending.append(byte)
            }
        }
    }

    private func handle(_ bytes: [UInt8]) {
        guard let line = String(bytes: bytes, encoding: .utf8) else {
            emit("error unknown")
            return
        }
        switch BatteryCommand.parse(line) {
        case .failure(.unknown): emit("error unknown")
        case .failure(.range): emit("error range")
        case .success(let command): run(command)
        }
    }

    private func run(_ command: BatteryCommand) {
        switch command {
        case .ping:
            emit("ok")
        case .dischargeOn(let floor):
            startDischarge(floor: floor)
        case .dischargeOff:
            dischargeFloor = nil
            emit(restoreAdapter() ? "ok" : "error failed")
        case .chargeInhibit(let on):
            let marked = inhibitChanged
            inhibitChanged = true
            if apply({ try hardware.setChargeInhibited(on) }) == .unsupported { inhibitChanged = marked }
        case .chargeCap(let percent):
            let marked = capChanged
            capChanged = true
            if apply({ try hardware.setChargeCap(percent) }) == .unsupported { capChanged = marked }
        case .hardware80(let on):
            apply { try hardware.setHardware80(on) }
        case .magsafeLED(let led):
            let marked = ledChanged
            ledChanged = true
            if apply({ try hardware.setLED(led) }) == .unsupported { ledChanged = marked }
        case .clamshellSleep(let on):
            setClamshellSleep(on)
        }
    }

    /// Runs one setter and answers `ok` or the reason it threw. Returns the error when it threw one of
    /// ours. `.unsupported` means nothing was written, so a caller can drop its mark of the item.
    @discardableResult
    private func apply(_ write: () throws -> Void) -> SMCBatteryError? {
        do {
            try write()
            emit("ok")
            return nil
        } catch {
            emit(Self.reply(for: error))
            return error as? SMCBatteryError
        }
    }

    private static func reply(for error: Error) -> String {
        (error as? SMCBatteryError) == .unsupported ? "error unsupported" : "error failed"
    }

    // MARK: Discharge

    private func startDischarge(floor: Int) {
        if asleep { return refuseDischarge("sleep") }
        guard let percent = hardware.batteryPercent, percent > floor else { return refuseDischarge("floor") }
        if hardware.isLidClosed && !clamshellAllowed { return refuseDischarge("lid") }
        let wasMaybeCut = adapterMayBeCut
        adapterMayBeCut = true
        do {
            try hardware.setAdapterCut(true)
            dischargeFloor = floor
            emit("ok")
        } catch {
            dischargeFloor = nil
            if (error as? SMCBatteryError) == .unsupported && !wasMaybeCut {
                // Nothing was written, so there is nothing to put back.
                adapterMayBeCut = false
            } else {
                // An unconfirmed cut may still be a real cut. If this restore fails too, `tick` retries.
                restoreAdapter()
            }
            emit(Self.reply(for: error))
        }
    }

    /// A refused `discharge-on` also ends a discharge that is already running: the app gave up on it
    /// with that command, and the old floor must not keep the adapter cut.
    private func refuseDischarge(_ reason: String) {
        dischargeFloor = nil
        restoreAdapter()
        emit("error \(reason)")
    }

    /// Turns the adapter back on, in one attempt: if it fails, `tick` tries again. True when it is on, was
    /// never cut, or cannot be cut on this Mac.
    @discardableResult
    private func restoreAdapter() -> Bool {
        guard adapterMayBeCut else { return true }
        adapterMayBeCut = !RestoreAttempts.restores { try hardware.setAdapterCut(false) }
        return !adapterMayBeCut
    }

    /// `on` records the sleep setting found first and `off` writes that value back, or false when this
    /// session recorded none: launch recovery uses `off` in a fresh session to clear a value left by a
    /// dead one. Either way `off` withdraws the permission to discharge with the lid closed.
    private func setClamshellSleep(_ on: Bool) {
        let before = (sleepOriginal, sleepDiffersFromOriginal)
        var lidStop = false
        if on {
            if sleepOriginal == nil {
                guard let current = hardware.isSleepDisabled else {
                    emit("error failed")
                    return
                }
                sleepOriginal = current
            }
            if sleepOriginal != true { sleepDiffersFromOriginal = true }
        } else {
            clamshellAllowed = false
            // The adapter goes back on before the setting changes.
            if dischargeFloor != nil && hardware.isLidClosed {
                lidStop = true
                dischargeFloor = nil
                restoreAdapter()
            }
        }
        let value = on ? true : (sleepOriginal ?? false)
        do {
            try hardware.setSleepDisabled(value)
            if on {
                clamshellAllowed = true
                if sleepOriginal == true { sleepDiffersFromOriginal = false }
            } else {
                sleepOriginal = nil
                sleepDiffersFromOriginal = false
            }
            emit("ok")
        } catch {
            if (error as? SMCBatteryError) == .unsupported { (sleepOriginal, sleepDiffersFromOriginal) = before }
            emit(Self.reply(for: error))
        }
        if lidStop { emit("event lid") }
    }

    private func stopDischargeIfLidClosed() {
        guard dischargeFloor != nil, hardware.isLidClosed, !clamshellAllowed else { return }
        dischargeFloor = nil
        restoreAdapter()
        emit("event lid")
    }

    // MARK: Time and power

    /// Call every 5 s. Restores the adapter when a discharge reaches its floor or the lid closes, and
    /// retries a restore that failed. Returns false when no line came for 30 awake seconds, or the
    /// session is over: the caller must then call `end`.
    public func tick() -> Bool {
        guard !finished else { return false }
        if let floor = dischargeFloor {
            // An unreadable percentage counts as the floor: a discharge nobody can watch must stop.
            if hardware.batteryPercent.map({ $0 <= floor }) ?? true {
                dischargeFloor = nil
                restoreAdapter()
                emit("event floor")
            } else {
                stopDischargeIfLidClosed()
            }
        } else if adapterMayBeCut {
            restoreAdapter()
        }
        return awakeSeconds() - lastLineAt <= Self.silenceLimit
    }

    /// The Mac is about to sleep. The discharge does not resume by itself afterwards, and `discharge-on`
    /// is refused until `didWake`, so a command already queued cannot cut the adapter just before sleep.
    public func willSleep() {
        guard !finished else { return }
        asleep = true
        guard adapterMayBeCut || dischargeFloor != nil else { return }
        dischargeFloor = nil
        // No tick can retry while the Mac sleeps, so every attempt is made now. About 4 s at most.
        if adapterMayBeCut {
            adapterMayBeCut = !restoreForGood([adapterItem])
        }
        emit("event sleep")
    }

    /// The Mac woke up. `discharge-on` is accepted again.
    public func didWake() {
        asleep = false
    }

    // MARK: End

    /// Puts back everything the session changed, trying each item up to 5 times in about 4.5 s. It runs once;
    /// later calls return the first result. False if something could not be restored. `hardware-80` is
    /// left alone because it is meant to outlive the session.
    @discardableResult
    public func end() -> Bool {
        if finished { return endResult }
        finished = true
        dischargeFloor = nil
        let write = SMCBatteryControl.longestWrite
        let items: [(needed: Bool, item: RestoreAttempts.Item)] = [
            (adapterMayBeCut, adapterItem),
            (inhibitChanged, .init(longest: write) { try self.hardware.setChargeInhibited(false) }),
            (capChanged, .init(longest: write) { try self.hardware.setChargeCap(100) }),
            // The LED is not read back, so it takes no time.
            (ledChanged, .init(longest: 0) { try self.hardware.setLED(.system) }),
            (sleepDiffersFromOriginal, .init(longest: Self.sleepSettingLimit) {
                try self.hardware.setSleepDisabled(self.sleepOriginal ?? false)
            })
        ]
        endResult = restoreForGood(items.filter(\.needed).map(\.item))
        return endResult
    }

    private var adapterItem: RestoreAttempts.Item {
        .init(longest: SMCBatteryControl.longestWrite) { try self.hardware.setAdapterCut(false) }
    }

    /// For the restores after which nothing tries again. True when all of them worked.
    private func restoreForGood(_ items: [RestoreAttempts.Item]) -> Bool {
        RestoreAttempts(awakeSeconds: awakeSeconds, pause: pause).run(items)
    }
}
