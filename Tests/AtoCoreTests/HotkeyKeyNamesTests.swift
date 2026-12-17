import XCTest
@testable import RulesKit

final class HotkeyKeyNamesTests: XCTestCase {
    func testLettersAndDigits() {
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 0), "A")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 40), "K")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 6), "Z")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 29), "0")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 18), "1")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 25), "9")
    }

    func testFunctionKeys() {
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 122), "F1")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 111), "F12")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 90), "F20")
    }

    func testArrowsAndSpecialKeys() {
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 123), "←")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 124), "→")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 125), "↓")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 126), "↑")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 49), "Space")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 36), "↩")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 48), "⇥")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 51), "⌫")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 53), "⎋")
    }

    func testUnknownCodeFallsBack() {
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 200), "Key 200")
        XCTAssertEqual(HotkeyKeyNames.name(forKeyCode: 10), "Key 10")
    }

    func testEveryNamedCodeIsDistinct() {
        let names = (0...127).map { HotkeyKeyNames.name(forKeyCode: UInt32($0)) }.filter { !$0.hasPrefix("Key ") }
        XCTAssertEqual(names.count, Set(names).count)
    }

    func testShortcutShowsCommandOptionAndKey() {
        XCTAssertEqual(HotkeyKeyNames.shortcut(forKeyCode: 40), "⌘⌥K")
        XCTAssertEqual(HotkeyKeyNames.shortcut(forKeyCode: 49), "⌘⌥Space")
    }
}
