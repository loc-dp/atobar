import Foundation

/// One run the user asked for at a fixed time of day. Nothing here turns battery control on: a run
/// that finds control off does nothing.
public struct BatterySchedule: Codable, Equatable, Sendable, Identifiable {
    public enum Action: Codable, Equatable, Sendable {
        case topUp
        case setLimit(Int)
        case calibrate
    }

    public static let hours = 0...23
    public static let minutes = 0...59
    /// `Calendar` weekday numbers: 1 is Sunday.
    public static let weekdayRange = 1...7

    public var id: UUID
    public var isEnabled: Bool
    /// `Calendar` weekday numbers, 1 (Sunday) to 7. Empty means every day.
    public var weekdays: [Int]
    public var hour: Int
    public var minute: Int
    public var action: Action

    public init(
        id: UUID = UUID(), isEnabled: Bool = true, weekdays: [Int] = [],
        hour: Int, minute: Int, action: Action
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.weekdays = weekdays
        self.hour = hour
        self.minute = minute
        self.action = action
    }

    /// A schedule with a time that does not exist, or an action that cannot be read, fails to decode, so
    /// that the list around it can drop it. A missing `id` or `isEnabled` or `weekdays` takes its default.
    /// A limit outside what a limit can be is brought into `BatteryPreferences.limitRange`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        weekdays = try c.decodeIfPresent([Int].self, forKey: .weekdays) ?? []
        hour = try c.decode(Int.self, forKey: .hour)
        minute = try c.decode(Int.self, forKey: .minute)
        action = try c.decode(Action.self, forKey: .action)
        if case .setLimit(let limit) = action {
            let range = BatteryPreferences.limitRange
            action = .setLimit(min(max(limit, range.lowerBound), range.upperBound))
        }
        guard Self.hours.contains(hour), Self.minutes.contains(minute),
              weekdays.allSatisfy(Self.weekdayRange.contains) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "A schedule time that does not exist"
            ))
        }
    }
}

/// Which schedules are due. Pure, so tests can put the clock anywhere.
public enum BatteryScheduleClock {
    /// How late a run still happens, for example after the Mac slept through it.
    public static let grace: TimeInterval = 600

    /// The enabled schedules with a run in `(max(last, now - grace), now]`, each at most once, in the order
    /// of their times. A `last` after `now`, which a clock set back leaves, makes the window empty, so
    /// nothing runs twice.
    public static func due(
        _ schedules: [BatterySchedule], after last: Date, upTo now: Date, calendar: Calendar
    ) -> [BatterySchedule] {
        let start = max(last, now.addingTimeInterval(-grace))
        guard start < now else { return [] }
        var runs: [(time: Date, schedule: BatterySchedule)] = []
        for schedule in schedules where schedule.isEnabled {
            guard let time = firstRun(of: schedule, after: start, calendar: calendar), time <= now else { continue }
            runs.append((time, schedule))
        }
        // Stable: schedules at the same minute keep the order they were listed in.
        return runs.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map(\.element.schedule)
    }

    /// The first time after `start` that matches the schedule. The window is shorter than a day, so
    /// the days that do not match need no search.
    private static func firstRun(of schedule: BatterySchedule, after start: Date, calendar: Calendar) -> Date? {
        let match = DateComponents(hour: schedule.hour, minute: schedule.minute, second: 0)
        // `.nextTime` moves a time that the clocks skip forward to the one after the gap.
        guard let time = calendar.nextDate(
            after: start, matching: match, matchingPolicy: .nextTime, repeatedTimePolicy: .first
        ) else { return nil }
        // When the clocks go back, the same time on the wall happens twice. Only the first counts, so
        // that a check just after the second one does not run the schedule again.
        let wall = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: time)
        if let first = calendar.date(from: wall), first < time { return nil }
        guard schedule.weekdays.isEmpty || schedule.weekdays.contains(calendar.component(.weekday, from: time)) else {
            return nil
        }
        return time
    }
}
