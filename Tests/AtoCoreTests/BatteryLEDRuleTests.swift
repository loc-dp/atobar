import XCTest
import SettingsKit
import SMCKit
@testable import RulesKit

final class BatteryLEDRuleTests: XCTestCase {
    private func wanted(
        _ mode: BatteryLEDMode, plugged: Bool = true, charging: Bool = false, cut: Bool = false
    ) -> MagSafeLED {
        BatteryLEDRule.wanted(mode, isPluggedIn: plugged, isCharging: charging, isAdapterCut: cut)
    }

    func testManualModesAreOneColourWhateverTheBatteryDoes() {
        let manual: [(BatteryLEDMode, MagSafeLED)] = [(.system, .system), (.off, .off), (.green, .green), (.amber, .amber)]
        for (mode, light) in manual {
            for plugged in [true, false] {
                for charging in [true, false] {
                    for cut in [true, false] {
                        XCTAssertEqual(wanted(mode, plugged: plugged, charging: charging, cut: cut), light)
                    }
                }
            }
        }
    }

    func testAutomaticIsAmberWhileChargingAndGreenWhileHolding() {
        XCTAssertEqual(wanted(.automatic, charging: true), .amber)
        XCTAssertEqual(wanted(.automatic, charging: false), .green)
    }

    func testAutomaticIsOffWhileTheAdapterIsCut() {
        XCTAssertEqual(wanted(.automatic, cut: true), .off)
        XCTAssertEqual(wanted(.automatic, charging: true, cut: true), .off)
    }

    func testAutomaticLeavesTheLightToTheSystemWhenUnplugged() {
        XCTAssertEqual(wanted(.automatic, plugged: false), .system)
        XCTAssertEqual(wanted(.automatic, plugged: false, charging: true), .system)
        XCTAssertEqual(wanted(.automatic, plugged: false, cut: true), .system)
    }
}
