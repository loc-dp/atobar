import Foundation
import AtoCore

/// A history store with 30 days of plausible, fixed rows ending at `DemoClock.now`: a working-day
/// rhythm (busy by day, quiet at night) plus seeded noise. Reads only; writes are ignored.
public final class DemoHistoryStore: HistoryStoring, @unchecked Sendable {
    private let scene: DemoBatteryScene?

    /// With a `scene` the battery's last hours lead up to it.
    public init(battery scene: DemoBatteryScene? = nil) { self.scene = scene }

    public func write(_ buckets: [MetricBucket]) async {}
    public func deleteAll() async {}
    public func close() async {}

    public func rows(tier: HistoryTier, from: Int, through: Int) async -> [HistoryRow] {
        let end = tier.align(Int(DemoClock.now.timeIntervalSince1970))
        let step = tier.bucketSeconds
        let earliest = max(from, end - tier.retentionSeconds)
        let last = min(through, end)
        guard last >= earliest else { return [] }
        var ts = tier.align(earliest)
        if ts < earliest { ts += step }
        var out: [HistoryRow] = []
        while ts <= last {
            var values = Self.values(at: ts, tier: tier)
            // The end of the bucket, so that the newest one holds the scene's percentage.
            let secondsAgo = max(0, Int(DemoClock.now.timeIntervalSince1970) - ts - step)
            if let scene, let percent = scene.percent(secondsAgo: secondsAgo) {
                values[.batteryPercent] = percent
                // Only the hours the scene tells; the days before it are nobody's scene.
                if let limit = scene.chargeLimit { values[.chargeLimit] = Double(limit) }
            }
            out.append(HistoryRow(ts: ts, values: values))
            ts += step
        }
        return out
    }

    public func appUsage(tier: HistoryTier, from: Int, through: Int) async -> [AppUsageBucket] {
        let gib = 1_073_741_824.0
        return await rows(tier: tier, from: from, through: through).map { row in
            let cpu = row.values[.cpu] ?? 0
            func app(_ path: String, _ name: String, _ value: Double) -> AppUsage {
                AppUsage(key: path, name: name, value: value)
            }
            return AppUsageBucket(ts: row.ts, samples: 6, apps: [
                .cpu: [app("/Applications/Xcode.app", "Xcode", cpu * 0.46), app("/Applications/Safari.app", "Safari", cpu * 0.21),
                       app("proc:node", "node", cpu * 0.09)],
                .memory: [app("/Applications/Xcode.app", "Xcode", 3.1 * gib), app("/Applications/Safari.app", "Safari", 2.4 * gib),
                          app("proc:node", "node", 0.6 * gib)]
            ])
        }
    }

    /// A pure function of the timestamp, so overlapping reads agree and nothing is stored.
    static func values(at ts: Int, tier: HistoryTier) -> [HistoryMetric: Double] {
        var rng = DemoRandom(seed: UInt64(truncatingIfNeeded: ts) &* 31 &+ UInt64(tier.rawValue))
        let local = ts + 7 * 3600
        let hour = Double(local % 86_400) / 3600
        let weekday = ((local / 86_400) + 4) % 7          // 0 = Sunday
        let working = weekday >= 1 && weekday <= 5
        // Smooth day curve peaking mid-afternoon; flatter on weekends.
        let day = max(0, sin((hour - 6) / 16 * .pi))
        let load = day * (working ? 1 : 0.45)
        let jitter = { (amount: Double) in rng.unit() * amount }

        let cpu = clamp(9 + 26 * load + jitter(5), 2, 95)
        let perf = clamp(cpu * 1.2 + jitter(3), 1, 98)
        let eff = clamp(cpu * 0.75 + jitter(3), 1, 98)
        let temperature = clamp(40 + 0.35 * cpu + jitter(1.5), 35, 85)
        return [
            .cpu: cpu,
            .cpuPerf: perf,
            .cpuEff: eff,
            .gpu: clamp(5 + 18 * load + jitter(4), 1, 90),
            .memory: clamp(28 + 10 * load + jitter(2), 10, 80),
            .diskRead: max(0, 3e6 + 22e6 * load + jitter(4e6)),
            .diskWrite: max(0, 1.5e6 + 11e6 * load + jitter(2e6)),
            .netDown: max(0, 0.4e6 + 2.6e6 * load + jitter(0.5e6)),
            .netUp: max(0, 40e3 + 220e3 * load + jitter(40e3)),
            .ping: clamp(12 + jitter(3) + (rng.unit() > 0.96 ? 25 : 0), 6, 80),
            .temperature: temperature,
            .systemPower: clamp(5 + 9 * load + jitter(1), 3, 40),
            .fanRPM: clamp(1_250 + max(0, temperature - 50) * 60 + jitter(40), 1_200, 5_800),
            .batteryPercent: clamp(86 - 30 * load + jitter(4), 20, 100),
            .onAC: working && hour < 12 ? 1 : 0
        ]
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, v)) }
}
