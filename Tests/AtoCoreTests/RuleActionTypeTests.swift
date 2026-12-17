import XCTest
@testable import SettingsKit

final class RuleActionTypeTests: XCTestCase {
    func testDecodedAlertRuleMapsToTheBannerAction() throws {
        let json = """
        {"id": "\(UUID().uuidString)", "name": "Old", "enabled": true, "metric": "cpuUsage", "op": "above", "action": "alert"}
        """
        let rule = try JSONDecoder().decode(RuleDefinition.self, from: Data(json.utf8))
        XCTAssertEqual(rule.action, .alert) // Stored as written, so a config round-trips.
        XCTAssertEqual(rule.action.canonical, RuleActionType.banner.canonical)
        XCTAssertEqual(rule.action.canonical, .banner)
    }

    func testOtherActionsAreUnchanged() {
        for action in RuleActionType.allCases where action != .alert {
            XCTAssertEqual(action.canonical, action)
        }
    }

    func testPickerOffersOneNotificationChoice() {
        XCTAssertFalse(RuleActionType.pickerCases.contains(.alert))
        XCTAssertTrue(RuleActionType.pickerCases.contains(.banner))
        // Every case the picker shows is a value it can select back.
        XCTAssertEqual(Set(RuleActionType.pickerCases), Set(RuleActionType.allCases.map(\.canonical)))
    }
}
