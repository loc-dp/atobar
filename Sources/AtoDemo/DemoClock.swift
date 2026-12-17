import Foundation

/// The one fixed "now" every demo fixture is built from. Nothing in `AtoDemo` reads the wall clock.
public enum DemoClock {
    public static let timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!

    /// 2026-12-10 09:41:00 in Asia/Ho_Chi_Minh.
    public static let now: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(
            timeZone: timeZone, year: 2026, month: 12, day: 10, hour: 9, minute: 41, second: 0
        ))!
    }()
}

/// SplitMix64: a tiny seeded generator, so generated series are identical on every run.
struct DemoRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in -1...1.
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53) * 2 - 1
    }
}
