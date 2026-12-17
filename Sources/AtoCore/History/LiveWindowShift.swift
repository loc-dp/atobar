import Foundation

/// Keeps a pinned or selected chart slot on the same sample while a live window scrolls.
/// Live slots are positions in a window that moves left as samples arrive, so an index held
/// across redraws has to move with it.
public enum LiveWindowShift {
    /// The slot a sample sat in after `newSamples` arrivals; nil once it scrolled off the start.
    public static func shifted(index: Int, by newSamples: Int) -> Int? {
        let moved = index - max(0, newSamples)
        return moved >= 0 ? moved : nil
    }

    /// A selected range after `newSamples` arrivals. The part that scrolled off is cut; nil when
    /// none of it is left.
    public static func shifted(range: ClosedRange<Int>, by newSamples: Int) -> ClosedRange<Int>? {
        let upper = range.upperBound - max(0, newSamples)
        guard upper >= 0 else { return nil }
        return max(0, range.lowerBound - max(0, newSamples))...upper
    }

    /// How many samples the window advanced between two reads, nil when `new` cannot follow from `old`.
    /// For a full-size `new`, a shift equal to `capacity` always fits, so unrelated data yields
    /// `capacity` (the caller then drops the pin). A shorter `new` admits only one shift, so unrelated
    /// data yields nil there, as does a shrinking count or an oversize array.
    ///
    /// `new` is `old` plus `k` appended samples, kept to the last `capacity`. Flat data matches
    /// several `k`; `expected` (what the elapsed time suggests) picks the closest, the smaller on a tie.
    public static func newSamples(old: [Double?], new: [Double?], capacity: Int, expected: Int = 0) -> Int? {
        guard capacity > 0, new.count <= capacity, old.count <= capacity else { return nil }
        var best: Int?
        for k in 0...capacity {
            guard new.count == min(capacity, old.count + k) else { continue }
            let dropped = max(0, old.count + k - capacity)
            guard Array(old.dropFirst(dropped)) == Array(new.prefix(old.count - dropped)) else { continue }
            if best == nil || abs(k - expected) < abs(best! - expected) { best = k }
        }
        return best
    }

    /// The slot nearest a chart position, nil for a position that is not a finite number
    /// (a zero-width plot). Positions off either end clamp to the first or last slot.
    public static func slotIndex(forPosition value: Double, slots: Int) -> Int? {
        guard value.isFinite, slots > 0 else { return nil }
        let clamped = min(Double(slots - 1), max(0, value.rounded()))
        return Int(clamped)
    }

    /// The slot to read for a pointer at `index`: that slot when it has data, else the closest one
    /// that does within 1/72 of the window (about 4 points). A stored window has hundreds of slots,
    /// each under a point wide, so a lone mark could otherwise hardly be hit. Nil when none is near.
    public static func nearestSlot(to index: Int, slots: Int, hasData: (Int) -> Bool) -> Int? {
        for distance in 0...max(0, slots / 72) {
            for candidate in [index + distance, index - distance]
            where candidate >= 0 && candidate < slots && hasData(candidate) {
                return candidate
            }
        }
        return nil
    }
}
