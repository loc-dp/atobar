import Foundation

extension DemoBatteryScene {
    /// How the charge came to the scene's percentage: the level so many minutes ago, oldest first and joined by
    /// straight lines. Before that the battery is the ordinary demo day's, which stands near 80% at that hour.
    /// It charges and runs down as fast as the time remaining beside the chart says.
    private var course: [(minutesAgo: Double, percent: Double)] {
        switch self {
        case .off, .unsupported: return [(200, 80), (84, 52), (0, 84)]
        case .charging: return [(200, 80), (63, 40), (0, 64)]
        case .hotCannotPause: return [(200, 80), (58, 40), (0, 62)]
        // Charged at the rate of the Charging scene (16 points in 42 minutes), then held.
        case .holding: return [(200, 80), (100, 68), (55, 85), (0, 85)]
        // The charger is connected, so only the battery's own losses pull it down to the lower end.
        case .sailing: return [(200, 80), (174, 90), (0, 86)]
        case .topUp: return [(200, 80), (32, 80), (0, 92)]
        case .discharging: return [(210, 80), (157, 100), (84, 100), (0, 88)]
        case .calibrating: return [(330, 80), (277, 100), (266, 100), (0, 62)]
        // Charged past the limit before there was one, until the battery got hot.
        case .hotPaused: return [(200, 80), (96, 52), (14, 83), (0, 83)]
        case .needsHelper: return [(200, 80), (179, 81), (0, 81)]
        }
    }

    /// nil where the ordinary demo day still applies.
    func percent(secondsAgo: Int) -> Double? {
        let minutesAgo = Double(secondsAgo) / 60
        guard let next = course.firstIndex(where: { $0.minutesAgo <= minutesAgo }) else { return course.last?.percent }
        let end = course[next]
        guard next > 0 else { return end.minutesAgo == minutesAgo ? end.percent : nil }
        let start = course[next - 1]
        let passed = (start.minutesAgo - minutesAgo) / (start.minutesAgo - end.minutesAgo)
        return start.percent + (end.percent - start.percent) * passed
    }
}
