import Foundation
import XCTest

/// A `UserDefaults` suite that exists for one test and leaves nothing behind.
///
/// A suite with a plain name lives in `~/Library/Preferences`, and stays there as an empty property list after
/// `removePersistentDomain(forName:)`: cfprefsd writes it again after the process has ended, also after the
/// file was deleted. Every run of the tests then added domains to `defaults domains`. A suite named by an
/// absolute path keeps its property list at that path instead, so it goes with its folder. Use this for any
/// test that needs a suite of its own, and not `UserDefaults(suiteName:)` with a made-up name.
enum ThrowawayDefaults {
    /// A fresh, empty suite for `purpose` in a folder of its own. Remove it with `remove`.
    static func make(_ purpose: String) -> (defaults: UserDefaults, suite: String, folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("atobar-tests-defaults-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = folder.appendingPathComponent("atobar.tests.\(purpose)").path
        return (UserDefaults(suiteName: suite)!, suite, folder)
    }

    /// Empties the suite and removes its folder.
    static func remove(suite: String, folder: URL) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}

extension XCTestCase {
    /// A suite for this test, removed when the test ends.
    func throwawayDefaults(_ purpose: String) -> UserDefaults {
        let (defaults, suite, folder) = ThrowawayDefaults.make(purpose)
        addTeardownBlock { ThrowawayDefaults.remove(suite: suite, folder: folder) }
        return defaults
    }
}
