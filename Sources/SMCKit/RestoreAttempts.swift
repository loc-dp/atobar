import Foundation

/// Puts several things back, trying each one more than once, within a limit of time.
///
/// Everything is tried once before anything is tried again, so one stuck item cannot use up the time of
/// the others. The pause in between is what lets a short fault of the SMC pass: a refused write fails at
/// once, and without a pause every attempt would hit the same fault.
struct RestoreAttempts {
    struct Item {
        /// The most time one attempt takes, in seconds.
        let longest: TimeInterval
        let restore: () throws -> Void
    }

    /// Attempts per item while there is time.
    static let maxAttempts = 5
    /// Seconds between two rounds of attempts.
    static let pauseSeconds: TimeInterval = 0.2
    /// Seconds within which a second or later attempt must fit. The app waits 5 s for the helper to exit, and
    /// the rest is for the overhead. The first attempts are always made: in a session, 4.4 s of waiting at
    /// most.
    static let timeLimit: TimeInterval = 4.5

    static func realPause() {
        usleep(useconds_t(pauseSeconds * 1_000_000))
    }

    let awakeSeconds: () -> TimeInterval
    let pause: () -> Void

    /// Runs one attempt. A Mac that lacks the key has nothing to put back, so that counts as restored. An SMC
    /// that did not answer throws something else.
    static func restores(_ attempt: () throws -> Void) -> Bool {
        do {
            try attempt()
            return true
        } catch {
            return error as? SMCBatteryError == .unsupported
        }
    }

    /// True when every item was restored.
    func run(_ items: [Item]) -> Bool {
        let began = awakeSeconds()
        func isTimeLeft(for item: Item) -> Bool {
            awakeSeconds() - began + item.longest <= Self.timeLimit
        }
        var failing = items
        for attempt in 0..<Self.maxAttempts {
            if attempt > 0 {
                guard failing.contains(where: isTimeLeft) else { break }
                pause()
            }
            failing = failing.filter { item in
                guard attempt == 0 || isTimeLeft(for: item) else { return true }
                return !Self.restores(item.restore)
            }
        }
        return failing.isEmpty
    }
}
