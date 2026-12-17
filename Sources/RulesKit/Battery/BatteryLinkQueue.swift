import Foundation

/// Control links that have been opened and not yet dealt with. Any web page can open a link as often as it likes,
/// so the queue keeps one copy of each, forgets old ones, and after the user cancels a confirmation it refuses
/// every link that would ask again for a while: a page must not be able to keep an alert on the screen.
///
/// The clock is passed in, so the rules can be tested.
public struct BatteryLinkQueue: Sendable {
    /// A link that has waited this long, for the first battery check for example, is not run late.
    public static let maxAge: TimeInterval = 60
    /// How long links that need confirmation are dropped after the user cancelled one.
    public static let cooldown: TimeInterval = 300

    private var entries: [(request: BatteryRequest, received: Date)] = []
    private var coolingUntil: Date?

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    /// Queues a link unless the same one waits already, or it needs confirmation during the cooldown.
    public mutating func enqueue(_ request: BatteryRequest, now: Date) {
        if BatteryLink.needsConfirmation(request), let end = coolingUntil, now < end { return }
        guard !entries.contains(where: { $0.request == request }) else { return }
        entries.append((request, now))
    }

    /// The oldest link that is still fresh, left in the queue. Older ones are dropped.
    public mutating func first(now: Date) -> BatteryRequest? {
        entries.removeAll { now.timeIntervalSince($0.received) >= Self.maxAge }
        return entries.first?.request
    }

    /// Takes the first link out, once it has been dealt with.
    public mutating func removeFirst() {
        if !entries.isEmpty { entries.removeFirst() }
    }

    /// The user said yes to this link: copies opened while the alert was up are not asked about again.
    public mutating func confirmed(_ request: BatteryRequest) {
        entries.removeAll { $0.request == request }
    }

    /// The user said no. Every link that needs confirmation is dropped now and for the cooldown.
    public mutating func cancelled(now: Date) {
        entries.removeAll { BatteryLink.needsConfirmation($0.request) }
        coolingUntil = now.addingTimeInterval(Self.cooldown)
    }
}
