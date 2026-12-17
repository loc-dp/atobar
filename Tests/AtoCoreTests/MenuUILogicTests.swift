import SwiftUI
import XCTest
@testable import MenuUI
@testable import RulesKit
@testable import SettingsKit
@testable import AtoCore

/// The branching logic behind the popover cards: thresholds, labels, sorting and empty states.
final class MenuUILogicTests: XCTestCase {
    // MARK: - Verdicts and severity

    func testLatencyVerdictBands() {
        XCTAssertEqual(Verdict.latency(10).title, "Excellent")
        XCTAssertEqual(Verdict.latency(30).title, "Good")
        XCTAssertEqual(Verdict.latency(69.9).title, "Good")
        XCTAssertEqual(Verdict.latency(70).title, "Fair")
        XCTAssertEqual(Verdict.latency(150).title, "Poor")
        XCTAssertEqual(Verdict.latency(150).color, .red)
    }

    func testWifiSignalVerdictBands() {
        XCTAssertEqual(Verdict.wifiSignal(rssi: -60).title, "Excellent")
        XCTAssertEqual(Verdict.wifiSignal(rssi: -61).title, "Good")
        XCTAssertEqual(Verdict.wifiSignal(rssi: -70).title, "Good")
        XCTAssertEqual(Verdict.wifiSignal(rssi: -80).title, "Fair")
        XCTAssertEqual(Verdict.wifiSignal(rssi: -81).title, "Weak")
    }

    func testTemperatureVerdictBands() {
        XCTAssertEqual(Verdict.temperature(74.9).title, "Normal")
        XCTAssertEqual(Verdict.temperature(75).title, "Warm")
        XCTAssertEqual(Verdict.temperature(75).color, .orange)
        XCTAssertEqual(Verdict.temperature(90).title, "Hot")
    }

    func testMemoryPressureVerdictLevels() {
        XCTAssertEqual(Verdict.memoryPressure(level: 1).title, "Normal")
        XCTAssertEqual(Verdict.memoryPressure(level: 2).title, "Warning")
        XCTAssertEqual(Verdict.memoryPressure(level: 4).title, "Critical")
        // An unknown level reads as normal rather than alarming.
        XCTAssertEqual(Verdict.memoryPressure(level: 3).title, "Normal")
    }

    func testBatteryHealthVerdictBands() {
        XCTAssertEqual(Verdict.batteryHealth(80).title, "Normal")
        XCTAssertEqual(Verdict.batteryHealth(79.9).title, "Service soon")
        XCTAssertEqual(Verdict.batteryHealth(60).title, "Service soon")
        XCTAssertEqual(Verdict.batteryHealth(59.9).title, "Service")
    }

    func testLoadVerdictBands() {
        XCTAssertEqual(Verdict.load(0.69).title, "Light")
        XCTAssertEqual(Verdict.load(0.7).title, "Busy")
        XCTAssertEqual(Verdict.load(1.0).title, "Overloaded")
    }

    func testSeverityThresholds() {
        XCTAssertEqual(Severity.color(79.9, warn: 80, critical: 95), .primary)
        XCTAssertEqual(Severity.color(80, warn: 80, critical: 95), .orange)
        XCTAssertEqual(Severity.color(95, warn: 80, critical: 95), .red)
        XCTAssertEqual(Severity.fill(84, warn: 85, critical: 95), .green)
        XCTAssertEqual(Severity.fill(85, warn: 85, critical: 95), .yellow)
        XCTAssertEqual(Severity.fill(95, warn: 85, critical: 95), .red)
    }

    // MARK: - Trend and window labels

    func testTrendSummaryIsNilWithoutValues() {
        XCTAssertNil(trendSummary([Double](), format: { "\($0)" }))
        XCTAssertNil(trendSummary([Double?](repeating: nil, count: 3), format: { "\($0)" }))
    }

    func testTrendSummarySkipsGaps() {
        let summary = trendSummary([10, nil, 30, nil], format: { String(format: "%.0f", $0) })
        XCTAssertEqual(summary, "avg 20 · peak 30")
    }

    func testAverageIgnoresGaps() {
        XCTAssertNil(average([nil, nil]))
        XCTAssertNil(average([]))
        XCTAssertEqual(average([2, nil, 4]), 3)
    }

    func testHistoryWindowLabels() {
        XCTAssertEqual(historyWindowLabel(.day, sampleInterval: 1), "Last 24 hours")
        XCTAssertEqual(historyWindowLabel(.week, sampleInterval: 1), "Last 7 days")
        XCTAssertEqual(historyWindowLabel(.month, sampleInterval: 1), "Last 30 days")
        XCTAssertEqual(historyWindowLabel(.minute, sampleInterval: 0.5), "last 30 s")
        XCTAssertEqual(historyWindowLabel(.minute, sampleInterval: 1), "last 1 min")
        XCTAssertEqual(historyWindowLabel(.fiveMinutes, sampleInterval: 1), "last 5 min")
        XCTAssertEqual(historyWindowLabel(.hour, sampleInterval: 1), "last 1 h")
        XCTAssertEqual(historyWindowLabel(.hour, sampleInterval: 2), "last 2 h")
    }

    func testStoredRangeReadsAsHourWhileHistoryIsOff() {
        XCTAssertEqual(ChartRules.effectiveRange(stored: .week, keepHistory: false), .hour)
        XCTAssertEqual(ChartRules.effectiveRange(stored: .week, keepHistory: true), .week)
        XCTAssertEqual(ChartRules.effectiveRange(stored: .fiveMinutes, keepHistory: false), .fiveMinutes)
    }

    // MARK: - CPU

    func testCoreSummary() {
        XCTAssertEqual(CPULogic.coreSummary(performance: 8, middle: 0, efficiency: 0, other: 0), "8 cores")
        XCTAssertEqual(CPULogic.coreSummary(performance: 4, middle: 0, efficiency: 4, other: 0), "4 performance · 4 efficiency cores")
        XCTAssertEqual(
            CPULogic.coreSummary(performance: 4, middle: 6, efficiency: 4, other: 0),
            "4 performance cores · 6 middle cores · 4 efficiency cores"
        )
        XCTAssertEqual(
            CPULogic.coreSummary(performance: 2, middle: 0, efficiency: 0, other: 2),
            "2 performance cores · 2 other cores"
        )
    }

    // MARK: - Process rows

    func testProcessRowsLimitScaleAndHiddenChildren() {
        let child = ProcessStat(pid: 11, name: "Helper", cpuPercent: 5)
        let groups = [
            ProcessGroup(id: "a", displayName: "A", bundlePath: nil, bundleIdentifier: nil, primaryPID: 1, uid: 501,
                         memberCount: 4, cpuPercent: 40, children: [child]),
            ProcessGroup(id: "b", displayName: "B", bundlePath: nil, bundleIdentifier: nil, primaryPID: 2, uid: 501,
                         memberCount: 1, cpuPercent: 10),
            ProcessGroup(id: "c", displayName: "C", bundlePath: nil, bundleIdentifier: nil, primaryPID: 3, uid: 501,
                         memberCount: 1, cpuPercent: 5)
        ]
        let rows = processRows(groups, limit: 2, series: ProcessSeries(), value: \.cpuPercent, childValue: \.cpuPercent) {
            String(format: "%.1f%%", $0)
        }
        XCTAssertEqual(rows.map(\.id), ["a", "b"])
        XCTAssertEqual(rows[0].fraction, 1)
        XCTAssertEqual(rows[1].fraction, 0.25, accuracy: 1e-9)
        XCTAssertEqual(rows[0].value, "40.0%")
        XCTAssertEqual(rows[0].children.map(\.id), ["a#11"])
        XCTAssertEqual(rows[0].children[0].value, "5.0%")
        XCTAssertEqual(rows[0].hiddenChildCount, 3)
        XCTAssertTrue(rows[0].isExpandable)
        // A single-process row has nothing to expand, whatever its hidden count says.
        XCTAssertFalse(rows[1].isExpandable)
    }

    func testProcessRowsAllIdleDoNotDivideByZero() {
        let idle = ProcessGroup(id: "a", displayName: "A", bundlePath: nil, bundleIdentifier: nil, primaryPID: 1, uid: 501,
                                memberCount: 1, cpuPercent: 0)
        let rows = processRows([idle], series: ProcessSeries(), value: \.cpuPercent) { "\($0)" }
        XCTAssertEqual(rows[0].fraction, 0)
        XCTAssertTrue(processRows([ProcessGroup](), series: ProcessSeries(), value: \.cpuPercent) { "\($0)" }.isEmpty)
    }

    // MARK: - Memory and disks

    func testFreeSplitNeverGoesNegative() {
        XCTAssertEqual(MemoryLogic.freeSplit(free: 100, cached: 30).cached, 30)
        XCTAssertEqual(MemoryLogic.freeSplit(free: 100, cached: 30).trulyFree, 70)
        // Cached memory larger than free is clamped to free.
        XCTAssertEqual(MemoryLogic.freeSplit(free: 20, cached: 50).cached, 20)
        XCTAssertEqual(MemoryLogic.freeSplit(free: 20, cached: 50).trulyFree, 0)
    }

    func testBootVolumePrefersRoot() {
        func volume(_ name: String, _ path: String) -> DiskVolumeStat {
            DiskVolumeStat(id: path, name: name, mountPath: path, totalBytes: 100, freeBytes: 50, purgeableBytes: 0)
        }
        XCTAssertNil(DiskLogic.bootVolume([]))
        XCTAssertEqual(DiskLogic.bootVolume([volume("Ext", "/Volumes/Ext"), volume("Mac", "/")])?.name, "Mac")
        XCTAssertEqual(DiskLogic.bootVolume([volume("Ext", "/Volumes/Ext"), volume("Two", "/Volumes/Two")])?.name, "Ext")
    }

    func testSolidUsedBytes() {
        XCTAssertEqual(DiskLogic.solidUsedBytes(used: 100, purgeable: 30), 70)
        // Purgeable larger than used (or equal) leaves the used bytes as they are.
        XCTAssertEqual(DiskLogic.solidUsedBytes(used: 30, purgeable: 30), 30)
        XCTAssertEqual(DiskLogic.solidUsedBytes(used: 20, purgeable: 30), 20)
    }

    func testVolumeColorTurnsAtEightyFivePercent() {
        XCTAssertEqual(DiskLogic.volumeColor(usedPercent: 84.9, tint: .teal), .teal)
        XCTAssertEqual(DiskLogic.volumeColor(usedPercent: 85, tint: .teal), .yellow)
        XCTAssertEqual(DiskLogic.volumeColor(usedPercent: 95, tint: .teal), .red)
    }

    func testDriveHealthBadges() {
        XCTAssertEqual(DriveHealthRows.badge(for: .healthy).title, "Healthy")
        XCTAssertEqual(DriveHealthRows.badge(for: .worn).color, .orange)
        XCTAssertEqual(DriveHealthRows.badge(for: .warning).color, .red)
        XCTAssertEqual(DriveHealthRows.badge(for: .unknown).title, "No health data")
    }

    // MARK: - Network

    private func network(
        ssid: String = "", wifi: String = "", primary: String = "", reachable: Bool = true, vpn: Bool = false
    ) -> NetworkSample {
        var sample = NetworkSample()
        sample.wifiSSID = ssid
        sample.wifiInterfaceName = wifi
        sample.primaryInterface = primary
        sample.isInternetReachable = reachable
        sample.isVPNConnected = vpn
        return sample
    }

    func testConnectionNamePrefersSSIDThenWiFiThenInterface() {
        XCTAssertEqual(NetworkLogic.connectionName(network(ssid: "Home", wifi: "en0", primary: "en0")), "Home")
        XCTAssertEqual(NetworkLogic.connectionName(network(wifi: "en0", primary: "en0")), "Wi-Fi")
        // Wi-Fi exists but another interface carries the traffic.
        XCTAssertEqual(NetworkLogic.connectionName(network(wifi: "en0", primary: "en5")), "en5")
        XCTAssertEqual(NetworkLogic.connectionName(network(primary: "en5")), "en5")
        XCTAssertEqual(NetworkLogic.connectionName(network()), "Not connected")
    }

    func testNetworkSubtitle() {
        XCTAssertEqual(NetworkLogic.subtitle(network(ssid: "Home")), "Home")
        XCTAssertEqual(NetworkLogic.subtitle(network(ssid: "Home", vpn: true)), "Home · VPN")
        XCTAssertEqual(NetworkLogic.subtitle(network(ssid: "Home", reachable: false, vpn: true)), "No internet connection")
    }

    func testListedInterfacesNeedUpAndAnAddress() {
        func iface(_ name: String, up: Bool, v4: [String] = [], v6: [String] = []) -> NetworkInterfaceStat {
            NetworkInterfaceStat(
                id: name, name: name, isUp: up, isVPN: false, ipv4Addresses: v4, ipv6Addresses: v6,
                rxBytesPerSec: 0, txBytesPerSec: 0, totalRxBytes: 0, totalTxBytes: 0
            )
        }
        let all = [
            iface("en0", up: true, v4: ["10.0.0.2"]),
            iface("en1", up: false, v4: ["10.0.0.3"]),
            iface("en2", up: true),
            iface("utun0", up: true, v6: ["fe80::1"])
        ]
        XCTAssertEqual(NetworkLogic.listedInterfaces(all).map(\.name), ["en0", "utun0"])
    }

    func testPortsCardShowsForListenersOrPins() {
        let port = ListeningPort(
            port: 3000, pid: 1, processName: "node", startTime: 1, uid: 501, executablePath: nil,
            scope: .localhost, appBundlePath: nil, isAppHelper: false
        )
        XCTAssertFalse(NetworkLogic.showsPortsCard(ports: nil, pinned: [80]))
        XCTAssertFalse(NetworkLogic.showsPortsCard(ports: [], pinned: []))
        XCTAssertTrue(NetworkLogic.showsPortsCard(ports: [], pinned: [80]))
        XCTAssertTrue(NetworkLogic.showsPortsCard(ports: [port], pinned: []))
    }

    // MARK: - Sensors

    private let sensorList = [
        SensorReading(id: "group.hottest", label: "Hottest", kind: .temperature, value: 80, isSimple: true),
        SensorReading(id: "t1", label: "CPU", kind: .temperature, value: 60, isSimple: true),
        SensorReading(id: "t2", label: "Die 7", kind: .temperature, value: 55, isSimple: false),
        SensorReading(id: "PSTR", label: "System", kind: .power, value: 12, isSimple: true),
        SensorReading(id: "VD0R", label: "Adapter voltage", kind: .voltage, value: 20, isSimple: false)
    ]

    func testTemperaturesDropTheHottestAndFilterBySimpleMode() {
        let sensors = SensorsSample(sensors: sensorList)
        XCTAssertEqual(SensorsLogic.temperatures(sensors, mode: .simple).map(\.id), ["t1"])
        XCTAssertEqual(SensorsLogic.temperatures(sensors, mode: .detailed).map(\.id), ["t1", "t2"])
    }

    func testPowerReadingsFollowMode() {
        let sensors = SensorsSample(sensors: sensorList)
        XCTAssertEqual(SensorsLogic.powerReadings(sensors, mode: .simple).map(\.id), ["PSTR"])
        XCTAssertEqual(SensorsLogic.powerReadings(sensors, mode: .detailed).map(\.id), ["PSTR", "VD0R"])
    }

    func testFanAverageAndText() {
        XCTAssertNil(SensorsLogic.fanAverage([]))
        let fans = [
            FanReading(id: 0, label: "L", currentRPM: 1000, minRPM: 1000, maxRPM: 5000),
            FanReading(id: 1, label: "R", currentRPM: 2001, minRPM: 1000, maxRPM: 5000)
        ]
        XCTAssertEqual(SensorsLogic.fanAverage(fans), 1500.5)
        XCTAssertEqual(SensorsLogic.fanAverageText(1500.5), "1500 rpm")
        XCTAssertEqual(SensorsLogic.fanAverageText(0.9), "Off")
        XCTAssertEqual(SensorsLogic.fanAverageText(1), "1 rpm")
    }

    func testChartMaximums() {
        XCTAssertEqual(SensorsLogic.fanChartMax([]), 1000)
        XCTAssertEqual(SensorsLogic.fanChartMax([nil, 500]), 1000)
        XCTAssertEqual(SensorsLogic.fanChartMax([nil, 4000]), 4600, accuracy: 1e-9)
        XCTAssertEqual(SensorsLogic.temperatureChartMax([]), 100)
        XCTAssertEqual(SensorsLogic.temperatureChartMax([60, nil]), 100)
        XCTAssertEqual(SensorsLogic.temperatureChartMax([98, nil]), 103)
    }

    func testHistoryCardShowsForDataOrAStoredWindow() {
        XCTAssertFalse(SensorsLogic.showsHistoryCard(values: [], range: .hour))
        XCTAssertTrue(SensorsLogic.showsHistoryCard(values: [], range: .day))
        XCTAssertTrue(SensorsLogic.showsHistoryCard(values: [nil], range: .minute))
    }

    func testSensorReadingFormats() {
        func reading(_ kind: SensorKind, _ value: Double) -> SensorReading {
            SensorReading(id: "x", label: "x", kind: kind, value: value)
        }
        XCTAssertEqual(SensorsLogic.format(reading(.voltage, 20.123), temperatureUnit: .celsius), "20.12 V")
        XCTAssertEqual(SensorsLogic.format(reading(.amperage, 0.554), temperatureUnit: .celsius), "0.55 A")
        XCTAssertEqual(SensorsLogic.format(reading(.power, 11.25), temperatureUnit: .celsius), "11.2 W")
        XCTAssertEqual(SensorsLogic.format(reading(.frequency, 3204.6), temperatureUnit: .celsius), "3205 MHz")
        XCTAssertEqual(
            SensorsLogic.format(reading(.temperature, 50), temperatureUnit: .fahrenheit),
            StatUnitFormatter.formatTemperature(50, unit: .fahrenheit)
        )
        XCTAssertNotEqual(
            SensorsLogic.format(reading(.temperature, 50), temperatureUnit: .fahrenheit),
            SensorsLogic.format(reading(.temperature, 50), temperatureUnit: .celsius)
        )
    }

    // MARK: - Power

    func testBatteryStateText() {
        var battery = BatterySample()
        battery.state = .charging
        XCTAssertEqual(PowerLogic.stateText(battery), "Charging")
        battery.state = .charged
        XCTAssertEqual(PowerLogic.stateText(battery), "Fully charged")
        battery.state = .paused
        XCTAssertEqual(PowerLogic.stateText(battery), "Plugged in, not charging")
        battery.state = .draining
        XCTAssertEqual(PowerLogic.stateText(battery), "On battery")
        battery.state = .unknown
        battery.isPluggedIn = true
        XCTAssertEqual(PowerLogic.stateText(battery), "Plugged in")
        battery.isPluggedIn = false
        XCTAssertEqual(PowerLogic.stateText(battery), "On battery")
    }

    func testElectricalStripSkipsNoiseReadings() {
        func sample(_ readings: [(String, Double)]) -> SensorsSample {
            SensorsSample(sensors: readings.map { SensorReading(id: $0.0, label: $0.0, kind: .power, value: $0.1) })
        }
        XCTAssertEqual(PowerLogic.electricalStrip(SensorsSample()), [])
        XCTAssertEqual(
            PowerLogic.electricalStrip(sample([("PDTR", 11.24), ("VD0R", 20.1), ("ID0R", 0.55), ("PPBR", -3.0)])),
            ["11.2 W in", "20.1 V", "0.55 A", "battery -3.0 W"]
        )
        // Readings at or under their floor are idle noise.
        XCTAssertEqual(PowerLogic.electricalStrip(sample([("PDTR", 0.1), ("VD0R", 0.1), ("ID0R", 0.01), ("PPBR", 0.1)])), [])
        XCTAssertEqual(PowerLogic.electricalStrip(sample([("PPBR", 5)])), ["battery 5.0 W"])
    }

    /// A negative `PPBR` is a true reading, and so is an adapter that reads 0.
    func testElectricalStripShowsBatteryPowerDrawnFromTheBattery() {
        func sample(_ readings: [(String, Double)]) -> SensorsSample {
            SensorsSample(sensors: readings.map { SensorReading(id: $0.0, label: $0.0, kind: .power, value: $0.1) })
        }
        XCTAssertEqual(PowerLogic.electricalStrip(sample([("PPBR", -3.0)])), ["battery -3.0 W"])
        XCTAssertEqual(PowerLogic.electricalStrip(sample([("PDTR", 0), ("PPBR", -3.0)])), ["battery -3.0 W"])
    }

    func testLowBatteryOnlyWhileUnplugged() {
        var battery = BatterySample()
        battery.chargePercent = 20
        XCTAssertTrue(PowerLogic.isLow(battery))
        battery.chargePercent = 21
        XCTAssertFalse(PowerLogic.isLow(battery))
        battery.chargePercent = 5
        battery.isPluggedIn = true
        XCTAssertFalse(PowerLogic.isLow(battery))
    }

    func testRemainingCaptionAndValue() {
        var battery = BatterySample()
        battery.timeRemainingMinutes = 125
        XCTAssertEqual(PowerLogic.remainingCaption(battery), "Remaining")
        XCTAssertEqual(PowerLogic.remainingValue(battery), "2:05")
        battery.isPluggedIn = true
        battery.state = .charging
        XCTAssertEqual(PowerLogic.remainingCaption(battery), "Until full")
        battery.timeRemainingMinutes = nil
        XCTAssertEqual(PowerLogic.remainingValue(battery), "--:--")
        battery.state = .charged
        XCTAssertEqual(PowerLogic.remainingCaption(battery), "Full")
        battery.chargePercent = 100
        XCTAssertEqual(PowerLogic.remainingValue(battery), "100%")
        // macOS can call a battery charged a little below 100.
        battery.chargePercent = 96
        XCTAssertEqual(PowerLogic.remainingValue(battery), "96%")
    }

    // MARK: - Fans card

    func testFanStatusText() {
        XCTAssertEqual(FansCardLogic.statusText(nil), "Read-only")
        XCTAssertEqual(FansCardLogic.statusText(.unavailable), "Read-only")
        XCTAssertEqual(FansCardLogic.statusText(.automatic), "Automatic")
        XCTAssertEqual(FansCardLogic.statusText(.preset(.fullBlast)), "Full Blast")
        XCTAssertEqual(FansCardLogic.statusText(.presetWithRule(.silent)), "Silent + rule")
        XCTAssertEqual(FansCardLogic.statusText(.rule), "Rule curve")
        XCTAssertEqual(FansCardLogic.statusText(.manual), "Manual")
        XCTAssertEqual(FansCardLogic.statusText(.thermalGuard), "Thermal guard")
    }

    func testFanPresetNamesCoverEveryPreset() {
        XCTAssertEqual(FanPreset.allCases.map(FansCardLogic.name), ["Automatic", "Silent", "Balanced", "Cool", "Full Blast"])
    }

    func testFanStatusColor() {
        XCTAssertEqual(FansCardLogic.statusColor(.thermalGuard, tint: .blue), .red)
        XCTAssertEqual(FansCardLogic.statusColor(.manual, tint: .blue), .orange)
        XCTAssertEqual(FansCardLogic.statusColor(.rule, tint: .blue), .blue)
        XCTAssertEqual(FansCardLogic.statusColor(.preset(.cool), tint: .blue), .blue)
        XCTAssertEqual(FansCardLogic.statusColor(.presetWithRule(.cool), tint: .blue), .blue)
        XCTAssertEqual(FansCardLogic.statusColor(.automatic, tint: .blue), .secondary)
        XCTAssertEqual(FansCardLogic.statusColor(.unavailable, tint: .blue), .secondary)
        XCTAssertEqual(FansCardLogic.statusColor(nil, tint: .blue), .secondary)
    }

    func testFanHelperErrorMattersOnlyWhileDriving() {
        XCTAssertFalse(FansCardLogic.isDriving(nil))
        XCTAssertFalse(FansCardLogic.isDriving(.automatic))
        XCTAssertFalse(FansCardLogic.isDriving(.unavailable))
        for status: FanControlStatus in [.preset(.cool), .presetWithRule(.cool), .rule, .manual, .thermalGuard] {
            XCTAssertTrue(FansCardLogic.isDriving(status))
        }
    }

    func testFanChoiceFollowsMode() {
        XCTAssertEqual(FansCardLogic.choice(for: nil), .preset(.automatic))
        XCTAssertEqual(FansCardLogic.choice(for: .preset(.silent)), .preset(.silent))
        XCTAssertEqual(FansCardLogic.choice(for: .manual(targetsRPM: [0: 2000])), .manual)
        XCTAssertNil(FansCardLogic.manualTargets(nil))
        XCTAssertNil(FansCardLogic.manualTargets(.preset(.cool)))
        XCTAssertEqual(FansCardLogic.manualTargets(.manual(targetsRPM: [0: 2000])), [0: 2000])
    }

    func testFanManualEntryAndSliderStartAtLeastTheMinimum() {
        let stopped = FanReading(id: 0, label: "Left", currentRPM: 0, minRPM: 1200, maxRPM: 6000)
        let running = FanReading(id: 1, label: "Right", currentRPM: 3000, minRPM: 1400, maxRPM: 6500)
        XCTAssertEqual(FansCardLogic.manualEntryTargets([stopped, running]), [0: 1200, 1: 3000])
        XCTAssertEqual(FansCardLogic.sliderValue(for: stopped, targets: [:]), 1200)
        XCTAssertEqual(FansCardLogic.sliderValue(for: running, targets: [1: 4500]), 4500)
    }

    func testFanOffAndFillFraction() {
        let off = FanReading(id: 0, label: "Left", currentRPM: 0.5, minRPM: 1200, maxRPM: 6000)
        let on = FanReading(id: 0, label: "Left", currentRPM: 3000, minRPM: 1200, maxRPM: 6000)
        let broken = FanReading(id: 0, label: "Left", currentRPM: 500, minRPM: 0, maxRPM: 0)
        XCTAssertTrue(FansCardLogic.isOff(off))
        XCTAssertFalse(FansCardLogic.isOff(on))
        XCTAssertEqual(FansCardLogic.speedFraction(on), 0.5)
        // A fan that reports no maximum does not divide by zero.
        XCTAssertEqual(FansCardLogic.speedFraction(broken), 500)
    }

    // MARK: - Listening ports rows

    private func portRow(
        scope: BindScope = .localhost, container: DockerContainerRef? = nil, stack: PortStack? = nil
    ) -> ListeningPort {
        ListeningPort(
            port: 3000, pid: 42, processName: "node", startTime: 1, uid: 501, executablePath: nil,
            scope: scope, appBundlePath: nil, isAppHelper: false, container: container, stack: stack
        )
    }

    func testPortScopeText() {
        XCTAssertEqual(PortRowLogic.scopeText(.localhost), "localhost")
        XCTAssertEqual(PortRowLogic.scopeText(.all), "all interfaces")
        XCTAssertEqual(PortRowLogic.scopeText(.specific("192.168.1.5")), "192.168.1.5")
    }

    func testPortBadgeShowsRuntimeForContainersElseStack() {
        let withRuntime = DockerContainerRef(id: "c", name: "db", image: "postgres", runtime: .orbstack)
        let noRuntime = DockerContainerRef(id: "c", name: "db", image: "postgres")
        XCTAssertEqual(PortRowLogic.badgeText(for: portRow(container: withRuntime, stack: .node)), ContainerRuntime.orbstack.displayName)
        // A container with an unknown engine shows nothing, not the stack of its port proxy.
        XCTAssertNil(PortRowLogic.badgeText(for: portRow(container: noRuntime, stack: .node)))
        XCTAssertEqual(PortRowLogic.badgeText(for: portRow(stack: .node)), PortStack.node.displayName)
        XCTAssertNil(PortRowLogic.badgeText(for: portRow()))
    }

    func testPortDetailLine() {
        XCTAssertNil(PortRowLogic.detailLine(projectFolder: nil, containerStatus: nil))
        XCTAssertNil(PortRowLogic.detailLine(projectFolder: nil, containerStatus: ""))
        XCTAssertEqual(PortRowLogic.detailLine(projectFolder: "/Users/me/code/shop", containerStatus: nil), "shop")
        XCTAssertEqual(PortRowLogic.detailLine(projectFolder: nil, containerStatus: "Up 3 hours"), "Up 3 hours")
        XCTAssertEqual(PortRowLogic.detailLine(projectFolder: "/a/shop", containerStatus: "Up 3 hours"), "shop · Up 3 hours")
    }

    func testPortStopFailureNamesTheEngine() {
        let podman = DockerContainerRef(id: "c", name: "db", image: "x", runtime: .podman)
        XCTAssertEqual(
            PortRowLogic.stopFailure(for: portRow(container: podman)),
            "\(ContainerRuntime.podman.displayName) could not stop the container"
        )
        XCTAssertEqual(PortRowLogic.stopFailure(for: portRow()), "Docker could not stop the container")
    }

    func testPortStopPhaseForSignalOutcome() {
        XCTAssertEqual(PortRowLogic.phase(for: .sent), .stopped)
        XCTAssertEqual(PortRowLogic.phase(for: .gone), .failed("Process already exited", canForce: false))
        XCTAssertEqual(PortRowLogic.phase(for: .replaced), .failed("Process already exited", canForce: false))
        XCTAssertEqual(PortRowLogic.phase(for: .failed(1)), .failed("Could not stop (error 1)", canForce: false))
    }
}
