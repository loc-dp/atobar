import XCTest
@testable import RulesKit
@testable import SettingsKit
@testable import AtoCore

final class SMARTRuleTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1000)

    private func drive(
        _ id: String,
        temp: Double? = nil,
        life: Int? = nil,
        warning: UInt8? = nil,
        spare: Int? = nil,
        threshold: Int? = nil,
        data: Bool = true
    ) -> SMARTDiskStatus {
        SMARTDiskStatus(
            id: id, deviceName: "Drive \(id)", temperatureCelsius: temp, lifeUsedPercent: life,
            criticalWarning: warning, availableSparePercent: spare, availableSpareThresholdPercent: threshold,
            hasHealthData: data
        )
    }

    private func snapshot(_ disks: [SMARTDiskStatus]) -> TelemetrySnapshot {
        var snap = TelemetrySnapshot()
        snap.disk.smartDisks = disks
        return snap
    }

    private func matches(_ metric: RuleMetric, above threshold: Double, in snap: TelemetrySnapshot) -> Bool {
        let rule = RuleDefinition(name: "r", metric: metric, op: .above, threshold: threshold, durationSeconds: 0, cooldownSeconds: 0)
        return !RuleEvaluator().evaluate(rules: [rule], snapshot: snap, now: t0).isEmpty
    }

    func testSSDMetricsUseHottestAndMostWorn() {
        let snap = snapshot([
            drive("a", temp: 40, life: 9),
            drive("b", temp: 55, life: 3),
            drive("c", temp: 99, life: 99, data: false)
        ])
        XCTAssertTrue(matches(.ssdTemperatureCelsius, above: 50, in: snap))
        XCTAssertTrue(matches(.ssdLifeUsedPercent, above: 8, in: snap))
        XCTAssertFalse(matches(.ssdTemperatureCelsius, above: 60, in: snap))
        XCTAssertFalse(matches(.ssdLifeUsedPercent, above: 10, in: snap))
    }

    func testSSDMetricsWithoutDataDoNotMatch() {
        let none = snapshot([])
        let noData = snapshot([drive("c", temp: 99, life: 99, data: false)])
        let noValues = snapshot([drive("d")])
        for snap in [none, noData, noValues] {
            XCTAssertFalse(matches(.ssdTemperatureCelsius, above: 0, in: snap))
            XCTAssertFalse(matches(.ssdLifeUsedPercent, above: 0, in: snap))
        }
    }

    func testSourceModuleAndExtras() {
        XCTAssertEqual(RuleMetric.ssdTemperatureCelsius.sourceModule, .disks)
        XCTAssertEqual(RuleMetric.ssdLifeUsedPercent.sourceModule, .disks)

        let enabled = RuleDefinition(name: "ssd", metric: .ssdLifeUsedPercent, op: .above, threshold: 80)
        var disabled = enabled
        disabled.enabled = false
        let cpu = RuleDefinition(name: "cpu", metric: .cpuUsage, op: .above, threshold: 80)
        XCTAssertEqual(RuleCoordinator.extras(for: [enabled]), [.fastSMART])
        XCTAssertEqual(RuleCoordinator.extras(for: [disabled]), [])
        XCTAssertEqual(RuleCoordinator.extras(for: [cpu]), [])
    }

    func testWarningTrackerFiresOnceAndRearms() {
        let healthy = drive("a", temp: 40, life: 1, warning: 0, spare: 100, threshold: 10)
        let warning = drive("a", temp: 40, life: 1, warning: 0x04, spare: 100, threshold: 10)
        XCTAssertEqual(healthy.health, .healthy)
        XCTAssertEqual(warning.health, .warning)

        var tracker = SMARTWarningTracker()
        let counts = [healthy, warning, warning, healthy, warning].map { tracker.newlyWarning([$0]).count }
        XCTAssertEqual(counts, [0, 1, 0, 0, 1])
    }

    func testWarningTrackerForgetsUnpluggedDrive() {
        let warning = drive("a", warning: 0x01, data: true)
        var tracker = SMARTWarningTracker()
        XCTAssertEqual(tracker.newlyWarning([warning]).count, 1)
        XCTAssertEqual(tracker.newlyWarning([]).count, 0)
        XCTAssertEqual(tracker.newlyWarning([warning]).count, 1)
    }

    func testWarningReason() {
        let critical = drive("a", warning: 0x04)
        XCTAssertTrue(SMARTWarningTracker.reason(for: critical).contains("0x04"))
        let spare = drive("b", warning: 0, spare: 5, threshold: 10)
        XCTAssertEqual(SMARTWarningTracker.reason(for: spare), L("available spare below threshold"))
    }
}
