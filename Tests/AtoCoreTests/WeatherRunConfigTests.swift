import XCTest
import SettingsKit
@testable import TimeWeatherKit

final class WeatherRunConfigTests: XCTestCase {
    private func settings(enabled: Bool = true, minutes: Int = 15) -> AppSettings {
        var s = AppSettings()
        let i = s.modules.firstIndex { $0.id == .weather }!
        s.modules[i].enabled = enabled
        s.modules[i].weatherRefreshMinutes = minutes
        return s
    }

    func testRunConfigReadsWeatherModule() {
        var s = settings(enabled: true, minutes: 30)
        s.weatherLocation.cityName = "Hanoi"
        let c = WeatherRunConfig(settings: s)
        XCTAssertTrue(c.enabled)
        XCTAssertEqual(c.refreshMinutes, 30)
        XCTAssertEqual(c.location.cityName, "Hanoi")
    }

    func testRunConfigChangesWithLocation() {
        var s = settings()
        let before = WeatherRunConfig(settings: s)
        s.weatherLocation.latitude += 1
        XCTAssertNotEqual(before, WeatherRunConfig(settings: s))
    }

    func testRunConfigChangesWithRefreshMinutes() {
        var s = settings(minutes: 15)
        let before = WeatherRunConfig(settings: s)
        let i = s.modules.firstIndex { $0.id == .weather }!
        s.modules[i].weatherRefreshMinutes = 60
        XCTAssertNotEqual(before, WeatherRunConfig(settings: s))
    }

    func testRunConfigIgnoresUnrelatedSettings() {
        var s = settings()
        let before = WeatherRunConfig(settings: s)
        s.sampleIntervalSeconds = 5
        s.theme.fontSize = .large
        XCTAssertEqual(before, WeatherRunConfig(settings: s))
    }

    func testRunConfigDisabledModule() {
        XCTAssertFalse(WeatherRunConfig(settings: settings(enabled: false)).enabled)
    }
}

final class WeatherRefreshQueueTests: XCTestCase {
    func testIdleRequestRunsAtOnce() {
        var q = WeatherRefreshQueue<String>()
        XCTAssertEqual(q.request("Hanoi"), "Hanoi")
        XCTAssertTrue(q.isRunning)
        XCTAssertNil(q.finish())
        XCTAssertFalse(q.isRunning)
    }

    func testRequestWhileInFlightRunsOnceAfterwardsWithTheLatestValue() {
        var q = WeatherRefreshQueue<String>()
        XCTAssertEqual(q.request("Hanoi"), "Hanoi")
        // A location change lands while the Hanoi request is still running: not dropped.
        XCTAssertNil(q.request("Paris"))
        XCTAssertNil(q.request("Tokyo"))
        XCTAssertEqual(q.finish(), "Tokyo")
        XCTAssertTrue(q.isRunning)
        XCTAssertNil(q.finish())
        XCTAssertFalse(q.isRunning)
        // Idle again: the next request runs at once.
        XCTAssertEqual(q.request("Hue"), "Hue")
    }
}
