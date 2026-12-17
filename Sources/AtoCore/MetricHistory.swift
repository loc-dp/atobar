import Foundation
import SettingsKit

/// Time window a popover chart shows. The live windows (`minute`, `fiveMinutes`, `hour`) hold the
/// same number of points, longer ones averaging more samples into each point. The persistent
/// windows (`day`, `week`, `month`) are read from the history database.
public enum HistoryRange: String, CaseIterable, Identifiable, Sendable {
    case minute
    case fiveMinutes
    case hour
    case day
    case week
    case month

    public var id: String { rawValue }

    /// The windows fed by the in-memory `TieredHistory`.
    public static let liveRanges: [HistoryRange] = [.minute, .fiveMinutes, .hour]

    /// True for the windows read from the history database.
    public var isPersistent: Bool {
        switch self {
        case .minute, .fiveMinutes, .hour: return false
        case .day, .week, .month: return true
        }
    }

    /// The database tier a persistent window reads; nil for live windows.
    public var tier: HistoryTier? {
        switch self {
        case .minute, .fiveMinutes, .hour: return nil
        case .day: return .minute
        case .week: return .fiveMinutes
        case .month: return .hour
        }
    }

    /// Points in the window: 60 for live windows, one per bucket for persistent ones.
    public var slotCount: Int {
        switch self {
        case .minute, .fiveMinutes, .hour: return TieredHistory.pointsPerRange
        case .day: return 1440
        case .week: return 2016
        case .month: return 720
        }
    }

    /// Samples averaged into one live point. Persistent windows have no such meaning (0).
    public var samplesPerPoint: Int {
        switch self {
        case .minute: return 1
        case .fiveMinutes: return 5
        case .hour: return 60
        case .day, .week, .month: return 0
        }
    }

    public var shortLabel: String {
        switch self {
        case .minute: return "1m"
        case .fiveMinutes: return "5m"
        case .hour: return "1h"
        case .day: return "24h"
        case .week: return "7d"
        case .month: return "30d"
        }
    }
}

/// One metric's history at three resolutions (per sample, 5-sample and
/// 60-sample averages), each capped at `pointsPerRange` points.
public struct TieredHistory: Sendable {
    public static let pointsPerRange = 60

    private var tiers: [RingBuffer<Double>]
    private var pending: [(sum: Double, count: Int)]

    public init() {
        tiers = HistoryRange.liveRanges.map { _ in RingBuffer(capacity: Self.pointsPerRange) }
        pending = HistoryRange.liveRanges.map { _ in (0, 0) }
    }

    public mutating func append(_ value: Double) {
        guard value.isFinite else { return }
        for (i, range) in HistoryRange.liveRanges.enumerated() {
            pending[i].sum += value
            pending[i].count += 1
            if pending[i].count >= range.samplesPerPoint {
                tiers[i].append(pending[i].sum / Double(pending[i].count))
                pending[i] = (0, 0)
            }
        }
    }

    public func values(_ range: HistoryRange) -> [Double] {
        guard let i = HistoryRange.liveRanges.firstIndex(of: range) else { return [] }
        return tiers[i].values()
    }

    public var latest: Double? { tiers[0].latest }

    /// Mean of the points in a window, nil when empty.
    public func average(_ range: HistoryRange) -> Double? {
        let v = values(range)
        guard !v.isEmpty else { return nil }
        return v.reduce(0, +) / Double(v.count)
    }
}

/// Short per-row history (one value per sample) for the rows that appear in a top list,
/// keyed by group id (bundle path or `pid:<pid>`). Rows not seen for `expiry` samples are dropped.
public struct ProcessSeries: Sendable {
    public static let capacity = 30
    public static let expiry = 30

    private var buffers: [String: RingBuffer<Double>] = [:]
    private var lastSeen: [String: Int] = [:]
    private var tick = 0

    public init() {}

    public mutating func record(_ entries: [(id: String, value: Double)]) {
        tick += 1
        for entry in entries {
            var buffer = buffers[entry.id] ?? RingBuffer(capacity: Self.capacity)
            buffer.append(entry.value)
            buffers[entry.id] = buffer
            lastSeen[entry.id] = tick
        }
        for (id, seen) in lastSeen where tick - seen > Self.expiry {
            buffers[id] = nil
            lastSeen[id] = nil
        }
    }

    public func values(for id: String) -> [Double] {
        buffers[id]?.values() ?? []
    }

    public var trackedCount: Int { buffers.count }
}

/// All histories the popovers draw.
public struct HistoryStore: Sendable {
    public var cpu = TieredHistory()
    public var cpuPerformance = TieredHistory()
    public var cpuEfficiency = TieredHistory()
    public var gpu = TieredHistory()
    public var memory = TieredHistory()
    public var diskRead = TieredHistory()
    public var diskWrite = TieredHistory()
    public var netDown = TieredHistory()
    public var netUp = TieredHistory()
    public var ping = TieredHistory()
    public var temperature = TieredHistory()
    public var systemPower = TieredHistory()
    public var batteryPercent = TieredHistory()
    /// Only while a charge limit is in force; empty otherwise.
    public var chargeLimit = TieredHistory()
    public var fanRPM = TieredHistory()

    public var processCPU = ProcessSeries()
    public var processMemory = ProcessSeries()
    public var processNetwork = ProcessSeries()
    public var processDisk = ProcessSeries()

    public init() {}

    /// Appends one snapshot. Modules in `excluding` were sampled only for the long history on
    /// this tick, so their charts here (one point per user tick) skip it.
    public mutating func record(_ s: TelemetrySnapshot, excluding: Set<ModuleID> = []) {
        if !excluding.contains(.cpu) {
            cpu.append(s.cpu.totalPercent)
            if !s.cpu.cores.isEmpty {
                cpuPerformance.append(s.cpu.performancePercent)
                cpuEfficiency.append(s.cpu.efficiencyPercent)
            }
            processCPU.record(s.cpu.topProcesses.map { ($0.id, $0.cpuPercent) })
        }
        if !excluding.contains(.gpu) {
            gpu.append(s.gpu.utilizationPercent)
        }
        if !excluding.contains(.memory) {
            memory.append(s.memory.pressurePercent)
            processMemory.record(s.memory.topProcesses.map { ($0.id, Double($0.memoryBytes)) })
        }
        if !excluding.contains(.disks) {
            diskRead.append(s.disk.readBytesPerSec)
            diskWrite.append(s.disk.writeBytesPerSec)
            processDisk.record(s.disk.topProcesses.map { ($0.id, $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec) })
        }
        if !excluding.contains(.network) {
            netDown.append(s.network.downloadBytesPerSec)
            netUp.append(s.network.uploadBytesPerSec)
            if let ms = s.network.pingLatencyMs { ping.append(ms) }
            processNetwork.record(s.network.topProcesses.map { (ProcessGroup.standaloneID(pid: $0.pid), $0.netBytesPerSec) })
        }
        if !excluding.contains(.sensors) {
            if let t = s.sensors.cpuTemperatureCelsius { temperature.append(t) }
            if let w = s.sensors.reading(id: "PSTR")?.value { systemPower.append(w) }
            if let rpm = s.sensors.fans.map(\.currentRPM).max() { fanRPM.append(rpm) }
        }
        if !excluding.contains(.power), s.battery.hasBattery {
            batteryPercent.append(s.battery.chargePercent)
            if let limit = s.battery.chargeLimit {
                chargeLimit.append(Double(limit))
            } else if chargeLimit.latest != nil {
                // No limit in force any more: the old ones would otherwise stay as the newest points.
                chargeLimit = TieredHistory()
            }
        }
    }
}
