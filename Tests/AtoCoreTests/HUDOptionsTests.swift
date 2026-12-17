import XCTest
import CoreGraphics
@testable import AtoCore
@testable import SettingsKit

final class HUDOptionsTests: XCTestCase {
    private func decode(_ object: [String: Any]) throws -> AppSettings {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(AppSettings.self, from: data)
    }

    func testDefaultsKeepTodaysLook() {
        let hud = HUDPreferences()
        XCTAssertFalse(hud.showSparklines)
        XCTAssertEqual(hud.layout, .horizontal)
        XCTAssertEqual(hud.textSize, .medium)
        let medium = HUDMetrics.metrics(for: .medium)
        XCTAssertEqual(medium.valueFontSize, 13)
        XCTAssertEqual(medium.symbolFontSize, 12)
        XCTAssertEqual(medium.barHeight, 44)
    }

    func testOldHUDConfigDecodesWithDefaults() throws {
        let settings = try decode(["hud": ["enabled": true, "opacity": 0.5]])
        XCTAssertTrue(settings.hud.enabled)
        XCTAssertFalse(settings.hud.showSparklines)
        XCTAssertEqual(settings.hud.layout, .horizontal)
        XCTAssertEqual(settings.hud.textSize, .medium)
    }

    func testNewOptionsRoundTripAndBadValuesFallBack() throws {
        var settings = AppSettings()
        settings.hud.showSparklines = true
        settings.hud.layout = .vertical
        settings.hud.textSize = .large
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.hud, settings.hud)

        let bad = try decode(["hud": ["layout": "diagonal", "textSize": 3, "showSparklines": "yes", "enabled": true]])
        XCTAssertTrue(bad.hud.enabled)
        XCTAssertEqual(bad.hud.layout, .horizontal)
        XCTAssertEqual(bad.hud.textSize, .medium)
        XCTAssertFalse(bad.hud.showSparklines)
    }

    func testDuplicateTilesAreDroppedKeepingFirstOrder() throws {
        let settings = try decode(["hud": ["tiles": ["cpu", "cpu", "memory"]]])
        XCTAssertEqual(settings.hud.tiles, [.cpu, .memory])
    }

    func testTextSizesGrow() {
        let small = HUDMetrics.metrics(for: .small)
        let medium = HUDMetrics.metrics(for: .medium)
        let large = HUDMetrics.metrics(for: .large)
        XCTAssertLessThan(small.valueFontSize, medium.valueFontSize)
        XCTAssertLessThan(medium.valueFontSize, large.valueFontSize)
        XCTAssertLessThan(small.barHeight, medium.barHeight)
        XCTAssertLessThan(medium.barHeight, large.barHeight)
    }

    func testSparklineSeriesComeFromHistory() {
        var history = HistoryStore()
        var snapshot = TelemetrySnapshot()
        for cpu in [10.0, 20, 30] {
            snapshot.cpu.totalPercent = cpu
            history.record(snapshot)
        }
        XCTAssertEqual(HUDTile.cpu.sparklineSeries(from: history), [10, 20, 30])
        XCTAssertEqual(HUDTile.network.sparklineSeries(from: history), [0, 0, 0])
        XCTAssertTrue(HUDTile.temperature.sparklineSeries(from: history).isEmpty)
    }

    func testSparklineBounds() {
        XCTAssertEqual(HUDTile.cpu.sparklineBounds(for: [5, 7]), 0...100)
        XCTAssertEqual(HUDTile.network.sparklineBounds(for: []), 0...1)
        XCTAssertEqual(HUDTile.network.sparklineBounds(for: [100, 400]), 0...400)
        XCTAssertEqual(HUDTile.temperature.sparklineBounds(for: [40, 60, 50]), 40...60)
        XCTAssertEqual(HUDTile.power.sparklineBounds(for: []), 0...1)
    }

    func testSparklinePoints() {
        XCTAssertTrue(HUDSparkline.points(values: [], bounds: 0...100).isEmpty)
        XCTAssertTrue(HUDSparkline.points(values: [5], bounds: 0...100).isEmpty)
        let points = HUDSparkline.points(values: [0, 50, 100], bounds: 0...100)
        XCTAssertEqual(points, [CGPoint(x: 0, y: 1), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 0)])
        // Values outside the range stay inside the box.
        let clamped = HUDSparkline.points(values: [-10, 200], bounds: 0...100)
        XCTAssertEqual(clamped.map(\.y), [1, 0])
        // A flat range (a constant temperature) is a line through the middle.
        let flat = HUDSparkline.points(values: [50, 50, 50], bounds: 50...50)
        XCTAssertEqual(flat.map(\.y), [0.5, 0.5, 0.5])
        // Non-finite samples are dropped.
        XCTAssertEqual(HUDSparkline.points(values: [0, .nan, 100], bounds: 0...100).count, 2)
    }

    func testPressWithoutMovementIsAClick() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 44)
        var press = HUDPressTracker()
        press.down(at: CGPoint(x: 50, y: 20))
        // Jitter within the threshold does not start a drag.
        XCTAssertFalse(press.moved(to: CGPoint(x: 52, y: 21)))
        XCTAssertEqual(press.up(at: CGPoint(x: 52, y: 21), in: bounds), CGPoint(x: 52, y: 21))
    }

    func testPressBeyondThresholdStartsOneDragAndIsNotAClick() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 44)
        var press = HUDPressTracker()
        press.down(at: CGPoint(x: 50, y: 20))
        XCTAssertTrue(press.moved(to: CGPoint(x: 50, y: 24)))
        // The drag starts once only.
        XCTAssertFalse(press.moved(to: CGPoint(x: 80, y: 24)))
        // Even back at the start, a drag is no click.
        XCTAssertNil(press.up(at: CGPoint(x: 50, y: 20), in: bounds))
    }

    func testPressReleasedOutsideOrWithoutDownIsNoClick() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 44)
        var press = HUDPressTracker()
        XCTAssertNil(press.up(at: CGPoint(x: 10, y: 10), in: bounds))
        XCTAssertFalse(press.moved(to: CGPoint(x: 100, y: 10)))
        press.down(at: CGPoint(x: 199, y: 20))
        XCTAssertNil(press.up(at: CGPoint(x: 199, y: 60), in: bounds))
        // A new press starts clean after a drag.
        press.down(at: CGPoint(x: 10, y: 10))
        XCTAssertTrue(press.moved(to: CGPoint(x: 30, y: 10)))
        press.down(at: CGPoint(x: 10, y: 10))
        XCTAssertEqual(press.up(at: CGPoint(x: 10, y: 10), in: bounds), CGPoint(x: 10, y: 10))
        // Releasing twice gives one click.
        XCTAssertNil(press.up(at: CGPoint(x: 10, y: 10), in: bounds))
    }

    func testHitTestPicksTileAndNearestInGap() {
        let frames: [HUDTile: CGRect] = [
            .cpu: CGRect(x: 14, y: 10, width: 60, height: 20),
            .memory: CGRect(x: 88, y: 10, width: 60, height: 20)
        ]
        XCTAssertEqual(HUDHitTest.tile(at: CGPoint(x: 30, y: 20), frames: frames), .cpu)
        XCTAssertEqual(HUDHitTest.tile(at: CGPoint(x: 100, y: 20), frames: frames), .memory)
        // In the 14 pt gap, the nearer centre wins.
        XCTAssertEqual(HUDHitTest.tile(at: CGPoint(x: 77, y: 20), frames: frames), .cpu)
        XCTAssertEqual(HUDHitTest.tile(at: CGPoint(x: 85, y: 20), frames: frames), .memory)
        // The card margin and anything far away pick nothing.
        XCTAssertNil(HUDHitTest.tile(at: CGPoint(x: 2, y: 20), frames: frames))
        XCTAssertNil(HUDHitTest.tile(at: CGPoint(x: 30, y: 60), frames: frames))
        XCTAssertNil(HUDHitTest.tile(at: CGPoint(x: 30, y: 20), frames: [:]))
    }
}
