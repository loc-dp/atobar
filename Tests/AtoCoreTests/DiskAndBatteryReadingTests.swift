import XCTest
@testable import AtoCore

final class DiskAndBatteryReadingTests: XCTestCase {
    private func totals(_ read: UInt64, _ written: UInt64) -> DiskIOTotals {
        DiskIOTotals(read: read, written: written)
    }

    func testDiskDeltaSteadyStateSumsPerEntryGrowth() {
        let previous: [UInt64: DiskIOTotals] = [1: totals(1_000, 500), 2: totals(10_000, 0)]
        let current: [UInt64: DiskIOTotals] = [1: totals(1_300, 900), 2: totals(10_050, 7)]
        XCTAssertEqual(DiskIODelta.delta(current: current, previous: previous), totals(350, 407))
    }

    func testDiskDeltaNewEntryContributesZeroOnItsFirstTick() {
        let previous: [UInt64: DiskIOTotals] = [1: totals(1_000, 500)]
        // A mounted disk image arrives with a large lifetime total that must not show as a spike.
        let current: [UInt64: DiskIOTotals] = [1: totals(1_100, 500), 9: totals(50_000_000_000, 40_000_000_000)]
        XCTAssertEqual(DiskIODelta.delta(current: current, previous: previous), totals(100, 0))
    }

    func testDiskDeltaVanishedEntryIsIgnored() {
        let previous: [UInt64: DiskIOTotals] = [1: totals(1_000, 500), 2: totals(9_000_000, 9_000_000)]
        let current: [UInt64: DiskIOTotals] = [1: totals(1_040, 520)]
        XCTAssertEqual(DiskIODelta.delta(current: current, previous: previous), totals(40, 20))
    }

    func testDiskDeltaCounterResetContributesZero() {
        let previous: [UInt64: DiskIOTotals] = [1: totals(5_000, 5_000), 2: totals(100, 100)]
        // Entry 1 went down (reset); entry 2 is a real change and still counts.
        let current: [UInt64: DiskIOTotals] = [1: totals(40, 6_000), 2: totals(160, 130)]
        XCTAssertEqual(DiskIODelta.delta(current: current, previous: previous), totals(60, 1_030))
    }

    func testDiskDeltaWithoutBaselineIsZero() {
        XCTAssertEqual(DiskIODelta.delta(current: [1: totals(9, 9)], previous: [:]), totals(0, 0))
    }

    func testSignedInt64ReadsAWrappedNegativeAmperage() {
        let wrapped = NSNumber(value: UInt64(bitPattern: -1500))
        XCTAssertNil(wrapped as? Double, "the old `as? Double` read rejects the wrapped value")
        XCTAssertEqual(BatteryRegistry.signedInt64(wrapped), -1500)
    }

    func testSignedInt64KeepsPositiveAndMissingValues() {
        XCTAssertEqual(BatteryRegistry.signedInt64(NSNumber(value: 2_345)), 2_345)
        XCTAssertEqual(BatteryRegistry.signedInt64(NSNumber(value: 0)), 0)
        XCTAssertNil(BatteryRegistry.signedInt64(nil))
        XCTAssertNil(BatteryRegistry.signedInt64("1500"))
    }

    func testWattsIsAbsoluteForDischargingAndCharging() {
        // 12.8 V x 1.5 A = 19.2 W whichever way the current flows.
        XCTAssertEqual(BatteryRegistry.watts(voltageMv: 12_800, amperageMa: -1_500), 19.2, accuracy: 1e-9)
        XCTAssertEqual(BatteryRegistry.watts(voltageMv: 12_800, amperageMa: 1_500), 19.2, accuracy: 1e-9)
        XCTAssertEqual(BatteryRegistry.watts(voltageMv: 12_800, amperageMa: 0), 0)
    }

    func testHIDDevicesAreReadAtMostEveryIntervalUnlessDetailed() {
        var clock = Date(timeIntervalSince1970: 1000)
        var reads = 0
        let mouse = BluetoothBatteryDevice(id: "m", name: "Mouse", percent: 70, category: "Bluetooth")
        let sampler = BatterySampler(
            accessoryInterval: 60,
            readAccessories: { [] },
            readHID: { reads += 1; return [mouse] },
            now: { clock }
        )
        XCTAssertEqual(sampler.hidDevices(detailed: false), [mouse])
        clock += 59
        _ = sampler.hidDevices(detailed: false)
        XCTAssertEqual(reads, 1)
        _ = sampler.hidDevices(detailed: true)
        XCTAssertEqual(reads, 2)
        clock += 60
        _ = sampler.hidDevices(detailed: false)
        XCTAssertEqual(reads, 3)
    }

    func testHealthFromTopLevelKeys() throws {
        let top: [String: Any] = ["DesignCapacity": 6_000, "AppleRawMaxCapacity": 5_400, "NominalChargeCapacity": 5_100]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: top, batteryData: nil)), 85, accuracy: 1e-9)
    }

    func testHealthFallsBackToNestedBatteryData() throws {
        let nested: [String: Any] = ["DesignCapacity": 6_249, "AppleRawMaxCapacity": 5_572, "NominalChargeCapacity": 5_724]
        let health = try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: [:], batteryData: nested))
        XCTAssertEqual(health, 5_724.0 / 6_249.0 * 100, accuracy: 1e-9)
    }

    func testHealthReferenceOrderIsNominalThenRawMaxThenDesign() throws {
        let nominal: [String: Any] = ["DesignCapacity": 1_000, "NominalChargeCapacity": 800, "AppleRawMaxCapacity": 700]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: nominal, batteryData: nil)), 80, accuracy: 1e-9)
        let rawOnly: [String: Any] = ["DesignCapacity": 1_000, "AppleRawMaxCapacity": 700]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: rawOnly, batteryData: nil)), 70, accuracy: 1e-9)
        let designOnly: [String: Any] = ["DesignCapacity": 1_000]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: [:], batteryData: designOnly)), 100, accuracy: 1e-9)
    }

    func testHealthTopLevelWinsOverNestedPerKey() throws {
        let top: [String: Any] = ["DesignCapacity": 1_000]
        let nested: [String: Any] = ["DesignCapacity": 9_999, "AppleRawMaxCapacity": 500]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: top, batteryData: nested)), 50, accuracy: 1e-9)
    }

    func testHealthIsClampedAndNilWithoutDesign() {
        let over: [String: Any] = ["DesignCapacity": 1_000, "AppleRawMaxCapacity": 1_200]
        XCTAssertEqual(BatteryRegistry.healthPercent(topLevel: over, batteryData: nil), 100)
        XCTAssertNil(BatteryRegistry.healthPercent(topLevel: [:], batteryData: nil))
        XCTAssertNil(BatteryRegistry.healthPercent(topLevel: ["DesignCapacity": 0], batteryData: ["AppleRawMaxCapacity": 5]))
        XCTAssertNil(BatteryRegistry.healthPercent(topLevel: ["AppleRawMaxCapacity": 5_000], batteryData: nil))
    }

    func testAZeroOrNegativeReferenceCapacityFallsThroughToTheNextKey() throws {
        let zeroNominal: [String: Any] = ["DesignCapacity": 1_000, "NominalChargeCapacity": 0, "AppleRawMaxCapacity": 800]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: zeroNominal, batteryData: nil)), 80, accuracy: 1e-9)
        let bothZero: [String: Any] = ["DesignCapacity": 1_000, "NominalChargeCapacity": 0, "AppleRawMaxCapacity": -1]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.healthPercent(topLevel: bothZero, batteryData: nil)), 100, accuracy: 1e-9)
    }
}

final class ChargerDetailsTests: XCTestCase {
    func testParsesFullDetails() throws {
        let details: [String: Any] = [
            "Watts": 140, "Name": "pd charger", "Current": 4700, "AdapterVoltage": 28000, "IsWireless": false
        ]
        let charger = try XCTUnwrap(BatteryRegistry.charger(from: details))
        XCTAssertEqual(charger.watts, 140)
        XCTAssertEqual(charger.currentMilliamps, 4700)
        XCTAssertEqual(charger.voltageMillivolts, 28000)
        XCTAssertFalse(charger.isWireless)
        XCTAssertEqual(charger.summary, "140 W USB PD")
    }

    func testAcceptsPlainVoltageKeyAndDescriptionAsName() throws {
        let details: [String: Any] = ["Watts": 96, "Voltage": 20000, "Name": "MagSafe 3"]
        let charger = try XCTUnwrap(BatteryRegistry.charger(from: details))
        XCTAssertEqual(charger.voltageMillivolts, 20000)
        XCTAssertEqual(charger.summary, "96 W MagSafe")
    }

    func testMissingWattsFallsBackToVoltageTimesCurrent() throws {
        let details: [String: Any] = ["AdapterVoltage": 20000, "Current": 3490, "Description": "pd charger"]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.charger(from: details)).watts, 70)
    }

    func testRealMacSampleReadsSeventyWattUSBPD() throws {
        let details: [String: Any] = [
            "AdapterID": 0, "AdapterVoltage": 20000, "Current": 3490, "Description": "pd charger",
            "IsWireless": false, "Watts": 70
        ]
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.charger(from: details)).summary, "70 W USB PD")
    }

    func testWirelessAndUnknownNameStayDistinct() throws {
        let wireless = try XCTUnwrap(BatteryRegistry.charger(from: ["Watts": 15, "IsWireless": true]))
        XCTAssertTrue(wireless.isWireless)
        XCTAssertEqual(wireless.summary, "15 W Wireless")
        let other = try XCTUnwrap(BatteryRegistry.charger(from: ["Watts": 30, "Name": "acme dock"]))
        XCTAssertEqual(other.summary, "30 W Acme dock")
        let generic = try XCTUnwrap(BatteryRegistry.charger(from: ["Watts": 30, "Name": "AC Charger"]))
        XCTAssertEqual(generic.summary, "30 W")
        let usb = try XCTUnwrap(BatteryRegistry.charger(from: ["Watts": 30, "Name": "usb adapter"]))
        XCTAssertEqual(usb.summary, "30 W USB")
    }

    func testWattsOnlyAndNameOnly() throws {
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.charger(from: ["Watts": 61])).summary, "61 W")
        XCTAssertEqual(try XCTUnwrap(BatteryRegistry.charger(from: ["Name": "pd charger"])).summary, "USB PD")
        XCTAssertNil(BatteryRegistry.charger(from: ["Name": "ac charger"]))
    }

    func testMissingOrEmptyDetailsGiveNil() {
        XCTAssertNil(BatteryRegistry.charger(from: nil))
        XCTAssertNil(BatteryRegistry.charger(from: [:]))
        XCTAssertNil(BatteryRegistry.charger(from: ["Watts": 0, "Current": 0, "IsWireless": false]))
        XCTAssertNil(BatteryRegistry.charger(from: ["Name": "  "]))
    }

    func testBatterySampleWithoutChargerDecodesFromOldJSON() throws {
        let data = try JSONEncoder().encode(BatterySample())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "charger")
        let old = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(try JSONDecoder().decode(BatterySample.self, from: old).charger)
    }
}
