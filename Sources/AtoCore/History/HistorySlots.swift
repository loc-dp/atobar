import Foundation

/// Turns stored rows into fixed chart slots and thins them for drawing.
public enum HistorySlots {
    /// One slot per bucket in the window ending at the bucket containing `now`; missing buckets are nil.
    public static func align(
        rows: [HistoryRow],
        metric: HistoryMetric,
        tier: HistoryTier,
        slotCount: Int,
        now: Date
    ) -> [Double?] {
        guard slotCount > 0 else { return [] }
        let size = tier.bucketSeconds
        let last = tier.align(Int(now.timeIntervalSince1970.rounded(.down)))
        let first = last - (slotCount - 1) * size
        var slots = [Double?](repeating: nil, count: slotCount)
        for row in rows {
            guard row.ts >= first, row.ts <= last, (row.ts - first) % size == 0,
                  let value = row.values[metric], value.isFinite else { continue }
            slots[(row.ts - first) / size] = value
        }
        return slots
    }

    /// Marks a persistent chart draws at most.
    public static let maxChartMarks = 300

    /// Slots folded into one mark: ceil(count / maxMarks).
    public static func groupSize(count: Int, maxMarks: Int) -> Int {
        guard maxMarks > 0, count > maxMarks else { return 1 }
        return (count + maxMarks - 1) / maxMarks
    }

    /// Groups of `groupSize` consecutive slots → mean of non-nil, nil when all nil. Keeps count ≤ maxMarks.
    /// Groups are anchored at the newest slot: the newest group always ends at the last slot and
    /// a short group, if any, is the oldest, so the newest mark stays put as time advances.
    public static func downsample(_ values: [Double?], maxMarks: Int) -> [Double?] {
        guard maxMarks > 0 else { return [] }
        guard values.count > maxMarks else { return values }
        let group = groupSize(count: values.count, maxMarks: maxMarks)
        var marks: [Double?] = []
        var end = values.count
        while end > 0 {
            let start = max(0, end - group)
            let present = values[start..<end].compactMap { $0 }
            marks.append(present.isEmpty ? nil : present.reduce(0, +) / Double(present.count))
            end = start
        }
        return marks.reversed()
    }

    /// The apps behind each mark that `align` followed by `downsample` gives for the same window, so
    /// index i names the apps of mark i. Marks with nothing stored hold an empty list.
    static func appMarks(
        _ buckets: [AppUsageBucket], tier: HistoryTier, slotCount: Int, maxMarks: Int, now: Date
    ) -> [AppUsageKind: [[AppUsage]]] {
        guard slotCount > 0, maxMarks > 0 else { return [:] }
        let size = tier.bucketSeconds
        let last = tier.align(Int(now.timeIntervalSince1970.rounded(.down)))
        let first = last - (slotCount - 1) * size
        let group = groupSize(count: slotCount, maxMarks: maxMarks)
        let marks = (slotCount + group - 1) / group
        var byMark: [Int: [AppUsageBucket]] = [:]
        for bucket in buckets where bucket.ts >= first && bucket.ts <= last {
            byMark[marks - 1 - (last - bucket.ts) / size / group, default: []].append(bucket)
        }
        var out: [AppUsageKind: [[AppUsage]]] = [:]
        for kind in AppUsageKind.allCases { out[kind] = Array(repeating: [], count: marks) }
        for (mark, buckets) in byMark {
            guard let combined = AppUsageBucket.combined(buckets, ts: buckets[0].ts) else { continue }
            for (kind, apps) in combined.apps { out[kind]?[mark] = apps }
        }
        return out
    }

    /// The newest bucket of a window read at `now`: the last one of the mark `now` falls in. Marks
    /// therefore start on fixed multiples of their length and hold the same buckets on every read;
    /// counted back from `now` itself, each minute would regroup them and a spike's height would change.
    public static func windowEnd(now: Date, tier: HistoryTier, group: Int) -> Date {
        let span = tier.bucketSeconds * max(1, group)
        let epoch = Int(now.timeIntervalSince1970.rounded(.down))
        let offset = ((epoch % span) + span) % span
        return Date(timeIntervalSince1970: TimeInterval(epoch - offset + span - tier.bucketSeconds))
    }

    /// Start of the time a displayed mark covers, in a window that ends at `end` (`windowEnd`).
    public static func markDate(index: Int, marks: Int, tier: HistoryTier, group: Int, end: Date) -> Date {
        let newest = tier.align(Int(end.timeIntervalSince1970.rounded(.down)))
        let buckets = (marks - index) * group - 1
        return Date(timeIntervalSince1970: TimeInterval(newest - buckets * tier.bucketSeconds))
    }

    /// Where mark `index` of a window that ended at `old` sits once the window ends at `new`; nil when
    /// it has left the window.
    public static func movedMark(_ index: Int, marks: Int, tier: HistoryTier, group: Int, from old: Date, to new: Date) -> Int? {
        let span = Double(tier.bucketSeconds * max(1, group))
        let moved = index - Int((new.timeIntervalSince(old) / span).rounded())
        return (0..<marks).contains(moved) ? moved : nil
    }
}
