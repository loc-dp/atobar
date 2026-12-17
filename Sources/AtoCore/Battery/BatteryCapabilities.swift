import Foundation
import SMCKit
#if os(macOS)
import IOKit
#endif

/// How this Mac limits its charge.
public enum BatteryBackend: Equatable, Sendable {
    /// macOS's own limit, in System Settings, which offers only these percentages.
    case apple(limits: [Int])
    /// The SMC takes the charge cap or the charge inhibit itself, which any percentage can use.
    case direct
    /// No battery, or nothing on it can be limited.
    case none
}

/// What battery control this Mac offers.
public struct BatteryCapabilities: Equatable, Sendable {
    public let backend: BatteryBackend
    public let hardware: BatteryHardware

    /// A Mac with no battery offers nothing, whatever keys its SMC has. The SMC's own keys win over the
    /// Apple limit because they take any percentage and do not depend on a private framework.
    public static func resolve(hasBattery: Bool, appleLimits: [Int], hardware: BatteryHardware) -> Self {
        guard hasBattery else { return Self(backend: .none, hardware: BatteryHardware()) }
        if hardware.canInhibitCharge || hardware.canCapCharge {
            return Self(backend: .direct, hardware: hardware)
        }
        if !appleLimits.isEmpty {
            return Self(backend: .apple(limits: appleLimits), hardware: hardware)
        }
        return Self(backend: .none, hardware: hardware)
    }

    /// Finds out what this Mac offers. Reads IOKit and the SMC and asks PowerUI, so it needs no helper
    /// and no root.
    public static func detect(limiter: ChargeLimiting) async -> Self {
        let hasBattery = Self.hasBattery()
        let hardware = SMCConnection().map { SMCBatteryControl(smc: $0).hardware } ?? BatteryHardware()
        let limits = hasBattery ? await limiter.availableLimits() : []
        return resolve(hasBattery: hasBattery, appleLimits: limits, hardware: hardware)
    }

    /// The limit this Mac can actually apply that is closest to `percent`. A tie goes to the lower one.
    public func nearestLimit(to percent: Int) -> Int? {
        switch backend {
        case .none:
            return nil
        case .direct:
            let range = BatteryCommand.capRange
            return min(max(percent, range.lowerBound), range.upperBound)
        case .apple(let limits):
            return limits.min { lhs, rhs in
                let (left, right) = (abs(lhs - percent), abs(rhs - percent))
                return left != right ? left < right : lhs < rhs
            }
        }
    }

    /// `AppleSmartBattery` exists on a desktop Mac too, with `BatteryInstalled` false.
    private static func hasBattery() -> Bool {
        #if os(macOS)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return (ioRegistryProperty(service, "BatteryInstalled") as? Bool) != false
        #else
        return false
        #endif
    }
}
