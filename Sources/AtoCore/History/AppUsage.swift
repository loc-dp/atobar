import Foundation

/// What a stored list of apps is ranked by. The raw value is stored in the history database.
public enum AppUsageKind: Int, CaseIterable, Sendable {
    /// Percent of the whole Mac (all cores together), the scale of the CPU chart.
    case cpu = 1
    /// Memory footprint in bytes.
    case memory = 2

    /// Usage below this is not worth naming.
    var floor: Double {
        switch self {
        case .cpu: return 0.1
        case .memory: return 16 * 1_048_576
        }
    }
}

/// One app's usage at a moment, or its mean over a time bucket.
public struct AppUsage: Equatable, Sendable {
    /// The bundle path, or `proc:<name>` for a process outside any app. It holds no PID, so a
    /// process that restarts stays the same entry.
    public let key: String
    public let name: String
    public let value: Double

    public init(key: String, name: String, value: Double) {
        self.key = key
        self.name = name
        self.value = value
    }

    /// The app to draw an icon for; nil for a process outside any app.
    public var bundlePath: String? { key.hasPrefix("proc:") ? nil : key }
}

public typealias AppUsageLists = [AppUsageKind: [AppUsage]]

/// Per-app means over one aligned time bucket.
public struct AppUsageBucket: Equatable, Sendable {
    /// Apps kept per kind in a stored bucket.
    public static let limit = 5

    public let ts: Int
    /// How many measurements the means cover; weights the bucket when buckets are combined.
    public let samples: Int
    public let apps: AppUsageLists

    public init(ts: Int, samples: Int, apps: AppUsageLists) {
        self.ts = ts
        self.samples = samples
        self.apps = apps
    }

    /// Sample-weighted means over `buckets`, highest first, at most `limit` per kind. An app
    /// missing from a bucket counts as 0 there. Nil when the buckets hold no measurement.
    static func combined(_ buckets: [AppUsageBucket], ts: Int, limit: Int = limit) -> AppUsageBucket? {
        let total = buckets.reduce(0) { $0 + $1.samples }
        guard total > 0 else { return nil }
        var sums = AppUsageSums()
        for bucket in buckets { sums.add(bucket.apps, weight: Double(bucket.samples)) }
        return AppUsageBucket(ts: ts, samples: total, apps: sums.means(over: Double(total), limit: limit))
    }
}

/// Weighted running sums per app.
struct AppUsageSums: Sendable {
    private struct Entry {
        var name: String
        var sum: Double
    }

    private var entries: [AppUsageKind: [String: Entry]] = [:]

    mutating func add(_ lists: AppUsageLists, weight: Double = 1) {
        for (kind, apps) in lists {
            for app in apps where app.value.isFinite && app.value > 0 {
                entries[kind, default: [:]][app.key, default: Entry(name: app.name, sum: 0)].sum += app.value * weight
            }
        }
    }

    func means(over total: Double, limit: Int) -> AppUsageLists {
        entries.compactMapValues { byKey -> [AppUsage]? in
            let ranked = byKey
                .map { AppUsage(key: $0.key, name: $0.value.name, value: $0.value.sum / total) }
                .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .prefix(limit)
            return ranked.isEmpty ? nil : Array(ranked)
        }
    }
}

extension AppUsageKind {
    /// The usage lists of one process pass. `cores` is the number of logical cores: a group's CPU is
    /// in percent of one core, a stored share in percent of the whole Mac.
    static func lists(groups: [ProcessGroup], cores: Int) -> AppUsageLists {
        var sums = AppUsageSums()
        for group in groups {
            let key = group.bundlePath ?? "proc:\(group.displayName)"
            sums.add([
                .cpu: [AppUsage(key: key, name: group.displayName, value: group.cpuPercent / Double(max(1, cores)))],
                .memory: [AppUsage(key: key, name: group.displayName, value: Double(group.memoryBytes))]
            ])
        }
        var lists = sums.means(over: 1, limit: .max)
        for (kind, apps) in lists { lists[kind] = apps.filter { $0.value >= kind.floor } }
        return lists
    }
}
