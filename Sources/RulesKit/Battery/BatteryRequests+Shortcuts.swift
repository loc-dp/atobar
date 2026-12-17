import Foundation
import SettingsKit

/// Why a Shortcut got no result. Each case has a text for the person who runs the Shortcut.
public enum BatteryRequestFailure: Error, Equatable, Sendable {
    /// The first battery check has not finished, or AtoBar has not finished starting.
    case starting
    case controlOff, unsupported
    case blocked(BatteryPauseReason)
    /// Sailing needs room below the limit; this is the lowest limit that gives it on this Mac.
    case sailingNeedsLimit(Int)
    case busy
    case notRunning
    case nothingToDo(NothingToDischarge)

    /// `reason` words a pause reason in lower case without a full stop, to go after a colon.
    public func text(reason: (BatteryPauseReason) -> String) -> String {
        switch self {
        case .starting: return L("AtoBar is still starting.")
        case .controlOff: return L("Battery control is off in AtoBar.")
        case .unsupported: return L("This Mac does not support that.")
        case .blocked(let why): return LF("Not now: %@.", reason(why))
        case .sailingNeedsLimit(let limit): return LF("Sailing needs a limit of %d%% or more on this Mac.", limit)
        case .busy: return L("Not now: another battery activity is running.")
        case .notRunning: return L("Nothing to stop.")
        case .nothingToDo(let nothing): return nothing.text
        }
    }
}

extension BatteryRequestResult {
    /// nil when the request was carried out.
    public var failure: BatteryRequestFailure? {
        switch self {
        case .done: return nil
        case .controlOff: return .controlOff
        case .unsupported: return .unsupported
        case .blocked(let reason): return .blocked(reason)
        case .sailingNeedsLimit(let limit): return .sailingNeedsLimit(limit)
        case .busy: return .busy
        case .notRunning: return .notRunning
        case .nothingToDo(let nothing): return .nothingToDo(nothing)
        }
    }
}

extension BatteryRequests {
    /// Set once AtoBar has made its battery control, so that a Shortcut, which runs outside the views, can reach it.
    /// A Shortcut may start AtoBar, so it can run before this is set.
    public static var shared: BatteryRequests?

    /// How long a Shortcut waits for AtoBar to be ready.
    public nonisolated static let shortcutTimeout: TimeInterval = 10

    /// Polls `condition` until it holds. false when `deadline` passes first, or the task is cancelled.
    static func wait(
        until deadline: ContinuousClock.Instant, poll: Duration = .milliseconds(50), _ condition: () -> Bool
    ) async -> Bool {
        while !condition() {
            guard ContinuousClock.now < deadline, (try? await Task.sleep(for: poll)) != nil else { return false }
        }
        return true
    }

    /// Waits until the first battery check is done: before it, control is neither known to be on nor off.
    /// false when `timeout` passes first, or the task is cancelled.
    public func waitUntilReady(timeout: TimeInterval = BatteryRequests.shortcutTimeout, poll: Duration = .milliseconds(50)) async -> Bool {
        await waitUntilReady(until: ContinuousClock.now.advanced(by: .seconds(timeout)), poll: poll)
    }

    private func waitUntilReady(until deadline: ContinuousClock.Instant, poll: Duration) async -> Bool {
        await Self.wait(until: deadline, poll: poll) { controller.state.availability != .checking }
    }

    /// The requests of this launch, once they exist and are ready, within `timeout` in all.
    public static func ready(
        timeout: TimeInterval = BatteryRequests.shortcutTimeout, poll: Duration = .milliseconds(50)
    ) async throws -> BatteryRequests {
        try await ready(until: ContinuousClock.now.advanced(by: .seconds(timeout)), poll: poll)
    }

    private static func ready(until deadline: ContinuousClock.Instant, poll: Duration) async throws -> BatteryRequests {
        guard await wait(until: deadline, poll: poll, { shared != nil }), let requests = shared,
              await requests.waitUntilReady(until: deadline, poll: poll)
        else { throw BatteryRequestFailure.starting }
        return requests
    }

    /// Carries out `request` for a Shortcut: waits for AtoBar to be ready, and throws instead of doing part of it.
    /// A Shortcut is an explicit act, so it replaces a running activity as the buttons do. Returns the limit in
    /// force after a limit request.
    public func performForShortcut(
        _ request: BatteryRequest, timeout: TimeInterval = BatteryRequests.shortcutTimeout, poll: Duration = .milliseconds(50)
    ) async throws -> Int? {
        guard await waitUntilReady(timeout: timeout, poll: poll) else { throw BatteryRequestFailure.starting }
        let result = perform(request, replacing: true)
        if let failure = result.failure { throw failure }
        if case .done(let limit) = result { return limit }
        return nil
    }

    /// Whether a Shortcut should ask before it starts a discharge or a calibration: only when the start could
    /// succeed, so a question is never followed by a refusal. false when the same activity runs already.
    /// Throws what `perform` would, once ready.
    public func needsQuestion(before request: BatteryRequest) throws -> Bool {
        guard let refusal = refusal(to: request, replacing: true) else { return true }
        if let failure = refusal.failure { throw failure }
        return false
    }

    /// The state for a Shortcut that only reads: waits for AtoBar to be ready, and throws while control is off or
    /// the Mac cannot do it. With `requiringReading` it also waits for the first battery reading, within the same
    /// `timeout`, and throws `.starting` if there is none by then.
    public func stateForShortcut(
        requiringReading: Bool = false, timeout: TimeInterval = BatteryRequests.shortcutTimeout,
        poll: Duration = .milliseconds(50)
    ) async throws -> BatteryControlState {
        try await stateForShortcut(
            requiringReading: requiringReading, until: ContinuousClock.now.advanced(by: .seconds(timeout)), poll: poll
        )
    }

    private func stateForShortcut(
        requiringReading: Bool, until deadline: ContinuousClock.Instant, poll: Duration
    ) async throws -> BatteryControlState {
        guard await waitUntilReady(until: deadline, poll: poll) else { throw BatteryRequestFailure.starting }
        var state = controller.state
        guard state.availability != .unsupported else { throw BatteryRequestFailure.unsupported }
        guard state.availability == .on, settingsStore.settings.battery.enabled else { throw BatteryRequestFailure.controlOff }
        if requiringReading {
            guard await Self.wait(until: deadline, poll: poll, { controller.state.hasReading }) else {
                throw BatteryRequestFailure.starting
            }
            state = controller.state
        }
        return state
    }

    /// The limit in force: the user's, as this Mac applies it, which a Mac with the Apple limit rounds to a value
    /// it offers. The same rule as `BatteryControlState.limit`, taken from the settings so that a read right after
    /// a set does not see the state from before it.
    public func limitInForce(_ state: BatteryControlState) -> Int {
        let wanted = settingsStore.settings.battery.limit
        return state.capabilities?.nearestLimit(to: wanted) ?? wanted
    }

    /// The requests of this launch and their state for a Shortcut that only reads, under one `timeout` for all
    /// the waiting.
    public static func readyState(
        requiringReading: Bool = false, timeout: TimeInterval = BatteryRequests.shortcutTimeout,
        poll: Duration = .milliseconds(50)
    ) async throws -> (BatteryRequests, BatteryControlState) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        let requests = try await ready(until: deadline, poll: poll)
        return (requests, try await requests.stateForShortcut(requiringReading: requiringReading, until: deadline, poll: poll))
    }
}

