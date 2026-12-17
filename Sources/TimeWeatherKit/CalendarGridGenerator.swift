import Foundation
import SettingsKit

public struct CalendarDayCell: Identifiable, Equatable, Sendable {
    public let id: String
    public let date: Date
    public let dayNumber: Int
    public let isCurrentMonth: Bool
    public let isToday: Bool
    public let weekNumber: Int

    public init(id: String, date: Date, dayNumber: Int, isCurrentMonth: Bool, isToday: Bool, weekNumber: Int) {
        self.id = id
        self.date = date
        self.dayNumber = dayNumber
        self.isCurrentMonth = isCurrentMonth
        self.isToday = isToday
        self.weekNumber = weekNumber
    }
}

public struct CalendarWeekRow: Identifiable, Equatable, Sendable {
    public let id: Int
    public let weekNumber: Int
    public let days: [CalendarDayCell]

    public init(id: Int, weekNumber: Int, days: [CalendarDayCell]) {
        self.id = id
        self.weekNumber = weekNumber
        self.days = days
    }
}

public enum CalendarGridGenerator {
    /// Generates a 6-week (42-day) month grid aligned to `firstWeekday` (1 = Sunday, 2 = Monday).
    public static func generateMonth(
        for referenceDate: Date,
        firstWeekday: Int = 2,
        today: Date = AppClock.now,
        timeZone: TimeZone = .current
    ) -> [CalendarWeekRow] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.firstWeekday = min(7, max(1, firstWeekday))

        let comps = cal.dateComponents([.year, .month], from: referenceDate)
        guard let monthStart = cal.date(from: comps) else { return [] }

        let weekdayOfFirst = cal.component(.weekday, from: monthStart)
        let leadingDays = (weekdayOfFirst - cal.firstWeekday + 7) % 7
        guard let gridStart = cal.date(byAdding: .day, value: -leadingDays, to: monthStart) else { return [] }

        let targetMonth = comps.month
        let todayStart = cal.startOfDay(for: today)
        let df = ISO8601DateFormatter()
        // Week numbers are ISO 8601 (weeks start on Monday, week 1 has the year's first
        // Thursday) whatever the grid's first weekday is.
        var isoCal = Calendar(identifier: .iso8601)
        isoCal.timeZone = timeZone

        var rows: [CalendarWeekRow] = []
        for weekIdx in 0..<6 {
            var cells: [CalendarDayCell] = []
            var rowWeekNum = 1
            for dayOffset in 0..<7 {
                let offset = weekIdx * 7 + dayOffset
                guard let cellDate = cal.date(byAdding: .day, value: offset, to: gridStart) else { continue }
                let dayNum = cal.component(.day, from: cellDate)
                let cellMonth = cal.component(.month, from: cellDate)
                let weekNum = isoCal.component(.weekOfYear, from: cellDate)
                // A row starting on Sunday still shows the ISO week of its Monday.
                if cal.component(.weekday, from: cellDate) == 2 { rowWeekNum = weekNum }

                cells.append(
                    CalendarDayCell(
                        id: df.string(from: cellDate),
                        date: cellDate,
                        dayNumber: dayNum,
                        isCurrentMonth: cellMonth == targetMonth,
                        isToday: cal.isDate(cellDate, inSameDayAs: todayStart),
                        weekNumber: weekNum
                    )
                )
            }
            rows.append(CalendarWeekRow(id: weekIdx, weekNumber: rowWeekNum, days: cells))
        }
        return rows
    }

    public static func weekdayHeaders(firstWeekday: Int) -> [String] {
        let base = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"].map(L)
        let shift = (min(7, max(1, firstWeekday)) - 1) % 7
        return Array(base[shift...] + base[..<shift])
    }
}
