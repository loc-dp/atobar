import XCTest
@testable import TimeWeatherKit

final class WeatherHourlyStartTests: XCTestCase {
    /// Open-Meteo hourly times for one local day, like "2026-12-10T00:00" ... "2026-12-10T23:00".
    private func day(_ date: String) -> [String] {
        (0..<24).map { String(format: "\(date)T%02d:00", $0) }
    }

    private func utc(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)!
    }

    func testMiddayStartsAtTheCurrentLocalHour() {
        // 07:30 UTC at UTC+7 is 14:30 local, so the list starts at 14:00.
        let times = day("2026-12-10") + day("2026-12-11")
        let now = utc("2026-12-10T07:30:00Z")
        XCTAssertEqual(WeatherService.hourlyStartIndex(times: times, now: now, utcOffsetSeconds: 7 * 3600), 14)
    }

    func testJustAfterLocalMidnightStartsAtTheFirstEntry() {
        // 17:05 UTC at UTC+7 is 00:05 local on the 11th.
        let times = day("2026-12-11") + day("2026-12-12")
        let now = utc("2026-12-10T17:05:00Z")
        XCTAssertEqual(WeatherService.hourlyStartIndex(times: times, now: now, utcOffsetSeconds: 7 * 3600), 0)
    }

    func testNegativeOffsetUsesTheLocationsOwnClock() {
        // 03:10 UTC at UTC-8 is 19:10 local on the 9th.
        let times = day("2026-12-09") + day("2026-12-10")
        let now = utc("2026-12-10T03:10:00Z")
        XCTAssertEqual(WeatherService.hourlyStartIndex(times: times, now: now, utcOffsetSeconds: -8 * 3600), 19)
    }

    func testListEndingBeforeNowGivesAnEmptyResult() {
        let times = day("2026-12-10")
        let now = utc("2026-12-12T12:00:00Z")
        let start = WeatherService.hourlyStartIndex(times: times, now: now, utcOffsetSeconds: 0)
        XCTAssertEqual(start, times.count)
        XCTAssertTrue(times[start...].prefix(12).isEmpty)
    }

    func testEmptyListNeverCrashes() {
        XCTAssertEqual(WeatherService.hourlyStartIndex(times: [], now: Date(), utcOffsetSeconds: 0), 0)
    }

    func testListStartingAfterNowStartsAtTheFirstEntry() {
        let times = day("2026-12-11")
        let now = utc("2026-12-10T12:00:00Z")
        XCTAssertEqual(WeatherService.hourlyStartIndex(times: times, now: now, utcOffsetSeconds: 0), 0)
    }

    func testRetriesStopAfterFourInARow() {
        XCTAssertEqual(WeatherService.locationRetryPause(afterAttempts: 0), 10)
        XCTAssertEqual(WeatherService.locationRetryPause(afterAttempts: 1), 30)
        XCTAssertEqual(WeatherService.locationRetryPause(afterAttempts: 2), 60)
        XCTAssertEqual(WeatherService.locationRetryPause(afterAttempts: 3), 300)
        XCTAssertNil(WeatherService.locationRetryPause(afterAttempts: 4))
        XCTAssertNil(WeatherService.locationRetryPause(afterAttempts: 99))
    }
}
