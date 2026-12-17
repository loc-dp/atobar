import XCTest
import SettingsKit
@testable import TimeWeatherKit

final class WeatherLocationResolverTests: XCTestCase {
    private let sanFrancisco = WeatherLocationConfig(useCurrentLocation: true)
    private let hanoiFix = WeatherDeviceFix(latitude: 21.03, longitude: 105.85)

    func testCurrentLocationWithNoFixWaitsAndNeverUsesSettingsCoordinates() {
        for access in [WeatherLocationAccess.notDetermined, .authorized] {
            XCTAssertEqual(
                WeatherLocationResolver.resolve(config: sanFrancisco, fix: nil, placeName: nil, access: access),
                .waiting
            )
        }
    }

    func testFixAndNameUseTheName() {
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: hanoiFix, placeName: "Hanoi", access: .authorized),
            .fetch(latitude: 21.03, longitude: 105.85, name: "Hanoi")
        )
    }

    func testFixWithoutNameUsesCurrentLocationNotTheSettingsCity() {
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: hanoiFix, placeName: nil, access: .authorized),
            .fetch(latitude: 21.03, longitude: 105.85, name: L("Current location"))
        )
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: hanoiFix, placeName: "", access: .authorized),
            .fetch(latitude: 21.03, longitude: 105.85, name: L("Current location"))
        )
    }

    func testDeniedWithNoFixIsLocationOff() {
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: nil, placeName: nil, access: .denied),
            .locationOff
        )
    }

    func testFixOlderThanAnHourIsNotUsed() {
        let stale = WeatherDeviceFix(latitude: 21.03, longitude: 105.85, age: 3601)
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: stale, placeName: "Hanoi", access: .authorized),
            .waiting
        )
        let recent = WeatherDeviceFix(latitude: 21.03, longitude: 105.85, age: 3599)
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: recent, placeName: "Hanoi", access: .authorized),
            .fetch(latitude: 21.03, longitude: 105.85, name: "Hanoi")
        )
    }

    func testDeniedWithAFixIsLocationOff() {
        for fix in [hanoiFix, WeatherDeviceFix(latitude: 21.03, longitude: 105.85, age: 7200)] {
            XCTAssertEqual(
                WeatherLocationResolver.resolve(config: sanFrancisco, fix: fix, placeName: "Hanoi", access: .denied, allowStaleFix: true),
                .locationOff
            )
        }
    }

    func testStaleFixIsUsedOnlyAsAFallbackAfterAFailedRequest() {
        let stale = WeatherDeviceFix(latitude: 21.03, longitude: 105.85, age: 86_400)
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: stale, placeName: "Hanoi", access: .authorized),
            .waiting
        )
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: sanFrancisco, fix: stale, placeName: "Hanoi", access: .authorized, allowStaleFix: true),
            .fetch(latitude: 21.03, longitude: 105.85, name: "Hanoi")
        )
    }

    func testCurrentLocationOffUsesTheSettingsCity() {
        var config = WeatherLocationConfig(cityName: "Da Nang", latitude: 16.05, longitude: 108.2)
        config.useCurrentLocation = false
        XCTAssertEqual(
            WeatherLocationResolver.resolve(config: config, fix: hanoiFix, placeName: "Hanoi", access: .denied),
            .fetch(latitude: 16.05, longitude: 108.2, name: "Da Nang")
        )
    }

    func testPlaceNamePrefersCityThenRegionThenCountry() {
        XCTAssertEqual(WeatherLocationResolver.placeName(locality: "Hanoi", administrativeArea: "HN", country: "Vietnam"), "Hanoi")
        XCTAssertEqual(WeatherLocationResolver.placeName(locality: nil, administrativeArea: "Quang Ninh", country: "Vietnam"), "Quang Ninh")
        XCTAssertEqual(WeatherLocationResolver.placeName(locality: "", administrativeArea: nil, country: "Vietnam"), "Vietnam")
        XCTAssertNil(WeatherLocationResolver.placeName(locality: nil, administrativeArea: nil, country: nil))
    }
}
