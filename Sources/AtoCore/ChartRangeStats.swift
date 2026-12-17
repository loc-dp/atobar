import Foundation

/// Min, average and peak of a dragged range on a history chart.
public struct ChartRangeStats: Equatable, Sendable {
    public let min: Double
    public let average: Double
    public let peak: Double
    public let count: Int

    public init(min: Double, average: Double, peak: Double, count: Int) {
        self.min = min
        self.average = average
        self.peak = peak
        self.count = count
    }

    /// `values` are right-aligned into `slots` slots, as HistoryChart draws them (only the
    /// newest `slots` values are shown). `slotRange` is in slot indices; slots before the
    /// data start are ignored. nil when no data falls in the range.
    public static func compute(values: [Double], slots: Int, slotRange: ClosedRange<Int>) -> ChartRangeStats? {
        compute(values: values.map { Optional($0) }, slots: slots, slotRange: slotRange)
    }

    /// Same, for slots that may be empty (nil): gaps are skipped, `count` counts only real values.
    public static func compute(values: [Double?], slots: Int, slotRange: ClosedRange<Int>) -> ChartRangeStats? {
        let drawn = values.suffix(slots)
        guard !drawn.isEmpty else { return nil }
        let offset = slots - drawn.count
        let lower = Swift.max(slotRange.lowerBound, offset)
        let upper = Swift.min(slotRange.upperBound, slots - 1)
        guard lower <= upper else { return nil }
        let inRange = drawn.dropFirst(lower - offset).prefix(upper - lower + 1).compactMap { $0 }
        guard let low = inRange.min(), let high = inRange.max() else { return nil }
        return ChartRangeStats(
            min: low,
            average: inRange.reduce(0, +) / Double(inRange.count),
            peak: high,
            count: inRange.count
        )
    }
}
