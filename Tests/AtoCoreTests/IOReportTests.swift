import Foundation
import XCTest
@testable import RulesKit
@testable import SettingsKit
@testable import AtoCore

final class IOReportTests: XCTestCase {
    // MARK: - Pure math

    private func pairs(_ values: [(UInt32, UInt32)]) -> Data {
        var data = Data()
        for (freq, volt) in values {
            withUnsafeBytes(of: freq.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: volt.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    func testDVFSTableKHzAndHz() {
        XCTAssertEqual(IOReportMath.dvfsTable(pairs([(744_000, 900), (2_748_000, 1000)])), [744, 2748])
        XCTAssertEqual(IOReportMath.dvfsTable(pairs([(744_000_000, 900)])), [744])
        // Real M3 tables are Hz above 1 GHz; the leading GPU 0 stays 0.
        XCTAssertEqual(IOReportMath.dvfsTable(pairs([(0, 0), (4_056_000_000, 1100)])), [0, 4056])
        // A trailing partial pair is ignored.
        XCTAssertEqual(IOReportMath.dvfsTable(pairs([(744_000, 900)]) + Data([1, 2, 3])), [744])
    }

    func testEffectiveMHzSkipsIdle() throws {
        let result = try XCTUnwrap(IOReportMath.effectiveMHz(
            states: [(name: "IDLE", residency: 500), (name: "V0", residency: 100), (name: "V1", residency: 300)],
            table: [1000, 2000]
        ))
        XCTAssertEqual(result.mhz, 1750, accuracy: 1e-9)
        XCTAssertEqual(result.active, 400)
    }

    func testEffectiveMHzAllIdleIsNil() {
        XCTAssertNil(IOReportMath.effectiveMHz(
            states: [(name: "IDLE", residency: 500), (name: "DOWN", residency: 10), (name: "OFF", residency: 3),
                     (name: "V0", residency: 0)],
            table: [1000, 2000]
        ))
        XCTAssertNil(IOReportMath.effectiveMHz(states: [(name: "V0", residency: 100)], table: []))
    }

    func testClusterMHzWeighted() throws {
        XCTAssertEqual(try XCTUnwrap(IOReportMath.clusterMHz([(mhz: 1000, active: 100), (mhz: 3000, active: 300)])),
                       2500, accuracy: 1e-9)
        XCTAssertNil(IOReportMath.clusterMHz([]))
        XCTAssertNil(IOReportMath.clusterMHz([(mhz: 1000, active: 0)]))
    }

    func testEnergyRailNames() {
        XCTAssertEqual(IOReportEnergyChannels.rail(for: "CPU Energy"), .cpu)
        XCTAssertEqual(IOReportEnergyChannels.rail(for: "ANE"), .neuralEngine)
        XCTAssertEqual(IOReportEnergyChannels.rail(for: "DRAM"), .memory)
        // Several channels of one rail, on chips that split it per instance.
        XCTAssertEqual(IOReportEnergyChannels.rail(for: "ANE0"), .neuralEngine)
        XCTAssertEqual(IOReportEnergyChannels.rail(for: "DRAM1"), .memory)
        // The GPU has its own path; the per-core and other channels are not rails.
        XCTAssertNil(IOReportEnergyChannels.rail(for: "GPU Energy"))
        for name in ["PCPU", "ECPU0", "GPU", "GPU SRAM", "DCS", "AMCC", "ANE_SRAM", "DRAMX", "apciec0 Energy", ""] {
            XCTAssertNil(IOReportEnergyChannels.rail(for: name), name)
        }
    }

    func testEnergyRailsKeepSeparateLatches() {
        var latch = EnergyRailLatches()
        XCTAssertEqual(latch.pass(EnergyRails(cpu: 0, neuralEngine: 0, memory: 0.4)), EnergyRails(cpu: nil, neuralEngine: nil, memory: 0.4))
        XCTAssertEqual(latch.pass(EnergyRails(cpu: 1.5, neuralEngine: 0, memory: 0)), EnergyRails(cpu: 1.5, neuralEngine: nil, memory: 0))
        XCTAssertEqual(latch.pass(EnergyRails(cpu: 0, neuralEngine: 0.1, memory: 0)), EnergyRails(cpu: 0, neuralEngine: 0.1, memory: 0))
    }

    func testWattsUnits() throws {
        XCTAssertEqual(try XCTUnwrap(IOReportMath.watts(energy: 2_000_000_000, unit: "nJ", seconds: 1)), 2.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(IOReportMath.watts(energy: 500, unit: "mJ", seconds: 0.5)), 1.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(IOReportMath.watts(energy: 3_000_000, unit: "uJ", seconds: 1)), 3.0, accuracy: 1e-9)
        XCTAssertNil(IOReportMath.watts(energy: 500, unit: "J", seconds: 1))
        XCTAssertNil(IOReportMath.watts(energy: 500, unit: "mJ", seconds: 0))
    }

    func testEnergyLatch() {
        var latch = EnergyLatch()
        XCTAssertNil(latch.pass(0))
        XCTAssertNil(latch.pass(0))
        XCTAssertEqual(latch.pass(0.02), 0.02)
        XCTAssertEqual(latch.pass(0), 0)
        XCTAssertNil(latch.pass(nil))
    }

    // MARK: - GPU power rule

    private func gpuPowerMatches(_ watts: Double?) -> Bool {
        var snap = TelemetrySnapshot()
        snap.gpu.powerWatts = watts
        let rule = RuleDefinition(name: "gpu", metric: .gpuPowerWatts, op: .above, threshold: 0.3, durationSeconds: 0, cooldownSeconds: 0)
        return !RuleEvaluator().evaluate(rules: [rule], snapshot: snap, now: Date(timeIntervalSince1970: 1000)).isEmpty
    }

    func testGPUPowerMetric() {
        XCTAssertEqual(RuleMetric.gpuPowerWatts.sourceModule, .gpu)
        let rule = RuleDefinition(name: "gpu", metric: .gpuPowerWatts, op: .above, threshold: 0.3)
        XCTAssertTrue(RuleCoordinator.extras(for: [rule]).contains(.ioReport))
        XCTAssertTrue(gpuPowerMatches(0.5))
        XCTAssertFalse(gpuPowerMatches(0.2))
        XCTAssertFalse(gpuPowerMatches(nil))
    }

    // MARK: - Hardware (opt-in)

    func testRealSamplerPrimesThenReads() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let sampler = IOReportSampler()
        XCTAssertNil(sampler.sample())
        Thread.sleep(forTimeInterval: 1)
        let reading = try XCTUnwrap(sampler.sample())
        print("IOReport reading: E=\(reading.eClusterMHz.map { "\(Int($0))" } ?? "-") MHz "
            + "P=\(reading.pClusterMHz.map { "\(Int($0))" } ?? "-") MHz "
            + "GPU=\(reading.gpuMHz.map { "\(Int($0))" } ?? "-") MHz "
            + "GPU power=\(reading.gpuWatts.map { String(format: "%.3f", $0) } ?? "-") W")
        XCTAssertTrue(reading.pClusterMHz != nil || reading.eClusterMHz != nil)
        sampler.reset()
        XCTAssertNil(sampler.sample())
    }

    /// Regression guard, not a budget. On an M3 Pro a sample measured 3.2 to 4.0 ms, almost all
    /// inside `IOReportCreateSamples` waking idle cores, which is over the 2 ms per-tick budget. For that
    /// reason the coordinator samples IOReport only every second tick while it is needed.
    func testRealSamplerCostIsBounded() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let sampler = IOReportSampler()
        XCTAssertNil(sampler.sample())
        var total = 0.0
        let count = 20
        for _ in 0..<count {
            Thread.sleep(forTimeInterval: 0.05)
            let start = DispatchTime.now().uptimeNanoseconds
            _ = sampler.sample()
            total += Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        let mean = total / Double(count)
        print(String(format: "IOReport mean sample cost: %.3f ms over %d samples", mean, count))
        XCTAssertLessThan(mean, 6.0)
    }

    /// Five samples spaced about 2 s apart, the cadence the coordinator uses (every second 1 s tick).
    func testRealSamplerCostAtTwoSecondSpacing() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let sampler = IOReportSampler()
        XCTAssertNil(sampler.sample())
        var costs: [Double] = []
        for _ in 0..<5 {
            Thread.sleep(forTimeInterval: 2)
            let start = DispatchTime.now().uptimeNanoseconds
            _ = sampler.sample()
            costs.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let mean = costs.reduce(0, +) / Double(costs.count)
        print(String(format: "IOReport mean sample cost at 2 s spacing: %.3f ms over %d samples (%@)",
                     mean, costs.count, costs.map { String(format: "%.2f", $0) }.joined(separator: ", ")))
        XCTAssertLessThan(mean, 6.0)
    }
}
