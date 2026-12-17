import Foundation

/// A bucket size of the long history database and how long it is kept.
public enum HistoryTier: Int, CaseIterable, Sendable {
    case minute = 1, fiveMinutes = 2, hour = 3

    public var bucketSeconds: Int {
        switch self {
        case .minute: return 60
        case .fiveMinutes: return 300
        case .hour: return 3600
        }
    }

    public var retentionSeconds: Int {
        switch self {
        case .minute: return 86_400
        case .fiveMinutes: return 604_800
        case .hour: return 2_592_000
        }
    }

    /// Floors a Unix timestamp to the start of its bucket.
    public func align(_ epoch: Int) -> Int {
        let r = epoch % bucketSeconds
        return epoch - (r < 0 ? r + bucketSeconds : r)
    }
}

/// Per-metric means over one aligned time bucket. A metric missing from the maps had no samples.
public struct MetricBucket: Equatable, Sendable {
    public let ts: Int
    public var means: [HistoryMetric: Double]
    public var counts: [HistoryMetric: Int]
    /// The apps behind this minute; nil when none were measured. Only a bucket on its way to the
    /// store carries it: rows read back for the charts do not.
    public var usage: AppUsageBucket?

    public init(
        ts: Int, means: [HistoryMetric: Double] = [:], counts: [HistoryMetric: Int] = [:], usage: AppUsageBucket? = nil
    ) {
        self.ts = ts
        self.means = means
        self.counts = counts
        self.usage = usage
    }

    /// Count-weighted combination per metric; keeps this bucket's `ts`. App usage is left out: the
    /// store combines it on its own.
    public func merged(with other: MetricBucket) -> MetricBucket {
        var means = self.means
        var counts = self.counts
        for (metric, otherCount) in other.counts where otherCount > 0 {
            guard let otherMean = other.means[metric] else { continue }
            let myCount = counts[metric] ?? 0
            if myCount > 0, let myMean = means[metric] {
                let total = myCount + otherCount
                means[metric] = (myMean * Double(myCount) + otherMean * Double(otherCount)) / Double(total)
                counts[metric] = total
            } else {
                means[metric] = otherMean
                counts[metric] = otherCount
            }
        }
        return MetricBucket(ts: ts, means: means, counts: counts)
    }
}

/// Averages ticks into one-minute buckets, per metric.
public struct HistoryAccumulator: Sendable {
    private var openTs: Int?
    private var sums: [HistoryMetric: Double] = [:]
    private var counts: [HistoryMetric: Int] = [:]
    private var usageSums = AppUsageSums()
    private var usageSamples = 0

    public init() {}

    /// Adds one tick. Returns the finished bucket when `date` is in a later minute than the
    /// open one, or in an earlier one (clock moved back); the new tick then opens a fresh bucket.
    /// `usage` is what each app used, on the ticks that measured it.
    public mutating func add(
        _ values: [HistoryMetric: Double], usage: AppUsageLists? = nil, at date: Date
    ) -> MetricBucket? {
        let ts = HistoryTier.minute.align(Int(date.timeIntervalSince1970))
        var finished: MetricBucket?
        if let open = openTs, open != ts {
            finished = drain()
        }
        openTs = ts
        for (metric, value) in values where value.isFinite {
            sums[metric, default: 0] += value
            counts[metric, default: 0] += 1
        }
        if let usage {
            usageSums.add(usage)
            usageSamples += 1
        }
        return finished
    }

    /// The open partial minute, emptied; nil when nothing was added.
    public mutating func drain() -> MetricBucket? {
        defer {
            openTs = nil
            sums = [:]
            counts = [:]
            usageSums = AppUsageSums()
            usageSamples = 0
        }
        guard let ts = openTs, !counts.isEmpty else { return nil }
        var means: [HistoryMetric: Double] = [:]
        for (metric, count) in counts { means[metric] = sums[metric, default: 0] / Double(count) }
        let usage = usageSamples > 0 ? AppUsageBucket(
            ts: ts, samples: usageSamples,
            apps: usageSums.means(over: Double(usageSamples), limit: AppUsageBucket.limit)
        ) : nil
        return MetricBucket(ts: ts, means: means, counts: counts, usage: usage)
    }
}
