import XCTest
@testable import SettingsKit
@testable import TimeWeatherKit

final class WorldClockTests: XCTestCase {
    func testOwnCoordinatesWin() throws {
        let city = WorldClockCity(name: "Hue", timeZoneIdentifier: "Asia/Ho_Chi_Minh", latitude: 16.46, longitude: 107.59)
        let c = try XCTUnwrap(CityCoordinates.coordinate(for: city))
        XCTAssertEqual(c.latitude, 16.46, accuracy: 0.001)
        XCTAssertEqual(c.longitude, 107.59, accuracy: 0.001)
    }

    func testTableFallbackForKnownZone() throws {
        let c = try XCTUnwrap(CityCoordinates.coordinate(for: WorldClockCity(name: "Tokyo", timeZoneIdentifier: "Asia/Tokyo")))
        XCTAssertEqual(c.latitude, 35.68, accuracy: 0.1)
        XCTAssertEqual(c.longitude, 139.69, accuracy: 0.1)
    }

    func testUTCAndUnknownZoneHaveNoCoordinate() {
        XCTAssertNil(CityCoordinates.coordinate(for: WorldClockCity(name: "UTC", timeZoneIdentifier: "UTC")))
        XCTAssertNil(CityCoordinates.coordinate(for: WorldClockCity(name: "X", timeZoneIdentifier: "Etc/GMT+5")))
    }

    func testOnlyOneCoordinateFallsBackToTable() throws {
        let city = WorldClockCity(name: "London", timeZoneIdentifier: "Europe/London", latitude: 10, longitude: nil)
        XCTAssertEqual(try XCTUnwrap(CityCoordinates.coordinate(for: city)).latitude, 51.5, accuracy: 0.1)
    }

    func testReadingUsesCityCoordinatesNotSanFrancisco() throws {
        // 2026-06-21 12:00 UTC. Tokyo sunrise is about 04:25 local; San Francisco's would be about 05:48.
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-06-21T12:00:00Z"))
        let r = TimeCalendarService.worldClocks(cities: [WorldClockCity(name: "Tokyo", timeZoneIdentifier: "Asia/Tokyo")],
                                                timeFormat: .twentyFourHour, now: now)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let sunrise = try XCTUnwrap(r.first?.astronomy?.sunrise)
        XCTAssertEqual(cal.component(.hour, from: sunrise), 4)
        XCTAssertEqual(r.first?.timeZoneIdentifier, "Asia/Tokyo")
    }

    func testSunTimesFollowTheClockTimeFormat() throws {
        // Tokyo on 2026-06-21: sunrise about 04:25, sunset about 19:00 local.
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-06-21T12:00:00Z"))
        let tokyo = [WorldClockCity(name: "Tokyo", timeZoneIdentifier: "Asia/Tokyo")]

        let h24 = try XCTUnwrap(TimeCalendarService.worldClocks(cities: tokyo, timeFormat: .twentyFourHour, now: now).first)
        XCTAssertTrue(try XCTUnwrap(h24.sunriseText).hasPrefix("04:"), h24.sunriseText ?? "")
        let sunset24 = try XCTUnwrap(h24.sunsetText)
        XCTAssertTrue(sunset24.hasPrefix("19:") || sunset24.hasPrefix("18:"), sunset24)
        XCTAssertEqual(h24.formattedTime, "21:00")

        let h12 = try XCTUnwrap(TimeCalendarService.worldClocks(cities: tokyo, timeFormat: .twelveHour, now: now).first)
        XCTAssertTrue(try XCTUnwrap(h12.sunriseText).hasPrefix("4:"), h12.sunriseText ?? "")
        let sunset12 = try XCTUnwrap(h12.sunsetText)
        XCTAssertTrue(sunset12.hasPrefix("7:") || sunset12.hasPrefix("6:"), sunset12)
        XCTAssertTrue(h12.formattedTime.hasPrefix("9:00"), h12.formattedTime)
    }

    func testReadingWithoutCoordinateHasNoAstronomy() {
        let r = TimeCalendarService.worldClocks(cities: [WorldClockCity(name: "UTC", timeZoneIdentifier: "UTC")], timeFormat: .twentyFourHour)
        XCTAssertEqual(r.count, 1)
        XCTAssertNil(r.first?.astronomy)
        XCTAssertNil(r.first?.sunriseText)
        XCTAssertNil(r.first?.sunsetText)
    }
}
