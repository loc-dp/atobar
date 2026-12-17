import XCTest
import CoreGraphics
@testable import AtoCore
@testable import SettingsKit

final class HUDTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let second = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
    private let size = CGSize(width: 300, height: 44)

    func testHUDDefaultTopRight() {
        let frame = HUDPlacement.frame(savedOrigin: nil, size: size, screens: [main], main: main)
        XCTAssertEqual(frame, CGRect(x: 1120, y: 811, width: 300, height: 44))
    }

    func testHUDVisibleOriginKept() {
        let frame = HUDPlacement.frame(savedOrigin: CGPoint(x: 100, y: 200), size: size, screens: [main], main: main)
        XCTAssertEqual(frame, CGRect(x: 100, y: 200, width: 300, height: 44))
        // Flush against the edges is still inside.
        let corner = HUDPlacement.frame(savedOrigin: CGPoint(x: 1140, y: 831), size: size, screens: [main], main: main)
        XCTAssertEqual(corner.origin, CGPoint(x: 1140, y: 831))
    }

    func testHUDPartlyOffScreenClamped() {
        let right = HUDPlacement.frame(savedOrigin: CGPoint(x: 1400, y: 200), size: size, screens: [main], main: main)
        XCTAssertEqual(right.origin, CGPoint(x: 1440 - 300, y: 200))
        let topLeft = HUDPlacement.frame(savedOrigin: CGPoint(x: -50, y: 860), size: size, screens: [main], main: main)
        XCTAssertEqual(topLeft.origin, CGPoint(x: 0, y: 875 - 44))
        let bottom = HUDPlacement.frame(savedOrigin: CGPoint(x: 10, y: -30), size: size, screens: [main], main: main)
        XCTAssertEqual(bottom.origin, CGPoint(x: 10, y: 0))
    }

    func testHUDOnRemovedDisplayMovesToDefault() {
        let frame = HUDPlacement.frame(savedOrigin: CGPoint(x: 2000, y: 300), size: size, screens: [main], main: main)
        XCTAssertEqual(frame, CGRect(x: 1120, y: 811, width: 300, height: 44))
    }

    func testHUDTwoScreensPicksMostOverlap() {
        let screens = [main, second]
        // Straddles the seam at x 1440: 100 pt on the first screen, 200 pt on the second.
        let frame = HUDPlacement.frame(savedOrigin: CGPoint(x: 1340, y: 300), size: size, screens: screens, main: main)
        XCTAssertEqual(frame.origin, CGPoint(x: 1440, y: 300))
        // The other way round: 200 pt on the first screen.
        let back = HUDPlacement.frame(savedOrigin: CGPoint(x: 1240, y: 300), size: size, screens: screens, main: main)
        XCTAssertEqual(back.origin, CGPoint(x: 1140, y: 300))
        // Fully inside the second screen is kept.
        let inside = HUDPlacement.frame(savedOrigin: CGPoint(x: 2000, y: 300), size: size, screens: screens, main: main)
        XCTAssertEqual(inside.origin, CGPoint(x: 2000, y: 300))
    }

    // MARK: - Preferences

    private func decode(_ object: [String: Any]) throws -> (settings: AppSettings, report: SettingsDecodeReport) {
        let data = try JSONSerialization.data(withJSONObject: object)
        let report = SettingsDecodeReport()
        let decoder = JSONDecoder()
        decoder.userInfo[.settingsDecodeReport] = report
        return (try decoder.decode(AppSettings.self, from: data), report)
    }

    func testHUDPreferencesDefaultsAndClamp() throws {
        let defaults = AppSettings().hud
        XCTAssertFalse(defaults.enabled)
        XCTAssertEqual(defaults.tiles, HUDTile.allCases)
        XCTAssertEqual(defaults.opacity, 0.9)
        XCTAssertFalse(defaults.clickThrough)
        XCTAssertNil(defaults.originX)
        XCTAssertNil(defaults.originY)

        XCTAssertEqual(try decode(["hud": ["opacity": 0.1]]).settings.hud.opacity, 0.4)
        XCTAssertEqual(try decode(["hud": ["opacity": 7]]).settings.hud.opacity, 1.0)
        XCTAssertEqual(try decode(["hud": ["opacity": 0.6]]).settings.hud.opacity, 0.6)

        let (tiles, report) = try decode(["hud": ["tiles": ["cpu", "bogus"]]])
        XCTAssertEqual(tiles.hud.tiles, [.cpu])
        XCTAssertTrue(report.repaired)

        let (unreadable, unreadableReport) = try decode(["hud": 5])
        XCTAssertEqual(unreadable.hud, HUDPreferences())
        XCTAssertTrue(unreadableReport.repaired)

        let (badField, badReport) = try decode(["hud": ["enabled": "yes", "clickThrough": true]])
        XCTAssertFalse(badField.hud.enabled)
        XCTAssertTrue(badField.hud.clickThrough)
        XCTAssertTrue(badReport.repaired)
    }

    func testHUDPreferencesRoundTrip() throws {
        var settings = AppSettings()
        settings.hud.enabled = true
        settings.hud.tiles = [.network, .cpu]
        settings.hud.opacity = 0.5
        settings.hud.clickThrough = true
        settings.hud.originX = 120.5
        settings.hud.originY = 300
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded.hud, settings.hud)
    }

    func testHUDTileModules() {
        XCTAssertEqual(HUDTile.temperature.module, .sensors)
        XCTAssertEqual(HUDTile.power.module, .sensors)
        XCTAssertEqual(HUDTile.cpu.module, .cpu)
        XCTAssertEqual(HUDTile.gpu.module, .gpu)
        XCTAssertEqual(HUDTile.memory.module, .memory)
        XCTAssertEqual(HUDTile.network.module, .network)
    }

    func testHUDTileTextsEqualForUnchangedInputs() {
        var snapshot = TelemetrySnapshot()
        snapshot.cpu.totalPercent = 41.6
        let units = UnitPreferences()
        let first = HUDTile.valueTexts(for: HUDTile.allCases, snapshot: snapshot, units: units)
        let second = HUDTile.valueTexts(for: HUDTile.allCases, snapshot: snapshot, units: units)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first[.cpu], "42%")
        XCTAssertEqual(first[.temperature], "–")
        XCTAssertEqual(first[.power], "–")
    }

    func testHUDTileTextsChangeWithValuesAndOnlyCoverGivenTiles() {
        var snapshot = TelemetrySnapshot()
        snapshot.cpu.totalPercent = 10
        let units = UnitPreferences()
        let before = HUDTile.valueTexts(for: [.cpu, .memory], snapshot: snapshot, units: units)
        XCTAssertEqual(Set(before.keys), [.cpu, .memory])
        snapshot.cpu.totalPercent = 90
        let after = HUDTile.valueTexts(for: [.cpu, .memory], snapshot: snapshot, units: units)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after[.cpu], "90%")
    }
}
