import XCTest
@testable import RulesKit
@testable import SettingsKit
@testable import AtoCore

final class TemperatureUnitTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1000)

    func testConversionsRoundTrip() {
        XCTAssertEqual(TemperatureUnit.fahrenheit.fromCelsius(100), 212, accuracy: 1e-9)
        XCTAssertEqual(TemperatureUnit.kelvin.fromCelsius(0), 273.15, accuracy: 1e-9)
        XCTAssertEqual(TemperatureUnit.fahrenheit.toCelsius(176), 80, accuracy: 1e-9)
        XCTAssertEqual(TemperatureUnit.kelvin.toCelsius(353.15), 80, accuracy: 1e-9)
        for unit in TemperatureUnit.allCases {
            XCTAssertEqual(unit.toCelsius(unit.fromCelsius(73.5)), 73.5, accuracy: 1e-9)
        }
    }

    func testFormatterAndSuffixAgree() {
        XCTAssertEqual(StatUnitFormatter.formatTemperature(80, unit: .fahrenheit), "176°F")
        XCTAssertEqual(StatUnitFormatter.formatTemperature(80, unit: .kelvin), "353 K")
        XCTAssertEqual(TemperatureUnit.celsius.suffix, "°C")
        XCTAssertEqual(TemperatureUnit.kelvin.suffix, " K")
        XCTAssertEqual(TemperatureUnit.kelvin.symbol, "K")
    }

    func testTemperatureThresholdIsEditedInUserUnitAndStoredInCelsius() {
        var rule = RuleDefinition(name: "t", metric: .maxTemperatureCelsius, op: .above, threshold: 80)
        XCTAssertEqual(rule.threshold(in: .fahrenheit), 176, accuracy: 1e-9)
        rule.setThreshold(194, in: .fahrenheit)
        XCTAssertEqual(rule.threshold, 90, accuracy: 1e-9)
        XCTAssertEqual(rule.threshold(in: .celsius), 90, accuracy: 1e-9)
        rule.setThreshold(300, in: .kelvin)
        XCTAssertEqual(rule.threshold, 26.85, accuracy: 1e-9)
    }

    func testNonTemperatureThresholdIsNeverConverted() {
        var rule = RuleDefinition(name: "c", metric: .cpuUsage, op: .above, threshold: 85)
        XCTAssertEqual(rule.threshold(in: .fahrenheit), 85)
        rule.setThreshold(60, in: .fahrenheit)
        XCTAssertEqual(rule.threshold, 60)
        XCTAssertTrue(RuleMetric.ssdTemperatureCelsius.isTemperature)
        XCTAssertFalse(RuleMetric.gpuPowerWatts.isTemperature)
    }

    private func hotSnapshot() -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.sensors = SensorsSample(sensors: [
            SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: 85)
        ])
        return snap
    }

    private func message(unit: TemperatureUnit) -> String? {
        let rule = RuleDefinition(name: "t", metric: .maxTemperatureCelsius, op: .above, threshold: 80, durationSeconds: 0, cooldownSeconds: 0)
        return RuleEvaluator().evaluate(rules: [rule], snapshot: hotSnapshot(), now: t0, temperatureUnit: unit).first?.summary.replacingOccurrences(of: ",", with: ".")  // LF uses the user's decimal separator
    }

    func testNotificationShowsValueAndThresholdInUserUnit() throws {
        let f = try XCTUnwrap(message(unit: .fahrenheit))
        XCTAssertTrue(f.contains("185.0°F"), f)
        XCTAssertTrue(f.contains("176.0°F"), f)
        XCTAssertFalse(f.contains("°C"), f)
        let k = try XCTUnwrap(message(unit: .kelvin))
        XCTAssertTrue(k.contains("358.1 K") || k.contains("358.2 K"), k)
        XCTAssertTrue(k.contains("353.1 K") || k.contains("353.2 K"), k)
        let c = try XCTUnwrap(message(unit: .celsius))
        XCTAssertTrue(c.contains("85.0°C") && c.contains("80.0°C"), c)
    }

    func testComparisonIgnoresTheDisplayUnit() {
        // 85 °C is above the stored 80 °C threshold whichever unit the message uses.
        for unit in TemperatureUnit.allCases { XCTAssertNotNil(message(unit: unit)) }
    }
}
