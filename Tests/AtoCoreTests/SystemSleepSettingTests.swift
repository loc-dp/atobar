import AtoFanControlKit
@testable import SMCKit
import XCTest

final class SystemSleepSettingTests: XCTestCase {
    func testTellsOnOffAndMissingKeyFromAFailedRead() {
        XCTAssertEqual(SystemSleepSetting.isDisabled(in: ["SleepDisabled": true]), true)
        XCTAssertEqual(SystemSleepSetting.isDisabled(in: ["SleepDisabled": false]), false)
        XCTAssertEqual(SystemSleepSetting.isDisabled(in: ["Other": 1]), false, "macOS leaves the key out until it is first set")
        XCTAssertNil(SystemSleepSetting.isDisabled(in: nil))
    }

    /// Reading needs no root, and the helper must see the same value the app does.
    func testReadsThisMacLikeTheHelperDoes() throws {
        let value = try XCTUnwrap(SystemSleepSetting.isDisabled())
        XCTAssertEqual(SleepSetting.system.isSleepDisabled, value)
    }
}
