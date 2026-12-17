import Foundation
import AtoCore

extension DemoTelemetry {
    /// The popover charts' in-memory history (the 1m, 5m and 1h windows), as if sampled once a second
    /// for the hour before `DemoClock.now`. The hour follows `DemoHistoryStore`'s minute rows, so the 1h
    /// chart matches the end of the 24h one; the last two minutes are `histories()`, so the 1m chart
    /// matches the menu bar; every series ends at the snapshot's value. Process rows get short sparklines.
    /// With a `scene` the battery follows that instead, and ends at the scene's percentage.
    public static func liveHistory(battery scene: DemoBatteryScene? = nil) -> HistoryStore {
        let s = snapshot()
        let h = histories()
        var store = HistoryStore()
        var rng = DemoRandom(seed: 41)

        /// One second-by-second hour of `metric`, shifted so it ends at `end`, with `recent` as its tail.
        func hour(_ metric: HistoryMetric, end: Double, recent: [Double] = [], jitter: Double, floor: Double = 0) -> [Double] {
            let count = TieredHistory.pointsPerRange * HistoryRange.hour.samplesPerPoint
            let nowTs = Int(DemoClock.now.timeIntervalSince1970)
            let row = { (ts: Int) in DemoHistoryStore.values(at: ts, tier: .minute)[metric] ?? end }
            // The minute rows, joined by straight lines so the 5m window has no steps.
            let base = { (ts: Int) -> Double in
                let minute = HistoryTier.minute.align(ts)
                let t = Double(ts - minute) / 60
                return row(minute) * (1 - t) + row(minute + 60) * t
            }
            let offset = end - base(nowTs)
            // Smoothed noise, so second-to-second changes look like readings rather than static.
            var wander = 0.0
            var series = (0..<count).map { i -> Double in
                wander = wander * 0.95 + rng.unit() * 0.31
                return max(floor, base(nowTs - (count - 1 - i)) + offset + wander * jitter)
            }
            series.replaceSubrange((count - recent.count)..<count, with: recent)
            series[count - 1] = end
            return series
        }
        func fill(_ path: WritableKeyPath<HistoryStore, TieredHistory>, _ values: [Double]) {
            for value in values { store[keyPath: path].append(value) }
        }

        let temperature = s.sensors.cpuTemperatureCelsius ?? 50
        let power = s.sensors.reading(id: "PSTR")?.value ?? 10
        let fan = s.sensors.fans.map(\.currentRPM).max() ?? 1_500
        fill(\.cpu, hour(.cpu, end: s.cpu.totalPercent, recent: h.cpu, jitter: 4))
        fill(\.cpuPerformance, hour(.cpuPerf, end: s.cpu.performancePercent, jitter: 5))
        fill(\.cpuEfficiency, hour(.cpuEff, end: s.cpu.efficiencyPercent, jitter: 3))
        fill(\.gpu, hour(.gpu, end: s.gpu.utilizationPercent, recent: h.gpu, jitter: 4))
        fill(\.memory, hour(.memory, end: s.memory.pressurePercent, recent: h.memory, jitter: 1))
        fill(\.diskRead, hour(.diskRead, end: s.disk.readBytesPerSec, recent: h.diskRead, jitter: 4e6))
        fill(\.diskWrite, hour(.diskWrite, end: s.disk.writeBytesPerSec, recent: h.diskWrite, jitter: 2e6))
        fill(\.netDown, hour(.netDown, end: s.network.downloadBytesPerSec, recent: h.netDown, jitter: 0.5e6, floor: 20e3))
        fill(\.netUp, hour(.netUp, end: s.network.uploadBytesPerSec, recent: h.netUp, jitter: 40e3, floor: 5e3))
        fill(\.ping, hour(.ping, end: s.network.pingLatencyMs ?? 12, jitter: 2, floor: 4))
        fill(\.temperature, hour(.temperature, end: temperature, jitter: 0.6))
        fill(\.systemPower, hour(.systemPower, end: power, jitter: 0.8, floor: 2))
        fill(\.fanRPM, hour(.fanRPM, end: fan, jitter: 15, floor: s.sensors.fans.map(\.minRPM).min() ?? 0))
        // Made in any case, so that the series after it are the same in every scene.
        var battery = hour(.batteryPercent, end: s.battery.chargePercent, jitter: 0)
        if let scene {
            battery = battery.indices.map { scene.percent(secondsAgo: battery.count - 1 - $0) ?? battery[$0] }
        }
        fill(\.batteryPercent, battery)
        if let limit = scene?.chargeLimit {
            fill(\.chargeLimit, battery.map { _ in Double(limit) })
        }

        // Thirty ticks per process row: a gentle wander ending at the row's value.
        func sparklines(_ rows: [(id: String, value: Double)]) -> [[(id: String, value: Double)]] {
            var drift = rows.map { _ in 0.0 }
            return (0..<ProcessSeries.capacity).map { tick in
                let last = tick == ProcessSeries.capacity - 1
                return rows.enumerated().map { i, row in
                    drift[i] = drift[i] * 0.7 + rng.unit() * 0.3
                    return (row.id, last ? row.value : max(0, row.value * (1 + 0.3 * drift[i])))
                }
            }
        }
        for tick in sparklines(s.cpu.topProcesses.map { ($0.id, $0.cpuPercent) }) { store.processCPU.record(tick) }
        for tick in sparklines(s.memory.topProcesses.map { ($0.id, Double($0.memoryBytes)) }) { store.processMemory.record(tick) }
        for tick in sparklines(s.disk.topProcesses.map { ($0.id, $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec) }) {
            store.processDisk.record(tick)
        }
        for tick in sparklines(s.network.topProcesses.map { (ProcessGroup.standaloneID(pid: $0.pid), $0.netBytesPerSec) }) {
            store.processNetwork.record(tick)
        }
        return store
    }
}
