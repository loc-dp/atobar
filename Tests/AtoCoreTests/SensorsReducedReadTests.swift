import XCTest
import SettingsKit
@testable import AtoCore

final class SensorsReducedReadTests: XCTestCase {
    /// A Mac-like key set: ten P-core keys, two E-core keys, one GPU key, one SSD key.
    private let raw: [(key: String, value: Double)] = [
        ("Tp01", 80), ("Tp02", 60), ("Tp03", 58), ("Tp04", 56), ("Tp05", 55),
        ("Tp06", 54), ("Tp07", 53), ("Tp08", 52), ("Tp09", 51), ("Tp0A", 50),
        ("Te01", 45), ("Te02", 47),
        ("Tg0a", 50),
        ("TH0a", 38),
        ("Ts0P", 31)
    ]

    func testRepresentativesAreTheHottestKeyPlusAPartnerAndAtMostTwoPerGroup() {
        let reps = SensorsClient.representativeKeys(from: raw)
        XCTAssertEqual(Set(reps.keys), ["cpu.p", "cpu.e", "gpu", "ssd", "palm"])
        XCTAssertTrue(reps.values.allSatisfy { $0.count <= 2 && !$0.isEmpty })
        XCTAssertEqual(reps["cpu.p"]?.first, "Tp01", "the hottest key comes first so the maximum survives")
        XCTAssertEqual(reps["cpu.e"]?.first, "Te02")
        XCTAssertEqual(reps["gpu"], ["Tg0a"])
    }

    func testReducedReadKeepsTheGroupIDsAndTheHottestValue() {
        let full = SensorsClient.groupReadings(from: raw)
        let reps = Set(SensorsClient.representativeKeys(from: raw).values.joined())
        let reduced = SensorsClient.groupReadings(from: raw.filter { reps.contains($0.key) })

        XCTAssertEqual(reduced.map(\.id), full.map(\.id))
        XCTAssertTrue(reduced.contains { $0.id == SensorsSample.hottestSensorID })
        XCTAssertEqual(
            reduced.first { $0.id == SensorsSample.hottestSensorID }?.value,
            full.first { $0.id == SensorsSample.hottestSensorID }?.value
        )
        // Single-key groups are exact.
        XCTAssertEqual(reduced.first { $0.id == "group.ssd" }?.value, 38)
    }

    func testPowerValuesKeepZeroAndNegativeOnlyForTheAdapterAndBatteryKeys() {
        XCTAssertTrue(SensorsClient.keepsPowerValue(0.0, forKey: "PDTR"), "0 W in is real while the adapter is cut")
        XCTAssertTrue(SensorsClient.keepsPowerValue(-3.0, forKey: "PPBR"), "negative while the battery discharges")
        XCTAssertTrue(SensorsClient.keepsPowerValue(0.0, forKey: "PPBR"))
        XCTAssertFalse(SensorsClient.keepsPowerValue(.nan, forKey: "PDTR"))
        XCTAssertFalse(SensorsClient.keepsPowerValue(.infinity, forKey: "PPBR"))
        for key in ["PSTR", "PCPC", "PC0R", "VD0R", "ID0R"] {
            XCTAssertFalse(SensorsClient.keepsPowerValue(0.0, forKey: key), key)
            XCTAssertFalse(SensorsClient.keepsPowerValue(-1.0, forKey: key), key)
            XCTAssertTrue(SensorsClient.keepsPowerValue(0.1, forKey: key), key)
        }
    }

    func testAReducedReadMissingAChosenKeyIsIncompleteAndTheFullReadIsExact() {
        let reps = SensorsClient.representativeKeys(from: raw)
        let chosen = Set(reps.values.joined())
        let complete = raw.filter { chosen.contains($0.key) }
        XCTAssertTrue(SensorsClient.reducedReadIsComplete(complete, representatives: reps))

        // The hottest P-core key fails to read: the reduced values would be wrong, so it is incomplete.
        let missingHot = complete.filter { $0.key != "Tp01" }
        XCTAssertFalse(SensorsClient.reducedReadIsComplete(missingHot, representatives: reps))
        let skewed = SensorsClient.groupReadings(from: missingHot, offsets: ["cpu.p": -3])
        let exact = SensorsClient.groupReadings(from: raw)
        XCTAssertNotEqual(
            skewed.first { $0.id == "group.hottest" }?.value, exact.first { $0.id == "group.hottest" }?.value,
            "without the full read the hottest value would read low"
        )

        // The partner fails instead.
        let partner = try! XCTUnwrap(reps["cpu.p"]?.last)
        XCTAssertFalse(SensorsClient.reducedReadIsComplete(complete.filter { $0.key != partner }, representatives: reps))
        XCTAssertTrue(SensorsClient.reducedReadIsComplete([], representatives: [:]))
    }

    func testAverageOffsetCorrectsTheSkewOfTwoKeys() {
        let full = SensorsClient.groupReadings(from: raw).first { $0.id == "group.cpu.p" }!.value
        let reps = SensorsClient.representativeKeys(from: raw)["cpu.p"]!
        let pair = raw.filter { reps.contains($0.key) }
        let pairAverage = SensorsClient.groupReadings(from: pair).first { $0.id == "group.cpu.p" }!.value
        XCTAssertNotEqual(pairAverage, full, "two keys of a skewed group do not average to the group")

        let corrected = SensorsClient.groupReadings(from: pair, offsets: ["cpu.p": full - pairAverage])
            .first { $0.id == "group.cpu.p" }!.value
        XCTAssertEqual(corrected, full, accuracy: 1e-9)
    }

    func testTheMenubarAndHistoryReadersFindTheirValuesInAReducedSample() {
        let reps = Set(SensorsClient.representativeKeys(from: raw).values.joined())
        let sample = SensorsSample(sensors: SensorsClient.groupReadings(from: raw.filter { reps.contains($0.key) }))
        for source in [MenubarTemperatureSource.cpuAverage, .hottest, .gpu, .ssd] {
            XCTAssertNotNil(MenubarReadout.temperature(sample, source: source), "\(source)")
        }
        XCTAssertEqual(sample.maxTemperatureCelsius, 80)
        XCTAssertNotNil(sample.cpuTemperatureCelsius)
    }
}

final class SensorsSampleCountTests: XCTestCase {
    func testReducedReadListsNoPerKeyRowsButKnowsTheKeyCount() throws {
        let client = SensorsClient()
        let reduced = client.sample(detailed: false)
        try XCTSkipIf(client.temperatureSensorCount == 0, "this machine has no readable SMC temperature keys")
        XCTAssertTrue(reduced.sensors.allSatisfy { $0.isSimple || $0.kind != .temperature }, "a reduced sample lists no per-key rows")
        XCTAssertGreaterThan(client.temperatureSensorCount, 2)
    }

    func testSampleEncodedWithoutTheCountStillDecodes() throws {
        var old = SensorsSample()
        old.temperatureSensorCount = 12
        let data = try JSONEncoder().encode(old)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "temperatureSensorCount")
        let stripped = try JSONSerialization.data(withJSONObject: json)
        XCTAssertNil(try JSONDecoder().decode(SensorsSample.self, from: stripped).temperatureSensorCount)
        XCTAssertEqual(try JSONDecoder().decode(SensorsSample.self, from: data).temperatureSensorCount, 12)
    }
}
