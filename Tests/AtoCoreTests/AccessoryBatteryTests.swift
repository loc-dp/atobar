import XCTest
@testable import AtoCore

final class AccessoryBatteryTests: XCTestCase {
    private func desc(
        name: String = "Buds", part: String = "Single", current: Any? = 100, max: Any? = 100,
        group: String? = nil, id: String? = "ID-1", type: String = "Accessory Source",
        charging: Any? = nil, category: String? = "Headset"
    ) -> [String: Any] {
        var d: [String: Any] = ["Name": name, "Part Identifier": part, "Type": type]
        if let current { d["Current Capacity"] = current }
        if let max { d["Max Capacity"] = max }
        if let group { d["Group Identifier"] = group }
        if let id { d["Accessory Identifier"] = id }
        if let charging { d["Is Charging"] = charging }
        if let category { d["Accessory Category"] = category }
        return d
    }

    func testFreeBudsEntry() throws {
        let d: [String: Any] = [
            "Name": "HUAWEI FreeBuds SE 2", "Transport Type": "Bluetooth", "Part Identifier": "Single",
            "Is Charging": 0, "Power Source State": "Battery Power", "Max Capacity": 100,
            "Accessory Identifier": "8E603570-0397-FFB1-32E1-E5BAB680D30B", "Type": "Accessory Source",
            "Accessory Category": "Headset", "Low Warn Level": 20, "Current Capacity": 100,
            "Is Present": 1, "Is Charged": 1, "Time to Full Charge": -1
        ]
        let e = try XCTUnwrap(AccessoryBattery.entry(from: d))
        XCTAssertEqual(e.part, .whole)
        XCTAssertEqual(e.percent, 100)
        XCTAssertEqual(e.category, "Headset")
        XCTAssertFalse(e.isCharging)
        XCTAssertEqual(e.groupKey, "8E603570-0397-FFB1-32E1-E5BAB680D30B")
    }

    func testAirPodsTrioGroups() throws {
        let entries = [
            desc(name: "AirPods", part: "Left", current: 80, group: "G"),
            desc(name: "AirPods", part: "Right", current: 60, group: "G"),
            desc(name: "AirPods", part: "Case", current: 40, group: "G", charging: true)
        ].compactMap { AccessoryBattery.entry(from: $0) }
        XCTAssertEqual(entries.count, 3)
        let devices = AccessoryBattery.group(entries)
        XCTAssertEqual(devices.count, 1)
        let d = try XCTUnwrap(devices.first)
        XCTAssertEqual(d.id, "G")
        XCTAssertEqual(d.percent, 60)
        XCTAssertEqual(d.leftPercent, 80)
        XCTAssertEqual(d.rightPercent, 60)
        XCTAssertEqual(d.casePercent, 40)
        XCTAssertEqual(d.isCharging, true)
    }

    func testWholeDeviceHasNoSplitFields() throws {
        let e = try XCTUnwrap(AccessoryBattery.entry(from: desc(current: 55)))
        let d = try XCTUnwrap(AccessoryBattery.group([e]).first)
        XCTAssertEqual(d.percent, 55)
        XCTAssertNil(d.leftPercent)
        XCTAssertNil(d.casePercent)
    }

    func testSkipsBadCapacity() {
        XCTAssertNil(AccessoryBattery.entry(from: desc(max: 0)))
        XCTAssertNil(AccessoryBattery.entry(from: desc(current: nil)))
        XCTAssertNil(AccessoryBattery.entry(from: desc(max: nil)))
        XCTAssertNil(AccessoryBattery.entry(from: desc(type: "InternalBattery")))
    }

    func testPercentRoundedAndClamped() throws {
        XCTAssertEqual(try XCTUnwrap(AccessoryBattery.entry(from: desc(current: 1, max: 3))).percent, 33)
        XCTAssertEqual(try XCTUnwrap(AccessoryBattery.entry(from: desc(current: 150, max: 100))).percent, 100)
    }

    func testGroupKeyFallbacks() throws {
        XCTAssertEqual(try XCTUnwrap(AccessoryBattery.entry(from: desc(id: nil))).groupKey, "Buds")
        XCTAssertEqual(try XCTUnwrap(AccessoryBattery.entry(from: desc(group: "G"))).groupKey, "G")
        XCTAssertEqual(try XCTUnwrap(AccessoryBattery.entry(from: desc(category: nil))).category, "Bluetooth")
    }

    func testMergeDropsHIDDuplicate() {
        let acc = BluetoothBatteryDevice(id: "A", name: "HUAWEI FreeBuds SE 2", percent: 100, category: "Headset")
        let dupe = BluetoothBatteryDevice(id: "x", name: "huawei freebuds se 2 ", percent: 90)
        let mouse = BluetoothBatteryDevice(id: "m", name: "Magic Mouse", percent: 50)
        let merged = AccessoryBattery.merge(accessories: [acc], hid: [dupe, mouse])
        XCTAssertEqual(merged.map { $0.name }, ["HUAWEI FreeBuds SE 2", "Magic Mouse"])
        XCTAssertEqual(merged.first?.percent, 100)
    }

    // MARK: - Read throttle

    func testAccessoriesAreReadAtMostEvery30SecondsUnlessDetailed() {
        var clock = Date(timeIntervalSince1970: 1000)
        var reads = 0
        let buds = BluetoothBatteryDevice(id: "b", name: "Buds", percent: 50, category: "Headset")
        let sampler = BatterySampler(accessoryInterval: 30, readAccessories: { reads += 1; return [buds] }, now: { clock })

        XCTAssertEqual(sampler.accessories(detailed: false), [buds])
        XCTAssertEqual(reads, 1)
        clock += 29
        XCTAssertEqual(sampler.accessories(detailed: false), [buds], "cached result between reads")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(sampler.accessories(detailed: true), [buds])
        XCTAssertEqual(reads, 2, "the Power popover always reads")
        clock += 29
        _ = sampler.accessories(detailed: false)
        XCTAssertEqual(reads, 2, "the detailed read restarted the interval")
        clock += 1
        _ = sampler.accessories(detailed: false)
        XCTAssertEqual(reads, 3)
    }
}
