import Foundation

/// What the SMC key access below needs, so the battery logic runs against a fake in tests and never
/// touches the real SMC from them.
protocol SMCKeyAccess: AnyObject {
    func lookUp(_ key: String) -> SMCKeyLookup
    func rawBytes(_ key: String) -> [UInt8]?
    /// Returns false if the byte count differs from the key's own size.
    func writeRaw(_ key: String, _ bytes: [UInt8]) -> Bool
}

/// What the MagSafe LED shows. `system` hands it back to macOS.
public enum MagSafeLED: String, CaseIterable, Sendable {
    case system, off, green, amber
}

/// Which battery operations this Mac's SMC offers.
public struct BatteryHardware: Equatable, Sendable {
    public var canDischarge: Bool
    public var canInhibitCharge: Bool
    public var canCapCharge: Bool
    public var hasHardware80: Bool
    public var hasLED: Bool

    public init(
        canDischarge: Bool = false,
        canInhibitCharge: Bool = false,
        canCapCharge: Bool = false,
        hasHardware80: Bool = false,
        hasLED: Bool = false
    ) {
        self.canDischarge = canDischarge
        self.canInhibitCharge = canInhibitCharge
        self.canCapCharge = canCapCharge
        self.hasHardware80 = hasHardware80
        self.hasLED = hasLED
    }
}

public enum SMCBatteryError: Error, Equatable, CustomStringConvertible {
    /// This Mac has none of the keys the operation needs.
    case unsupported
    /// The SMC refused the write, or did not answer whether it has the key.
    case writeFailed(String)
    /// The write was accepted but the key never read back the new value.
    case notConfirmed(String)

    public var description: String {
        switch self {
        case .unsupported: return "this Mac does not support that battery operation"
        case .writeFailed(let key): return "SMC write to \(key) failed"
        case .notConfirmed(let key): return "SMC key \(key) did not take the new value"
        }
    }
}

/// Named battery operations on top of AppleSMC keys.
///
/// Apple Silicon and Intel Macs expose the same function under different keys, so each operation
/// prefers the current key and falls back to the older one. The keys and bytes live here and nowhere
/// else: a caller picks an operation, never a key or a value. Every write is read back, because a read
/// straight after a write can still return the old value. Writing requires root.
public final class SMCBatteryControl {
    /// Reads of a key after a write before the write counts as lost.
    private static let confirmationReads = 5
    /// The most time one operation takes, in seconds: every pause between the reads, and nothing confirmed.
    static let longestWrite = Double(confirmationReads - 1) * RestoreAttempts.pauseSeconds

    private let keys: SMCKeyAccess
    private let pause: () -> Void
    private let awakeSeconds: () -> TimeInterval

    /// `pause` runs between confirmation reads, where the first read follows the write at once, and between
    /// the attempts of `restoreAll`, which `awakeSeconds` limits.
    init(
        keys: SMCKeyAccess,
        pause: @escaping () -> Void,
        awakeSeconds: @escaping () -> TimeInterval
    ) {
        self.keys = keys
        self.pause = pause
        self.awakeSeconds = awakeSeconds
    }

    public convenience init(smc: SMCConnection) {
        self.init(
            keys: smc,
            pause: RestoreAttempts.realPause,
            awakeSeconds: { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
        )
    }

    // MARK: Keys

    /// A key and the byte count it must have, so a key that exists with another layout is left alone.
    private struct Key {
        let name: String
        let size: Int
    }

    private static let adapterModern = Key(name: "CHIE", size: 1)
    private static let adapterLegacy = Key(name: "CH0I", size: 1)
    private static let inhibitModern = Key(name: "CHTE", size: 4)
    private static let inhibitLegacy = Key(name: "CH0C", size: 1)
    private static let inhibitLegacyPair = Key(name: "CH0B", size: 1)
    private static let chargeCap = Key(name: "BCLM", size: 1)
    private static let hardware80 = Key(name: "CHWA", size: 1)
    private static let led = Key(name: "ACLC", size: 1)
    private static let batteryTemperature = "TB0T"

    /// `CHIE` carries other bits macOS owns, so only this one says whether the adapter is cut.
    private static let adapterCutBit: UInt8 = 0x08

    /// False when this Mac lacks the key or has it in another layout. Throws when the SMC did not say: a
    /// restore that took this for "no such key" would report success with the adapter still off.
    private func exists(_ key: Key) throws -> Bool {
        switch keys.lookUp(key.name) {
        case .found(let info): return info.dataSize == key.size
        case .missing: return false
        case .unanswered: throw SMCBatteryError.writeFailed(key.name)
        }
    }

    /// For reading only, where no answer is the same as no key.
    private func has(_ key: Key) -> Bool {
        (try? exists(key)) ?? false
    }

    // MARK: Capabilities

    public var hardware: BatteryHardware {
        BatteryHardware(
            canDischarge: has(Self.adapterModern) || has(Self.adapterLegacy),
            canInhibitCharge: has(Self.inhibitModern) || has(Self.inhibitLegacy),
            canCapCharge: has(Self.chargeCap),
            hasHardware80: has(Self.hardware80),
            hasLED: has(Self.led)
        )
    }

    // MARK: Operations

    /// True while the Mac runs from the battery although the adapter is plugged in, false also on a Mac that has
    /// no key for it. nil when the SMC did not answer, which must never be taken for an adapter that is on.
    public var isAdapterCut: Bool? {
        do {
            for (key, cutBits) in [(Self.adapterModern, Self.adapterCutBit), (Self.adapterLegacy, 0xFF)]
            where try exists(key) {
                return keys.rawBytes(key.name)?.first.map { $0 & cutBits != 0 }
            }
            return false
        } catch {
            return nil
        }
    }

    public func setAdapterCut(_ cut: Bool) throws {
        if try exists(Self.adapterModern) {
            let value: UInt8 = cut ? Self.adapterCutBit : 0
            try write(Self.adapterModern, [value]) { ($0.first ?? 0) & Self.adapterCutBit == value }
        } else if try exists(Self.adapterLegacy) {
            try write(Self.adapterLegacy, [cut ? 0x01 : 0x00])
        } else {
            throw SMCBatteryError.unsupported
        }
    }

    public func setChargeInhibited(_ inhibited: Bool) throws {
        if try exists(Self.inhibitModern) {
            try write(Self.inhibitModern, inhibited ? [0x01, 0x00, 0x00, 0x00] : [0x00, 0x00, 0x00, 0x00])
        } else {
            try setLegacyInhibit([inhibited ? 0x02 : 0x00])
        }
    }

    /// Both keys are tried even if the first fails, so a stuck CH0C cannot leave CH0B inhibiting. They are
    /// confirmed together, so two stuck keys take no longer than one.
    private func setLegacyInhibit(_ bytes: [UInt8]) throws {
        var firstError: Error?
        func attempt(_ step: () throws -> Void) {
            do { try step() } catch { firstError = firstError ?? error }
        }
        var present: [Key] = []
        attempt { if try exists(Self.inhibitLegacy) { present.append(Self.inhibitLegacy) } }
        // CH0B alone is not a way to inhibit charging.
        if present.isEmpty && firstError == nil { throw SMCBatteryError.unsupported }
        attempt { if try exists(Self.inhibitLegacyPair) { present.append(Self.inhibitLegacyPair) } }
        var written: [Key] = []
        for key in present {
            attempt {
                try send(key, bytes)
                written.append(key)
            }
        }
        attempt { try confirm(written) { $0 == bytes } }
        if let firstError { throw firstError }
    }

    /// Stops charging at `percent`, clamped to 20...100.
    public func setChargeCap(_ percent: Int) throws {
        guard try exists(Self.chargeCap) else { throw SMCBatteryError.unsupported }
        try write(Self.chargeCap, [UInt8(min(max(percent, 20), 100))])
    }

    public func setHardware80(_ on: Bool) throws {
        guard try exists(Self.hardware80) else { throw SMCBatteryError.unsupported }
        try write(Self.hardware80, [on ? 0x01 : 0x00])
    }

    public func setLED(_ led: MagSafeLED) throws {
        guard try exists(Self.led) else { throw SMCBatteryError.unsupported }
        let code: UInt8
        switch led {
        case .system: code = 0x00
        case .off: code = 0x01
        case .green: code = 0x03
        case .amber: code = 0x04
        }
        // With the system colour the key reads whatever macOS chose, so there is nothing to compare.
        try send(Self.led, [code])
        if led != .system { try confirm([Self.led]) { $0 == [code] } }
    }

    /// Battery temperature in degrees Celsius, nil when the key is missing or the value is not plausible.
    public func temperature() -> Double? {
        guard case .found(let info) = keys.lookUp(Self.batteryTemperature),
              let bytes = keys.rawBytes(Self.batteryTemperature),
              let value = SMCValueCodec.decode(type: info.dataType, bytes: bytes),
              (0...90).contains(value) else { return nil }
        return value
    }

    /// Puts every operation back to what macOS does by itself. A failure does not stop the others, so one
    /// stuck key cannot leave the adapter cut, and each one that failed is tried again a moment later. Keys
    /// this Mac lacks are skipped. Returns false if anything could not be put back. Takes about 4.5 s at most.
    @discardableResult
    public func restoreAll() -> Bool {
        let steps: [() throws -> Void] = [
            { try self.setAdapterCut(false) },
            { try self.setChargeInhibited(false) },
            { try self.setChargeCap(100) },
            { try self.setHardware80(false) },
            { try self.setLED(.system) }
        ]
        return RestoreAttempts(awakeSeconds: awakeSeconds, pause: pause).run(steps.map { step in
            RestoreAttempts.Item(longest: Self.longestWrite, restore: step)
        })
    }

    // MARK: Writing

    /// Writes and reads back until `matches` accepts the value. Exact equality unless told otherwise.
    private func write(
        _ key: Key,
        _ bytes: [UInt8],
        matches: (([UInt8]) -> Bool)? = nil
    ) throws {
        try send(key, bytes)
        try confirm([key], matches: matches ?? { $0 == bytes })
    }

    private func send(_ key: Key, _ bytes: [UInt8]) throws {
        guard keys.writeRaw(key.name, bytes) else { throw SMCBatteryError.writeFailed(key.name) }
    }

    /// Reads every key back until `matches` accepts each of them. The keys share the pauses.
    private func confirm(_ written: [Key], matches: ([UInt8]) -> Bool) throws {
        var waiting = written
        for read in 0..<Self.confirmationReads {
            if read > 0 { pause() }
            waiting = waiting.filter { key in
                guard let current = keys.rawBytes(key.name) else { return true }
                return !matches(current)
            }
            if waiting.isEmpty { return }
        }
        throw SMCBatteryError.notConfirmed(waiting[0].name)
    }
}
