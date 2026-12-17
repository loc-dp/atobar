@testable import MenuUI
import XCTest

/// The window itself is not built here: what a request asks for and which window can honour it is.
final class PreferencesNavigationTests: XCTestCase {
    func testARequestNamesTheBatteryPane() {
        let navigation = PreferencesNavigation()
        XCTAssertNil(navigation.request)
        navigation.show("battery")
        XCTAssertEqual(PreferencesPane.requested(navigation.request, hasBattery: true), .battery)
    }

    func testAskingAgainIsHeardAgain() {
        let navigation = PreferencesNavigation()
        navigation.show("battery")
        let first = navigation.request
        navigation.show("battery")
        XCTAssertNotEqual(navigation.request, first, "the same pane asked for after the user left it")
    }

    func testAWindowWithoutABatteryHasNoBatteryPane() {
        let navigation = PreferencesNavigation()
        navigation.show("battery")
        XCTAssertNil(PreferencesPane.requested(navigation.request, hasBattery: false))
        XCTAssertFalse(PreferencesPane.available(hasBattery: false).contains(.battery))
        XCTAssertTrue(PreferencesPane.available(hasBattery: true).contains(.battery))
    }

    func testAnUnknownPaneAsksForNothing() {
        let navigation = PreferencesNavigation()
        navigation.show("nowhere")
        XCTAssertNil(PreferencesPane.requested(navigation.request, hasBattery: true))
        XCTAssertNil(PreferencesPane.requested(nil, hasBattery: true))
    }
}
