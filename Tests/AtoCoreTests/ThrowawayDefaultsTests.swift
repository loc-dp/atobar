import XCTest

final class ThrowawayDefaultsTests: XCTestCase {
    func testASuiteStoresValuesAndLeavesNothingBehindOnceRemoved() {
        let (defaults, suite, folder) = ThrowawayDefaults.make("helper")
        defaults.set("value", forKey: "key")
        XCTAssertEqual(defaults.string(forKey: "key"), "value")
        defaults.synchronize()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))

        // Not in the user's preferences, where it would be listed by `defaults domains` for good.
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let name = URL(fileURLWithPath: suite).lastPathComponent
        let listed = (try? FileManager.default.contentsOfDirectory(atPath: library.appendingPathComponent("Preferences").path)) ?? []
        XCTAssertFalse(listed.contains { $0.hasPrefix(name) })

        ThrowawayDefaults.remove(suite: suite, folder: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testTwoSuitesDoNotShareValues() {
        let one = throwawayDefaults("one")
        let two = throwawayDefaults("one")
        one.set(1, forKey: "key")
        XCTAssertNil(two.object(forKey: "key"))
    }
}
