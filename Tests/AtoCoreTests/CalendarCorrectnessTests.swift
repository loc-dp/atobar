import XCTest
@testable import SettingsKit
@testable import TimeWeatherKit

final class CalendarCorrectnessTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    private func cell(_ y: Int, _ m: Int, _ d: Int, firstWeekday: Int) throws -> CalendarDayCell {
        let target = date(y, m, d)
        let rows = CalendarGridGenerator.generateMonth(for: target, firstWeekday: firstWeekday, today: target, timeZone: utc)
        return try XCTUnwrap(rows.flatMap(\.days).first { $0.date == target || Calendar(identifier: .gregorian).isDate($0.date, inSameDayAs: target) })
    }

    func testIsoWeekNumbersAcrossYearBoundaries() throws {
        // Dec 29 2025 is a Monday in ISO week 1 of 2026.
        XCTAssertEqual(try cell(2025, 12, 29, firstWeekday: 2).weekNumber, 1)
        // Jan 1 2027 is a Friday in ISO week 53 of 2026; Monday Jan 4 2027 starts week 1.
        XCTAssertEqual(try cell(2027, 1, 1, firstWeekday: 2).weekNumber, 53)
        XCTAssertEqual(try cell(2027, 1, 4, firstWeekday: 2).weekNumber, 1)
    }

    func testWeekNumbersDoNotDependOnFirstWeekday() throws {
        XCTAssertEqual(try cell(2027, 1, 1, firstWeekday: 1).weekNumber, 53)
        XCTAssertEqual(try cell(2027, 1, 4, firstWeekday: 1).weekNumber, 1)
    }

    func testRowWeekNumberIsTheWeekOfItsMonday() {
        for firstWeekday in [1, 2] {
            let rows = CalendarGridGenerator.generateMonth(for: date(2027, 1, 10), firstWeekday: firstWeekday, today: date(2027, 1, 10), timeZone: utc)
            // The row holding Jan 4 2027 (a Monday) is ISO week 1 either way.
            let row = rows.first { $0.days.contains { $0.dayNumber == 4 && $0.isCurrentMonth } }
            XCTAssertEqual(row?.weekNumber, 1, "firstWeekday \(firstWeekday)")
        }
    }

    func testOffsetLabelShowsMinutesForPartialHours() {
        XCTAssertEqual(TimeCalendarService.offsetLabel(seconds: 5 * 3600 + 1800), "5:30 hours ahead")
        XCTAssertEqual(TimeCalendarService.offsetLabel(seconds: 5 * 3600 + 2700), "5:45 hours ahead")
        XCTAssertEqual(TimeCalendarService.offsetLabel(seconds: -(3 * 3600 + 1800)), "3:30 hours behind")
        XCTAssertEqual(TimeCalendarService.offsetLabel(seconds: 7 * 3600), "7 hours ahead")
        XCTAssertEqual(TimeCalendarService.offsetLabel(seconds: 3600), "1 hour ahead")
        XCTAssertEqual(TimeCalendarService.offsetLabel(seconds: -3600), "1 hour behind")
        XCTAssertEqual(TimeCalendarService.offsetLabel(seconds: 0), "Same time")
    }

    func testEventsSortByStartBeforeTheLimit() {
        let items = (0..<30).reversed().map { i in
            CalendarEventItem(id: "e\(i)", title: "E\(i)", startDate: Date(timeIntervalSince1970: Double(i) * 60),
                              endDate: Date(timeIntervalSince1970: Double(i) * 60 + 30), isAllDay: false, calendarName: "")
        }
        let top = TimeCalendarService.earliest(items, limit: 20)
        XCTAssertEqual(top.count, 20)
        XCTAssertEqual(top.first?.id, "e0")
        XCTAssertEqual(top.last?.id, "e19")
    }

    func testEventsWithTheSameStartBreakTiesByTitleThenID() {
        let start = Date(timeIntervalSince1970: 5000)
        func item(_ id: String, _ title: String) -> CalendarEventItem {
            CalendarEventItem(id: id, title: title, startDate: start, endDate: start + 60, isAllDay: false, calendarName: "")
        }
        let items = [item("3", "B"), item("2", "A"), item("1", "A"), item("4", "C")]
        XCTAssertEqual(TimeCalendarService.earliest(items, limit: 3).map(\.id), ["1", "2", "3"])
        XCTAssertEqual(TimeCalendarService.earliest(items.reversed(), limit: 3).map(\.id), ["1", "2", "3"])
    }

    func testLocaleChangeNotificationEmptiesTheFormatterCache() {
        _ = DateFormatCache.string(from: Date(), format: "HH:mm", timeZone: utc)
        XCTAssertGreaterThan(DateFormatCache.cachedCount, 0)
        NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        XCTAssertEqual(DateFormatCache.cachedCount, 0)
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        _ = DateFormatCache.shortTime(from: Date(), timeZone: utc)
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        XCTAssertEqual(DateFormatCache.cachedCount, 0)
    }

    func testRecurringOccurrencesGetDistinctRowIDs() {
        let a = TimeCalendarService.eventRowID(eventIdentifier: "ABC", startDate: Date(timeIntervalSince1970: 1000))
        let b = TimeCalendarService.eventRowID(eventIdentifier: "ABC", startDate: Date(timeIntervalSince1970: 1000 + 86400))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, TimeCalendarService.eventRowID(eventIdentifier: "ABC", startDate: Date(timeIntervalSince1970: 1000)))
    }

    func testDateFormatCacheReusesFormattersPerFormatAndZone() throws {
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(DateFormatCache.string(from: now, format: "HH:mm", timeZone: utc), "00:00")
        XCTAssertEqual(DateFormatCache.string(from: now, format: "HH:mm", timeZone: tokyo), "09:00")
        let count = DateFormatCache.cachedCount
        for _ in 0..<5 {
            XCTAssertEqual(DateFormatCache.string(from: now, format: "HH:mm", timeZone: utc), "00:00")
            XCTAssertEqual(DateFormatCache.string(from: now, format: "HH:mm", timeZone: tokyo), "09:00")
        }
        XCTAssertEqual(DateFormatCache.cachedCount, count)
    }
}
