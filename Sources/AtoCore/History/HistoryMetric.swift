import Foundation
import SettingsKit

/// One metric kept in the long history database. The raw value is the column name.
public enum HistoryMetric: String, CaseIterable, Sendable {
    case cpu, cpuPerf = "cpu_perf", cpuEff = "cpu_eff", gpu, memory
    case diskRead = "disk_read", diskWrite = "disk_write", netDown = "net_down", netUp = "net_up", ping
    case temperature, systemPower = "system_power", fanRPM = "fan_rpm"
    case batteryPercent = "battery_percent", onAC = "on_ac", chargeLimit = "charge_limit"

    public var column: String { rawValue }

    public var csvHeader: String {
        switch self {
        case .cpu: return "cpu_percent"
        case .cpuPerf: return "cpu_perf_percent"
        case .cpuEff: return "cpu_eff_percent"
        case .gpu: return "gpu_percent"
        case .memory: return "memory_pressure_percent"
        case .diskRead: return "disk_read_bytes_per_s"
        case .diskWrite: return "disk_write_bytes_per_s"
        case .netDown: return "net_down_bytes_per_s"
        case .netUp: return "net_up_bytes_per_s"
        case .ping: return "ping_ms"
        case .temperature: return "temperature_c"
        case .systemPower: return "system_power_w"
        case .fanRPM: return "fan_rpm"
        case .batteryPercent: return "battery_percent"
        case .onAC: return "on_ac_fraction"
        case .chargeLimit: return "Charge limit (%)"
        }
    }

    public var module: ModuleID {
        switch self {
        case .cpu, .cpuPerf, .cpuEff: return .cpu
        case .gpu: return .gpu
        case .memory: return .memory
        case .diskRead, .diskWrite: return .disks
        case .netDown, .netUp, .ping: return .network
        case .temperature, .systemPower, .fanRPM: return .sensors
        case .batteryPercent, .onAC, .chargeLimit: return .power
        }
    }

    /// Values to record from one snapshot. Only metrics whose module is in `sampled`;
    /// `ping` only when `pingRecordable`; nil-valued sources are left out.
    public static func values(
        from s: TelemetrySnapshot,
        sampled: Set<ModuleID>,
        pingRecordable: Bool
    ) -> [HistoryMetric: Double] {
        var out: [HistoryMetric: Double] = [:]
        if sampled.contains(.cpu) {
            out[.cpu] = s.cpu.totalPercent
            if !s.cpu.cores.isEmpty {
                out[.cpuPerf] = s.cpu.performancePercent
                out[.cpuEff] = s.cpu.efficiencyPercent
            }
        }
        if sampled.contains(.gpu) { out[.gpu] = s.gpu.utilizationPercent }
        if sampled.contains(.memory) { out[.memory] = s.memory.pressurePercent }
        if sampled.contains(.disks) {
            out[.diskRead] = s.disk.readBytesPerSec
            out[.diskWrite] = s.disk.writeBytesPerSec
        }
        if sampled.contains(.network) {
            out[.netDown] = s.network.downloadBytesPerSec
            out[.netUp] = s.network.uploadBytesPerSec
            if pingRecordable, let ms = s.network.pingLatencyMs { out[.ping] = ms }
        }
        if sampled.contains(.sensors) {
            if let t = s.sensors.cpuTemperatureCelsius { out[.temperature] = t }
            if let w = s.sensors.reading(id: "PSTR")?.value { out[.systemPower] = w }
            if let rpm = s.sensors.fans.map(\.currentRPM).max() { out[.fanRPM] = rpm }
        }
        if sampled.contains(.power), s.battery.hasBattery {
            out[.batteryPercent] = s.battery.chargePercent
            out[.onAC] = s.battery.hasExternalPower ? 1 : 0
            if let limit = s.battery.chargeLimit { out[.chargeLimit] = Double(limit) }
        }
        return out.filter { metric, value in
            guard value.isFinite else { return false }
            switch metric {
            case .diskRead, .diskWrite, .netDown, .netUp: return value <= maxPlausibleRate
            default: return true
            }
        }
    }

    /// Disk and network rates above this (100 GB/s) are counter glitches, not traffic; they are
    /// treated as missing so one bad sample cannot flatten a chart's scale.
    static let maxPlausibleRate = 1e11
}
