import Foundation

/// Decides whether quitting waits for the battery, and ends that wait once. Apart from AppKit, so it can be
/// tested.
///
/// The fans are released before anything waits, because a logout may end AtoBar at any moment.
@MainActor
public final class QuitSequence {
    public enum Answer: Equatable { case now, later }

    private enum Phase { case running, waiting, over }

    private let limit: TimeInterval
    private var phase = Phase.running
    private var deadline: TimeInterval = 0

    /// `limit` is the longest the battery may keep the app from quitting, in seconds.
    public init(limit: TimeInterval = 3) {
        self.limit = limit
    }

    /// The fans are released and the app waits to quit, so nothing may take them back.
    public var hasBegun: Bool { phase != .running }

    /// The answer to "may the app quit?". `prepare` runs before this returns and gets what to call, from any
    /// thread, when it is done. After `later`, `reply` is called once: then, or when `limit` has passed,
    /// whichever is first, and never before this returns.
    ///
    /// Nothing here needs the main queue. When a block on that queue asked the app to quit, AppKit waits inside
    /// that block, and nothing else on the queue runs before the reply.
    ///
    /// With `needsTime` false nothing is called, and the app quits the way it does without battery control.
    public func begin(
        needsTime: Bool,
        releaseFans: () -> Void,
        prepare: (_ isReady: @escaping @Sendable () -> Void) -> Void,
        reply: @escaping @MainActor () -> Void
    ) -> Answer {
        switch phase {
        case .over: return .now
        // The reply that is due answers this one as well.
        case .waiting: return .later
        case .running: break
        }
        guard needsTime else { return .now }
        phase = .waiting
        releaseFans()
        deadline = Self.uptime + limit
        let finish: @Sendable () -> Void = { MainActor.assumeIsolated { self.finish(reply) } }
        RunLoop.main.add(Timer(timeInterval: limit, repeats: false) { _ in finish() }, forMode: .common)
        prepare {
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, finish)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return .later
    }

    private func finish(_ reply: () -> Void) {
        guard phase == .waiting else { return }
        phase = .over
        reply()
    }

    /// For when the app ends now. When the user quits again during the wait, AppKit ends the app without
    /// asking and without the reply, so the rest of the wait happens here, blocking, until `isReady`.
    public func waitOutTheRest(until isReady: () -> Bool) {
        guard phase == .waiting else { return }
        phase = .over
        while !isReady(), Self.uptime < deadline { usleep(20_000) }
    }

    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
}
