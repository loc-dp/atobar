import Foundation

public struct SMCFanInfo: Equatable, Sendable {
    public let index: Int
    public let currentRPM: Double
    public let minRPM: Double
    public let maxRPM: Double
    public let isManual: Bool
}

public enum SMCFanControlError: Error, CustomStringConvertible {
    case invalidFan(Int)
    case unreadableLimits(Int)
    case manualModeRejected(Int)
    case writeFailed(String)

    public var description: String {
        switch self {
        case .invalidFan(let i): return "fan \(i) does not exist"
        case .unreadableLimits(let i): return "could not read min/max RPM for fan \(i)"
        case .manualModeRejected(let i): return "macOS did not hand fan \(i + 1) over to manual control yet. Try again in a few seconds."
        case .writeFailed(let key): return "SMC write to \(key) failed"
        }
    }
}

/// Reads fan state and, when running as root, sets fan speeds.
///
/// Apple Silicon exposes a per-fan mode key (`F<n>Md`) and sometimes needs the
/// `Ftst` unlock key first; Intel Macs use the `FS! ` bitmask instead. Target
/// speeds are always clamped to the fan's own min/max, so a caller can never
/// push a fan below the speed the firmware considers its floor.
public final class SMCFanControl {
    public static let maxFans = 8

    private let smc: SMCConnection

    /// What never changes while the app runs: the fan count, each fan's limits and the info of its
    /// speed and mode keys. Read once, so a tick reads only each fan's speed and mode.
    private struct FanConstants {
        let minRPM: Double
        let maxRPM: Double
        let speedInfo: SMCKeyInfo?
        /// nil on Intel Macs, which keep the manual state in the `FS! ` bitmask instead.
        let modeInfo: SMCKeyInfo?
    }
    private var cachedFanCount: Int?
    private var cachedConstants: [Int: FanConstants] = [:]

    public init(smc: SMCConnection) {
        self.smc = smc
    }

    public func fanCount() -> Int {
        if let cachedFanCount { return cachedFanCount }
        // A failed read is not cached: the SMC may not answer on the very first tick.
        guard let value = smc.readValue("FNum") else { return 0 }
        let count = min(Self.maxFans, max(0, Int(value)))
        cachedFanCount = count
        return count
    }

    public func fans() -> [SMCFanInfo] {
        var intelMask: Int?
        return (0..<fanCount()).compactMap { i in
            guard let constants = constants(forFan: i) else { return nil }
            let isManual: Bool
            if let modeInfo = constants.modeInfo, let mode = smc.readValue("F\(i)Md", info: modeInfo) {
                isManual = mode == 1
            } else {
                let mask = intelMask ?? Int(smc.readValue("FS! ") ?? 0)
                intelMask = mask
                isManual = (mask & (1 << i)) != 0
            }
            let currentRPM = constants.speedInfo.flatMap { smc.readValue("F\(i)Ac", info: $0) } ?? 0
            return SMCFanInfo(
                index: i,
                currentRPM: currentRPM,
                minRPM: constants.minRPM,
                maxRPM: constants.maxRPM,
                isManual: isManual
            )
        }
    }

    private func constants(forFan i: Int) -> FanConstants? {
        if let cached = cachedConstants[i] { return cached }
        guard let minRPM = smc.readValue("F\(i)Mn"), let maxRPM = smc.readValue("F\(i)Mx") else { return nil }
        let constants = FanConstants(
            minRPM: minRPM,
            maxRPM: max(minRPM, maxRPM),
            speedInfo: smc.keyInfo("F\(i)Ac"),
            modeInfo: smc.keyInfo("F\(i)Md")
        )
        // A key info that did not answer is retried on the next call instead of pinning the speed
        // at 0 or the mode on the Intel mask for the whole session. Intel Macs have no mode key
        // but do have `FS! `.
        let complete = constants.speedInfo != nil && (constants.modeInfo != nil || smc.keyInfo("FS! ") != nil)
        if complete { cachedConstants[i] = constants }
        return constants
    }

    /// Clamps a requested speed into the fan's allowed range.
    public static func clamp(rpm: Double, minRPM: Double, maxRPM: Double) -> Double {
        guard rpm.isFinite else { return minRPM }
        return min(max(rpm, minRPM), maxRPM)
    }

    /// Puts one fan in manual mode at the given speed. Returns the speed actually applied.
    @discardableResult
    public func setTargetRPM(fan index: Int, rpm: Double) throws -> Double {
        guard index >= 0, index < fanCount() else { throw SMCFanControlError.invalidFan(index) }
        guard let minRPM = smc.readValue("F\(index)Mn"), let maxRPM = smc.readValue("F\(index)Mx"), maxRPM >= minRPM else {
            throw SMCFanControlError.unreadableLimits(index)
        }
        let target = Self.clamp(rpm: rpm, minRPM: minRPM, maxRPM: maxRPM)

        if smc.keyInfo("F\(index)Md") != nil {
            guard enableManualMode(fan: index) else { throw SMCFanControlError.manualModeRejected(index) }
        } else if smc.keyInfo("FS! ") != nil {
            let mask = Int(smc.readValue("FS! ") ?? 0) | (1 << index)
            guard smc.writeValue("FS! ", Double(mask)) else { throw SMCFanControlError.writeFailed("FS! ") }
        }

        let targetKey = "F\(index)Tg"
        guard smc.writeValue(targetKey, target) else { throw SMCFanControlError.writeFailed(targetKey) }
        return target
    }

    /// Hands every fan back to the firmware's automatic control.
    @discardableResult
    public func restoreAutomatic() -> Bool {
        var ok = true
        // Skip keys already at 0: Apple Silicon can refuse the write while the fans are
        // idle in automatic mode, which would report a failure for the state we want.
        for i in 0..<fanCount() where smc.keyInfo("F\(i)Md") != nil && smc.readValue("F\(i)Md") != 0 {
            ok = smc.writeValue("F\(i)Md", 0) && ok
        }
        if smc.keyInfo("FS! ") != nil, smc.readValue("FS! ") != 0 {
            ok = smc.writeValue("FS! ", 0) && ok
        }
        if smc.keyInfo("Ftst") != nil, smc.readValue("Ftst") != 0 {
            ok = smc.writeValue("Ftst", 0) && ok
        }
        return ok
    }

    private func enableManualMode(fan index: Int) -> Bool {
        let key = "F\(index)Md"
        if smc.readValue(key) == 1 { return true }
        if smc.writeValue(key, 1), smc.readValue(key) == 1 { return true }

        // Apple Silicon only accepts manual mode after the Ftst unlock, and the
        // thermal daemon can take several seconds to hand the fans over (longer
        // right after they were returned to automatic). Keep re-asserting the
        // unlock for up to ~10 s.
        guard smc.keyInfo("Ftst") != nil else { return false }
        for attempt in 0..<100 {
            if attempt % 10 == 0 { smc.writeValue("Ftst", 1) }
            if smc.writeValue(key, 1), smc.readValue(key) == 1 { return true }
            usleep(100_000)
        }
        // Don't leave the unlock behind if no fan ended up in manual mode.
        let anyManual = (0..<fanCount()).contains { smc.readValue("F\($0)Md") == 1 }
        if !anyManual { smc.writeValue("Ftst", 0) }
        return false
    }
}
