import XCTest
@testable import RulesKit
@testable import SettingsKit

final class BatteryScheduleTests: XCTestCase {
    private func calendar(_ zone: String = "UTC") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    /// 2026-12-15 is a Tuesday, weekday 3.
    private func date(_ hour: Int, _ minute: Int, _ second: Int = 0, day: Int = 15, in calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
    }

    private func schedule(
        _ hour: Int, _ minute: Int, weekdays: [Int] = [], enabled: Bool = true, _ action: BatterySchedule.Action = .topUp
    ) -> BatterySchedule {
        BatterySchedule(isEnabled: enabled, weekdays: weekdays, hour: hour, minute: minute, action: action)
    }

    // MARK: Due runs

    func testDailyScheduleIsDueRightAfterItsMinute() {
        let calendar = calendar()
        let morning = schedule(7, 0)
        let due = BatteryScheduleClock.due(
            [morning], after: date(6, 59, 50, in: calendar), upTo: date(7, 0, 20, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [morning])
    }

    func testRunMissedByNineMinutesStillHappens() {
        let calendar = calendar()
        let morning = schedule(7, 0)
        let due = BatteryScheduleClock.due(
            [morning], after: date(6, 59, in: calendar), upTo: date(7, 9, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [morning])
    }

    func testRunMissedByMoreThanTenMinutesIsSkipped() {
        let calendar = calendar()
        let due = BatteryScheduleClock.due(
            [schedule(7, 0)], after: date(6, 59, in: calendar), upTo: date(7, 11, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [])
    }

    func testOtherWeekdayIsNotDue() {
        let calendar = calendar()
        let (last, now) = (date(6, 59, 50, in: calendar), date(7, 0, 20, in: calendar))
        XCTAssertEqual(BatteryScheduleClock.due([schedule(7, 0, weekdays: [2, 4])], after: last, upTo: now, calendar: calendar), [])
        let tuesday = schedule(7, 0, weekdays: [2, 3])
        XCTAssertEqual(BatteryScheduleClock.due([tuesday], after: last, upTo: now, calendar: calendar), [tuesday])
    }

    func testDisabledScheduleIsNotDue() {
        let calendar = calendar()
        let due = BatteryScheduleClock.due(
            [schedule(7, 0, enabled: false)],
            after: date(6, 59, 50, in: calendar), upTo: date(7, 0, 20, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [])
    }

    func testTwoSchedulesInTheSameMinuteBothRunInTheOrderListed() {
        let calendar = calendar()
        let (first, second) = (schedule(7, 0, .calibrate), schedule(7, 0, .setLimit(90)))
        let due = BatteryScheduleClock.due(
            [first, second], after: date(6, 59, 50, in: calendar), upTo: date(7, 0, 20, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [first, second])
    }

    func testDueRunsComeInTheOrderOfTheirTimes() {
        let calendar = calendar()
        let (late, early) = (schedule(7, 4), schedule(7, 2))
        let due = BatteryScheduleClock.due(
            [late, early], after: date(6, 59, in: calendar), upTo: date(7, 5, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [early, late])
    }

    func testRunBeforeTheLastCheckIsNotDueAgain() {
        let calendar = calendar()
        let due = BatteryScheduleClock.due(
            [schedule(7, 0)], after: date(7, 0, 30, in: calendar), upTo: date(7, 1, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [])
    }

    func testClockSetBackRunsNothing() {
        let calendar = calendar()
        let due = BatteryScheduleClock.due(
            [schedule(7, 0)], after: date(7, 30, in: calendar), upTo: date(6, 59, 50, in: calendar), calendar: calendar
        )
        XCTAssertEqual(due, [])
    }

    func testSleepingThroughARunOnlyCatchesUpWithinTheGrace() {
        let calendar = calendar()
        let morning = schedule(7, 0)
        let slept = date(6, 59, 50, in: calendar)
        XCTAssertEqual(BatteryScheduleClock.due([morning], after: slept, upTo: date(7, 5, in: calendar), calendar: calendar), [morning])
        XCTAssertEqual(BatteryScheduleClock.due([morning], after: slept, upTo: date(7, 30, in: calendar), calendar: calendar), [])
    }

    // MARK: Daylight saving

    /// Ticks every 30 s from `start` to `end` the way the runner does, and counts how often `schedule` ran.
    private func runs(of schedule: BatterySchedule, from start: Date, to end: Date, calendar: Calendar) -> Int {
        var last = start
        var now = start
        var count = 0
        while now < end {
            now = now.addingTimeInterval(30)
            count += BatteryScheduleClock.due([schedule], after: last, upTo: now, calendar: calendar).count
            last = max(last, now)
        }
        return count
    }

    func testRepeatedHourWhenClocksGoBackRunsOnce() {
        let berlin = calendar("Europe/Berlin")
        // 2026-10-25: 03:00 summer time becomes 02:00, so 02:30 happens at 00:30 UTC and again at 01:30 UTC.
        let utc = calendar()
        let start = utc.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 0, minute: 0))!
        let end = utc.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 3, minute: 0))!
        XCTAssertEqual(runs(of: schedule(2, 30), from: start, to: end, calendar: berlin), 1)
        XCTAssertEqual(runs(of: schedule(2, 30, weekdays: [1]), from: start, to: end, calendar: berlin), 1)
    }

    func testTimeTheClocksSkipRunsOnce() {
        let berlin = calendar("Europe/Berlin")
        // 2026-03-29: 02:00 summer time begins, so 02:30 does not exist.
        let utc = calendar()
        let start = utc.date(from: DateComponents(year: 2026, month: 3, day: 29, hour: 0, minute: 0))!
        let end = utc.date(from: DateComponents(year: 2026, month: 3, day: 29, hour: 3, minute: 0))!
        XCTAssertEqual(runs(of: schedule(2, 30), from: start, to: end, calendar: berlin), 1)
    }

    func testOrdinaryDayRunsOnce() {
        let calendar = calendar()
        XCTAssertEqual(runs(of: schedule(7, 0), from: date(0, 0, in: calendar), to: date(23, 59, in: calendar), calendar: calendar), 1)
    }

    // MARK: Decoding

    private func decode(_ json: String) throws -> BatterySchedule {
        try JSONDecoder().decode(BatterySchedule.self, from: Data(json.utf8))
    }

    func testScheduleRoundTrips() throws {
        for action in [BatterySchedule.Action.topUp, .setLimit(85), .calibrate] {
            let original = BatterySchedule(weekdays: [2, 6], hour: 21, minute: 5, action: action)
            let data = try JSONEncoder().encode(original)
            XCTAssertEqual(try JSONDecoder().decode(BatterySchedule.self, from: data), original)
        }
    }

    func testMissingOptionalFieldsTakeTheirDefaults() throws {
        let data = try JSONEncoder().encode(BatterySchedule(hour: 7, minute: 0, action: .topUp))
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["id", "isEnabled", "weekdays"] { json[key] = nil }
        let decoded = try JSONDecoder().decode(BatterySchedule.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(decoded.isEnabled)
        XCTAssertEqual(decoded.weekdays, [])
    }

    func testTimesThatDoNotExistFailToDecode() throws {
        let valid = try JSONEncoder().encode(BatterySchedule(hour: 7, minute: 0, action: .calibrate))
        for (key, value) in [("hour", 24), ("hour", -1), ("minute", 60), ("minute", -1)] {
            var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: valid) as? [String: Any])
            json[key] = value
            let data = try JSONSerialization.data(withJSONObject: json)
            XCTAssertThrowsError(try JSONDecoder().decode(BatterySchedule.self, from: data), "\(key) \(value)")
        }
        for weekdays in [[0], [8], [1, 9]] {
            var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: valid) as? [String: Any])
            json["weekdays"] = weekdays
            let data = try JSONSerialization.data(withJSONObject: json)
            XCTAssertThrowsError(try JSONDecoder().decode(BatterySchedule.self, from: data), "\(weekdays)")
        }
    }

    /// A hand-edited file cannot ask for a limit that no Mac takes.
    func testALimitOutsideTheRangeIsBroughtInsideIt() throws {
        for (written, read) in [(500, 100), (101, 100), (0, 20), (-5, 20), (19, 20), (20, 20), (87, 87), (100, 100)] {
            let data = try JSONEncoder().encode(BatterySchedule(hour: 7, minute: 0, action: .setLimit(written)))
            XCTAssertEqual(try JSONDecoder().decode(BatterySchedule.self, from: data).action, .setLimit(read), "\(written)")
        }
        let preferences = try JSONDecoder().decode(
            BatteryPreferences.self, from: Data(#"{"schedules":[{"hour":7,"minute":0,"action":{"setLimit":{"_0":300}}}]}"#.utf8)
        )
        XCTAssertEqual(preferences.schedules.map(\.action), [.setLimit(100)])
    }
}
