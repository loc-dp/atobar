import XCTest
@testable import AtoCore
import SettingsKit

final class MenubarReadoutTests: XCTestCase {
    private func memory() -> MemorySample {
        var m = MemorySample()
        m.totalBytes = 16_000_000_000
        m.appBytes = 6_000_000_000
        m.wiredBytes = 2_000_000_000
        m.compressedBytes = 0
        m.pressurePercent = 30
        return m
    }

    func testMemoryPressureIsTheDefaultReading() {
        let m = memory()
        XCTAssertEqual(MenubarReadout.memoryFraction(m, value: .pressure), 0.30, accuracy: 0.0001)
        XCTAssertEqual(MenubarReadout.memoryText(m, value: .pressure, base: .si), "30%")
    }

    func testMemoryUsedPercentAndBytes() {
        let m = memory()
        XCTAssertEqual(MenubarReadout.memoryFraction(m, value: .usedPercent), 0.50, accuracy: 0.0001)
        XCTAssertEqual(MenubarReadout.memoryText(m, value: .usedPercent, base: .si), "50%")
        // The ring still shows how full RAM is when the text is a byte count.
        XCTAssertEqual(MenubarReadout.memoryFraction(m, value: .usedBytes), 0.50, accuracy: 0.0001)
        XCTAssertEqual(MenubarReadout.memoryText(m, value: .usedBytes, base: .si), "8.0 GB")
    }

    func testMemoryTemplateIsAtLeastAsWideAsTheText() {
        var m = memory()
        m.totalBytes = 192_000_000_000
        m.wiredBytes = 0
        for used: UInt64 in [5_000_000_000, 16_700_000_000, 99_000_000_000, 120_000_000_000, 190_000_000_000] {
            m.appBytes = used
            for value in MemoryMenubarValue.allCases {
                for base in CapacityBase.allCases {
                    let text = MenubarReadout.memoryText(m, value: value, base: base)
                    XCTAssertGreaterThanOrEqual(MenubarReadout.memoryTemplate(value: value, base: base).count, text.count, "\(text) \(base)")
                }
            }
        }
    }

    func testTemperatureSources() {
        let sensors = SensorsSample(sensors: [
            SensorReading(id: "group.cpu.p", label: "P", kind: .temperature, value: 50, isSimple: true),
            SensorReading(id: "group.gpu", label: "GPU", kind: .temperature, value: 45, isSimple: true),
            SensorReading(id: SensorsSample.hottestSensorID, label: "Hot", kind: .temperature, value: 70, isSimple: true)
        ])
        XCTAssertEqual(MenubarReadout.temperature(sensors, source: .cpuAverage), 50)
        XCTAssertEqual(MenubarReadout.temperature(sensors, source: .hottest), 70)
        XCTAssertEqual(MenubarReadout.temperature(sensors, source: .gpu), 45)
        // A sensor the Mac does not have reads as unknown, not as another sensor's value.
        XCTAssertNil(MenubarReadout.temperature(sensors, source: .ssd))
    }

    func testCPUAverageFallsBackToEfficiencyCores() {
        let sensors = SensorsSample(sensors: [
            SensorReading(id: "group.cpu.e", label: "E", kind: .temperature, value: 41, isSimple: true)
        ])
        XCTAssertEqual(MenubarReadout.temperature(sensors, source: .cpuAverage), 41)
    }

    func testStartupVolumePrefersRoot() {
        var disk = DiskSample()
        XCTAssertNil(MenubarReadout.startupVolume(disk))
        let usb = DiskVolumeStat(id: "u", name: "USB", mountPath: "/Volumes/USB", totalBytes: 100, freeBytes: 10, purgeableBytes: 0, isInternal: false, isRemovable: true, isEjectable: true)
        let root = DiskVolumeStat(id: "r", name: "Macintosh HD", mountPath: "/", totalBytes: 100, freeBytes: 60, purgeableBytes: 0, isInternal: true, isRemovable: false, isEjectable: false)
        disk.volumes = [usb, root]
        XCTAssertEqual(MenubarReadout.startupVolume(disk)?.id, "r")
        disk.volumes = [usb]
        XCTAssertEqual(MenubarReadout.startupVolume(disk)?.id, "u")
    }

    func testBatteryTimeOnlyWhileChargingOrDraining() {
        var b = BatterySample()
        b.hasBattery = true
        b.state = .draining
        b.timeRemainingMinutes = 135
        XCTAssertEqual(MenubarReadout.batteryTimeText(b), "2:15")
        b.timeRemainingMinutes = nil
        XCTAssertEqual(MenubarReadout.batteryTimeText(b), "--:--")
        b.state = .charging
        b.timeRemainingMinutes = 40
        XCTAssertEqual(MenubarReadout.batteryTimeText(b), "0:40")
        b.state = .charged
        XCTAssertNil(MenubarReadout.batteryTimeText(b))
        b.state = .paused
        XCTAssertNil(MenubarReadout.batteryTimeText(b))
        b.hasBattery = false
        b.state = .draining
        XCTAssertNil(MenubarReadout.batteryTimeText(b))
    }

    func testBatteryWattsTextIsSignedWithOneDecimal() {
        XCTAssertEqual(MenubarReadout.batteryWattsText(-12.34), "\u{2212}12.3 W")
        XCTAssertEqual(MenubarReadout.batteryWattsText(8.06), "8.1 W")
        XCTAssertEqual(MenubarReadout.batteryWattsText(0), "0.0 W")
        XCTAssertEqual(MenubarReadout.batteryWattsText(nil), "-- W")
    }

    /// A battery that rests reads a few milliwatts either way, and "\u{2212}0.0 W" would be a state it is not in.
    func testBatteryWattsTextNeverShowsANegativeZero() {
        XCTAssertEqual(MenubarReadout.batteryWattsText(0.03), "0.0 W")
        XCTAssertEqual(MenubarReadout.batteryWattsText(-0.03), "0.0 W")
        XCTAssertEqual(MenubarReadout.batteryWattsText(-0.049), "0.0 W")
        XCTAssertEqual(MenubarReadout.batteryWattsText(-0.06), "\u{2212}0.1 W")
        XCTAssertEqual(MenubarReadout.batteryWattsText(.nan), "-- W")
    }

    func testBatteryValueTextFollowsTheChoice() {
        var b = BatterySample()
        b.hasBattery = true
        b.chargePercent = 76
        b.batteryWatts = -12.34
        XCTAssertEqual(MenubarReadout.batteryValueText(b, value: .percent), "76%")
        XCTAssertEqual(MenubarReadout.batteryValueText(b, value: .watts), "\u{2212}12.3 W")
        // No limit in force: only the percentage, never a made-up limit.
        XCTAssertEqual(MenubarReadout.batteryValueText(b, value: .percentAndLimit), "76%")
        b.chargeLimit = 80
        XCTAssertEqual(MenubarReadout.batteryValueText(b, value: .percentAndLimit), "76/80%")
        XCTAssertEqual(MenubarReadout.batteryValueText(b, value: .percent), "76%")
        b.batteryWatts = nil
        XCTAssertEqual(MenubarReadout.batteryValueText(b, value: .watts), "-- W")
    }

    func testBatteryLimitSuffixOnlyWithAKnownLimit() {
        var b = BatterySample()
        XCTAssertNil(MenubarReadout.batteryLimitSuffix(b))
        b.chargeLimit = 80
        XCTAssertEqual(MenubarReadout.batteryLimitSuffix(b), "/80%")
    }
}
