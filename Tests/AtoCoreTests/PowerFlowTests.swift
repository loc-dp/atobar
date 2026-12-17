import XCTest
@testable import AtoCore

final class PowerFlowTests: XCTestCase {
    private func sensors(_ values: [String: Double]) -> SensorsSample {
        SensorsSample(sensors: values.map { SensorReading(id: $0.key, label: $0.key, kind: .power, value: $0.value) })
    }

    private func make(
        _ values: [String: Double],
        batteryWatts: Double? = nil,
        paused: Bool = false,
        gpu: Double? = nil,
        energy: EnergyRails = EnergyRails()
    ) -> PowerFlow? {
        var battery = BatterySample()
        battery.batteryWatts = batteryWatts
        battery.adapterPausedByAtoBar = paused
        return PowerFlow.make(battery: battery, sensors: sensors(values), gpuWatts: gpu, energy: energy)
    }

    func testNilWhenNoPowerKeys() {
        XCTAssertNil(make([:]))
        XCTAssertNil(make(["PCPC": 4.0, "group.cpu.p": 50], batteryWatts: -3))
    }

    func testAdapterZeroWhilePausedIsShownAsZero() throws {
        let flow = try XCTUnwrap(make(["PDTR": 0.0, "PSTR": 9.0, "PPBR": 9.0], batteryWatts: -9, paused: true))
        XCTAssertEqual(flow.adapterWatts, 0)
        XCTAssertTrue(flow.isAdapterPaused)
    }

    func testMissingAdapterKeyIsNil() throws {
        let flow = try XCTUnwrap(make(["PSTR": 11.6]))
        XCTAssertNil(flow.adapterWatts)
        XCTAssertEqual(flow.systemWatts, 11.6)
        XCTAssertNil(flow.batteryWatts)
        XCTAssertFalse(flow.isAdapterPaused)
    }

    func testBatteryDirectionFromRegistry() throws {
        XCTAssertEqual(try XCTUnwrap(make(["PPBR": 8.0], batteryWatts: -7.9)).batteryWatts, -8.0)
        XCTAssertEqual(try XCTUnwrap(make(["PPBR": 5.0], batteryWatts: 4.9)).batteryWatts, 5.0)
        // A negative PPBR is a magnitude too: the registry gives the direction.
        XCTAssertEqual(try XCTUnwrap(make(["PPBR": -3.0], batteryWatts: 2.9)).batteryWatts, 3.0)
        // The key is there but the direction is not: no guess.
        XCTAssertNil(try XCTUnwrap(make(["PPBR": 5.0], batteryWatts: nil)).batteryWatts)
    }

    /// A registry that reads nothing while the key reads watts has no direction to give, and a guess at zero would
    /// draw an arrow the hardware did not show.
    func testBatteryDirectionIsUnknownWhenTheRegistryRestsAndTheKeyMoves() throws {
        for direction in [0.0, -0.0, 0.04, -0.04] {
            XCTAssertNil(try XCTUnwrap(make(["PPBR": 3.0], batteryWatts: direction)).batteryWatts, "\(direction)")
        }
        // Both rest, or the key only just moves: idle, with a direction that is no guess.
        XCTAssertEqual(try XCTUnwrap(make(["PPBR": 0.08], batteryWatts: 0.01)).batteryWatts, 0.08)
        XCTAssertEqual(try XCTUnwrap(make(["PPBR": 0.0], batteryWatts: 0.04)).batteryWatts, 0)
        // From 0.05 W the registry's sign is taken.
        XCTAssertEqual(try XCTUnwrap(make(["PPBR": 3.0], batteryWatts: -0.05)).batteryWatts, -3.0)
    }

    func testBatteryFromRegistryWhenThereIsNoPPBR() throws {
        XCTAssertEqual(try XCTUnwrap(make(["PSTR": 6.0], batteryWatts: -6.2)).batteryWatts, -6.2)
        XCTAssertEqual(try XCTUnwrap(make(["PSTR": 6.0], batteryWatts: 1.5)).batteryWatts, 1.5)
    }

    func testIdleBatteryIsPlainZero() throws {
        let watts = try XCTUnwrap(XCTUnwrap(make(["PPBR": 0.0], batteryWatts: 0)).batteryWatts)
        XCTAssertEqual(watts, 0)
        XCTAssertEqual(watts.sign, .plus, "never -0.0")
    }

    func testRailsOnlyAfterLatch() throws {
        let none = try XCTUnwrap(make(["PSTR": 5.0]))
        XCTAssertEqual(none.rails, [])

        let some = try XCTUnwrap(make(
            ["PSTR": 5.0], gpu: 0.4,
            energy: EnergyRails(cpu: 1.2, neuralEngine: nil, memory: 0.3)
        ))
        XCTAssertEqual(some.rails.map(\.kind), [.gpu, .cpu, .memory])
        XCTAssertEqual(some.rails.map(\.watts), [0.4, 1.2, 0.3])

        let all = try XCTUnwrap(make(
            ["PSTR": 5.0], gpu: 0,
            energy: EnergyRails(cpu: 2, neuralEngine: 0, memory: 1)
        ))
        XCTAssertEqual(all.rails.map(\.kind), [.gpu, .cpu, .neuralEngine, .memory])
    }

    func testSignedRegistryWatts() {
        XCTAssertEqual(BatteryRegistry.signedWatts(voltageMv: 12_000, amperageMa: -1_500), -18.0, accuracy: 1e-9)
        XCTAssertEqual(BatteryRegistry.signedWatts(voltageMv: 12_000, amperageMa: 500), 6.0, accuracy: 1e-9)
        XCTAssertEqual(BatteryRegistry.watts(voltageMv: 12_000, amperageMa: -1_500), 18.0, accuracy: 1e-9)
    }

    func testBatterySampleDefaultsAndOldSamples() throws {
        XCTAssertNil(BatterySample().batteryWatts)
        XCTAssertNil(BatterySample().chargeLimit)
        var sample = BatterySample()
        sample.batteryWatts = -4.5
        sample.chargeLimit = 80
        let back = try JSONDecoder().decode(BatterySample.self, from: JSONEncoder().encode(sample))
        XCTAssertEqual(back, sample)
        // A sample stored before the two fields existed has neither.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any])
        json.removeValue(forKey: "batteryWatts")
        json.removeValue(forKey: "chargeLimit")
        let old = try JSONDecoder().decode(BatterySample.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.batteryWatts)
        XCTAssertNil(old.chargeLimit)
    }
}
