import Foundation
import XCTest
import SettingsKit
import TimeWeatherKit
@testable import AtoCore

/// A renderer pins `AppClock.override`; every "now" a demo surface shows must follow it.
@MainActor
final class AppClockTests: XCTestCase {
    /// 2026-12-10 02:41:00 UTC.
    private let pinned = Date(timeIntervalSince1970: 1_796_870_460)

    override func tearDown() {
        AppClock.override = nil
        super.tearDown()
    }

    func testNowIsTheWallClockUntilOverridden() {
        XCTAssertEqual(AppClock.now.timeIntervalSinceNow, 0, accuracy: 1)
        AppClock.override = pinned
        XCTAssertEqual(AppClock.now, pinned)
    }

    func testHistoryRecorderReadsTheWindowEndingAtTheOverride() async {
        AppClock.override = pinned
        let store = FakeHistoryStore()
        let recorder = HistoryRecorder(store: store)

        _ = recorder.series(.cpu, range: .day)
        await recorder.waitForPendingLoads()

        XCTAssertEqual(recorder.loadedAt(range: .day), pinned)
        let through = await store.rowCalls.first?.through
        let end = HistorySlots.windowEnd(now: pinned, tier: .minute, group: 5)
        XCTAssertEqual(through, Int(end.timeIntervalSince1970))
        XCTAssertEqual(recorder.windowEnd(range: .day), end)
    }

    func testWorldClocksDefaultToTheOverride() {
        AppClock.override = pinned
        let utc = [WorldClockCity(name: "UTC", timeZoneIdentifier: "UTC")]

        let readings = TimeCalendarService.worldClocks(cities: utc, timeFormat: .twentyFourHour)

        XCTAssertEqual(readings.first?.formattedTime, "02:41")
    }

    func testCalendarGridTodayDefaultsToTheOverride() throws {
        AppClock.override = pinned
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))

        let rows = CalendarGridGenerator.generateMonth(for: pinned, timeZone: utc)

        let today = rows.flatMap(\.days).filter(\.isToday)
        XCTAssertEqual(today.count, 1)
        XCTAssertEqual(today.first?.dayNumber, 10)
    }
}
