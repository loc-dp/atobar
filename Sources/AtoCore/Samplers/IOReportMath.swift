import Foundation

/// Pure arithmetic behind `IOReportSampler`: DVFS tables, residency-weighted frequencies and energy to power.
public enum IOReportMath {
    /// State names that mean the core or GPU was not running, so they carry no frequency.
    static let inactiveStates: Set<String> = ["IDLE", "DOWN", "OFF"]

    /// Raw frequencies at or above this are Hz; below it, kHz. 100 MHz in Hz: no DVFS state is slower,
    /// and no kHz value reaches it (that would be 100 GHz). A 1,000,000 cut-off would misread kHz values
    /// above 1 GHz (2,748,000 kHz) as Hz.
    static let hzThreshold: UInt32 = 100_000_000

    /// Decodes a `pmgr` `voltage-states*` property: 8-byte (frequency, voltage) pairs, frequency as a
    /// little-endian UInt32 in Hz (as on M3) or kHz. Returns MHz.
    public static func dvfsTable(_ data: Data) -> [Double] {
        var table: [Double] = []
        table.reserveCapacity(data.count / 8)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset + 8 <= raw.count {
                let freq = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                table.append(freq >= hzThreshold ? Double(freq) / 1e6 : Double(freq) / 1e3)
                offset += 8
            }
        }
        return table
    }

    /// Residency-weighted mean MHz over the active states of one channel. The k-th active state maps to
    /// `table[min(k, table.count - 1)]`. Nil when the table is empty or nothing was active.
    public static func effectiveMHz(states: [(name: String, residency: Int64)], table: [Double]) -> (mhz: Double, active: Int64)? {
        guard !table.isEmpty else { return nil }
        var active: Int64 = 0
        var weighted = 0.0
        var k = 0
        for state in states where !inactiveStates.contains(state.name) {
            weighted += Double(state.residency) * table[min(k, table.count - 1)]
            active += state.residency
            k += 1
        }
        guard active > 0 else { return nil }
        return (weighted / Double(active), active)
    }

    /// Cluster MHz: the per-core values weighted by their active residency. Nil when no core was active.
    public static func clusterMHz(_ cores: [(mhz: Double, active: Int64)]) -> Double? {
        var total: Int64 = 0
        var weighted = 0.0
        for core in cores where core.active > 0 {
            total += core.active
            weighted += core.mhz * Double(core.active)
        }
        guard total > 0 else { return nil }
        return weighted / Double(total)
    }

    /// Converts an energy delta in the channel's unit (`mJ`, `uJ`, `nJ`) over `seconds` to watts.
    public static func watts(energy: Int64, unit: String, seconds: Double) -> Double? {
        guard seconds > 0 else { return nil }
        let divisor: Double
        switch unit {
        case "mJ": divisor = 1e3
        case "uJ": divisor = 1e6
        case "nJ": divisor = 1e9
        default: return nil
        }
        return Double(energy) / divisor / seconds
    }
}

/// Zero-energy rule: a power channel that has only ever read 0 is unavailable (nil), not 0 W.
/// Once any value above 0 has been seen, values pass through unchanged, including 0.
public struct EnergyLatch: Sendable {
    private var seenNonZero = false

    public init() {}

    public mutating func pass(_ watts: Double?) -> Double? {
        guard let watts else { return nil }
        if watts > 0 { seenNonZero = true }
        return seenNonZero ? watts : nil
    }
}

/// A rail of the Energy Model that is not the GPU, which has its own path.
public enum EnergyRail: Sendable {
    case cpu, neuralEngine, memory
}

/// Which Energy Model channels make up each rail. Names are those of Apple Silicon Macs: the SoC-wide
/// `CPU Energy`, `ANE` for the Neural Engine and `DRAM` for memory. A name with only digits after
/// `ANE` or `DRAM` is another instance of the same rail; the readings of one rail are summed.
public enum IOReportEnergyChannels {
    public static func rail(for name: String) -> EnergyRail? {
        if name == "CPU Energy" { return .cpu }
        if isInstance(name, of: "ANE") { return .neuralEngine }
        if isInstance(name, of: "DRAM") { return .memory }
        return nil
    }

    private static func isInstance(_ name: String, of prefix: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        return name.dropFirst(prefix.count).allSatisfy { $0 >= "0" && $0 <= "9" }
    }
}

/// One `EnergyLatch` per rail, so a rail that has never drawn power stays unavailable on its own.
public struct EnergyRailLatches: Sendable {
    private var cpu = EnergyLatch()
    private var neuralEngine = EnergyLatch()
    private var memory = EnergyLatch()

    public init() {}

    public mutating func pass(_ rails: EnergyRails) -> EnergyRails {
        EnergyRails(cpu: cpu.pass(rails.cpu), neuralEngine: neuralEngine.pass(rails.neuralEngine), memory: memory.pass(rails.memory))
    }
}
