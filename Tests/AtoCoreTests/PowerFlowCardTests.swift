import XCTest
import AtoCore
@testable import MenuUI

final class PowerFlowCardTests: XCTestCase {
    private func rows(
        adapter: Double? = nil, battery: Double? = nil, paused: Bool = false, rails: [PowerFlow.Rail] = []
    ) -> [PowerFlowLogic.Row] {
        PowerFlowLogic.rows(PowerFlow(adapterWatts: adapter, systemWatts: 11.6, batteryWatts: battery, isAdapterPaused: paused, rails: rails))
    }

    private func pairs(_ rows: [PowerFlowLogic.Row]) -> [String] {
        rows.map { "\($0.title)=\($0.value ?? "nil")" }
    }

    func testPluggedInAndCharging() {
        XCTAssertEqual(
            pairs(rows(adapter: 30.2, battery: 18.4)),
            ["Adapter → System=30.2 W", "System → Battery=18.4 W"]
        )
    }

    func testDischargingShowsTheSizeOfTheFlow() {
        XCTAssertEqual(pairs(rows(adapter: 0, battery: -9.4)), ["Adapter → System=0.0 W", "Battery → System=9.4 W"])
    }

    func testMissingAdapterKeyHasNoNumber() {
        XCTAssertEqual(pairs(rows(adapter: nil, battery: -9.4)), ["Adapter → System=nil", "Battery → System=9.4 W"])
    }

    func testAdapterPausedByAtoBarSaysSo() {
        XCTAssertEqual(
            pairs(rows(adapter: 0, battery: -9.4, paused: true)),
            ["Adapter (paused by AtoBar)=0.0 W", "Battery → System=9.4 W"]
        )
    }

    func testIdleBattery() {
        XCTAssertEqual(pairs(rows(adapter: 12, battery: 0.04)), ["Adapter → System=12.0 W", "Battery idle=0.0 W"])
        XCTAssertEqual(pairs(rows(adapter: 12, battery: -0.04)).last, "Battery idle=0.0 W")
        XCTAssertEqual(pairs(rows(adapter: 12, battery: 0.06)).last, "System → Battery=0.1 W")
    }

    func testUnknownBatteryDirectionHasNoNumber() {
        XCTAssertEqual(pairs(rows(adapter: 12, battery: nil)), ["Adapter → System=12.0 W", "Battery=nil"])
    }

    func testRailsFollowInOrder() {
        let rails = [
            PowerFlow.Rail(kind: .gpu, watts: 1.8), PowerFlow.Rail(kind: .cpu, watts: 3.26),
            PowerFlow.Rail(kind: .neuralEngine, watts: 0.4), PowerFlow.Rail(kind: .memory, watts: 0.9)
        ]
        XCTAssertEqual(
            pairs(rows(adapter: 0, battery: -5, rails: rails)).dropFirst(2).map { $0 },
            ["GPU=1.8 W", "CPU=3.3 W", "Neural Engine=0.4 W", "Memory=0.9 W"]
        )
    }

    func testOnlyRailsThatReadAppear() {
        let gpuOnly = rows(adapter: 0, battery: -5, rails: [PowerFlow.Rail(kind: .gpu, watts: 1.8)])
        XCTAssertEqual(pairs(gpuOnly).dropFirst(2).map { $0 }, ["GPU=1.8 W"])
        XCTAssertEqual(rows(adapter: 0, battery: -5).count, 2)
    }
}
