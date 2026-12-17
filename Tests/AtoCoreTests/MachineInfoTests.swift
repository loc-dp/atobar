import XCTest
import SettingsKit

final class MachineInfoTests: XCTestCase {
    override func tearDown() {
        MachineInfo.override = nil
    }

    func testOverrideWins() {
        let demo = MachineInfo(modelName: "MacBook Pro", chipName: "Apple M3 Pro", macOSVersion: "15.2")
        MachineInfo.override = demo
        XCTAssertEqual(MachineInfo.effective, demo)

        MachineInfo.override = nil
        XCTAssertEqual(MachineInfo.effective, MachineInfo.current)
    }

    func testCurrentIsPopulated() {
        let info = MachineInfo.current
        XCTAssertFalse(info.modelName.isEmpty)
        XCTAssertFalse(info.chipName.isEmpty)
        XCTAssertFalse(info.macOSVersion.isEmpty)
    }
}
