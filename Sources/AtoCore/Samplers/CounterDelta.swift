import Foundation

/// Pure arithmetic for turning monotonic byte counters into per-interval deltas.
enum CounterDelta {
    /// Largest delta still believed to be a real wrap (2 GiB in one sample). A bigger modular
    /// delta is an interface reset (the counter dropped), which counts as 0.
    static let maxPlausibleWrapDelta: UInt64 = 1 << 31

    /// Delta of a 32-bit counter (`if_data` byte counts) that wraps every 4 GiB.
    static func wrapping32(current: UInt64, previous: UInt64) -> UInt64 {
        let now = UInt32(truncatingIfNeeded: current)
        let before = UInt32(truncatingIfNeeded: previous)
        let delta = UInt64(now &- before)
        return delta > maxPlausibleWrapDelta ? 0 : delta
    }

    /// Delta of a 64-bit total that should only grow. A falling total (disk ejected, counter
    /// reset) is a reset, not a wrap, so the interval counts as 0.
    static func resetting(current: UInt64, previous: UInt64) -> UInt64 {
        current >= previous ? current - previous : 0
    }
}

/// Per-interface byte counters turned into wrap-safe deltas and 64-bit session totals. The raw
/// `if_data` counters are 32-bit, so a total built from them would restart at every 4 GiB.
struct InterfaceCounterTracker {
    struct Advance: Equatable {
        var rxDelta: UInt64
        var txDelta: UInt64
        var totalRx: UInt64
        var totalTx: UInt64
    }

    private var previous: [String: (rx: UInt64, tx: UInt64)] = [:]
    private var totals: [String: (rx: UInt64, tx: UInt64)] = [:]

    /// Records the raw counters read for `name`. The first reading of an interface counts as 0
    /// (there is nothing to subtract from), so totals cover the time the app has watched it.
    mutating func advance(name: String, rx: UInt64, tx: UInt64) -> Advance {
        var rxDelta: UInt64 = 0
        var txDelta: UInt64 = 0
        if let prev = previous[name] {
            rxDelta = CounterDelta.wrapping32(current: rx, previous: prev.rx)
            txDelta = CounterDelta.wrapping32(current: tx, previous: prev.tx)
        }
        previous[name] = (rx, tx)
        let old = totals[name] ?? (0, 0)
        let total = (rx: old.rx &+ rxDelta, tx: old.tx &+ txDelta)
        totals[name] = total
        return Advance(rxDelta: rxDelta, txDelta: txDelta, totalRx: total.rx, totalTx: total.tx)
    }
}
