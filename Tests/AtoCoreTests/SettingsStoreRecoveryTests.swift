import XCTest
@testable import SettingsKit

/// A file manager whose move and copy always fail, as on a read-only folder or a full disk.
private final class FailingBackupFileManager: FileManager {
    struct Failure: Error {}
    override func moveItem(at srcURL: URL, to dstURL: URL) throws { throw Failure() }
    override func copyItem(at srcURL: URL, to dstURL: URL) throws { throw Failure() }
}

final class SettingsStoreRecoveryTests: XCTestCase {
    private var folder: URL!
    private var configURL: URL { folder.appendingPathComponent("config.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("atobar-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// 2026-12-09 15:30:45 in the local time zone, which is what backup names use.
    private var fixedNow: Date {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 12; parts.day = 9
        parts.hour = 15; parts.minute = 30; parts.second = 45
        return Calendar(identifier: .gregorian).date(from: parts)!
    }

    /// Default rules and world clocks carry random ids, so those compare by name.
    private func assertDefaults(_ settings: AppSettings, file: StaticString = #filePath, line: UInt = #line) {
        let defaults = AppSettings()
        XCTAssertEqual(settings.theme, defaults.theme, file: file, line: line)
        XCTAssertEqual(settings.units, defaults.units, file: file, line: line)
        XCTAssertEqual(settings.modules, defaults.modules, file: file, line: line)
        XCTAssertEqual(settings.weatherLocation, defaults.weatherLocation, file: file, line: line)
        XCTAssertEqual(settings.worldClocks.map(\.name), defaults.worldClocks.map(\.name), file: file, line: line)
        XCTAssertEqual(settings.rules.map(\.name), defaults.rules.map(\.name), file: file, line: line)
        XCTAssertEqual(settings.hasCompletedSetup, defaults.hasCompletedSetup, file: file, line: line)
        XCTAssertEqual(settings.sampleIntervalSeconds, defaults.sampleIntervalSeconds, file: file, line: line)
        XCTAssertEqual(settings.openAtLogin, defaults.openAtLogin, file: file, line: line)
    }

    private func files(prefix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(prefix) }
    }

    private func fixtureData() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "config-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    func testInvalidJSONIsMovedAsideNotOverwritten() throws {
        let original = Data("{not json".utf8)
        try original.write(to: configURL)

        let store = SettingsStore(fileURL: configURL, now: fixedNow)

        let backup = folder.appendingPathComponent("config.broken-20261209-153045.json")
        XCTAssertEqual(store.loadOutcome, .unreadable(backup: backup))
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path))
        assertDefaults(store.settings)
        let notice = try XCTUnwrap(store.startupNotice)
        XCTAssertTrue(notice.contains("config.broken-20261209-153045.json"))

        // A later save writes a fresh config and leaves the backup alone.
        store.settings.openAtLogin = true
        store.flush()
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: configURL.path))
    }

    func testRepairCopiesOriginalBeforeSave() throws {
        let fixture = try JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any]
        var object = try XCTUnwrap(fixture)
        object["rules"] = [
            ["id": UUID().uuidString, "name": "Odd", "enabled": true, "metric": "quantumFlux", "op": "above", "action": "banner"]
        ]
        let original = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try original.write(to: configURL)

        let store = SettingsStore(fileURL: configURL, now: fixedNow)

        let backup = folder.appendingPathComponent("config.repaired-20261209-153045.json")
        XCTAssertEqual(store.loadOutcome, .repaired(backup: backup))
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertNil(store.startupNotice)
        // Nothing is rewritten until the first change.
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertTrue(store.settings.rules.isEmpty)

        store.settings.openAtLogin = true
        store.flush()
        let saved = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(saved.contains("quantumFlux"))
        XCTAssertEqual(try Data(contentsOf: backup), original)
    }

    func testMissingKeysLoadWithoutBackup() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object.removeValue(forKey: "theme")
        try JSONSerialization.data(withJSONObject: object).write(to: configURL)

        let store = SettingsStore(fileURL: configURL, now: fixedNow)

        XCTAssertEqual(store.loadOutcome, .loaded)
        XCTAssertNil(store.startupNotice)
        XCTAssertEqual(store.settings.theme, ThemePreferences())
        XCTAssertEqual(try files(prefix: "config."), ["config.json"])
    }

    func testNoFileOutcome() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow)
        XCTAssertEqual(store.loadOutcome, .noFile)
        XCTAssertNil(store.startupNotice)
        assertDefaults(store.settings)
        XCTAssertEqual(try files(prefix: "config."), [])
    }

    func testSecondBrokenFileInTheSameSecondKeepsBothBackups() throws {
        try Data("{one".utf8).write(to: configURL)
        _ = SettingsStore(fileURL: configURL, now: fixedNow)
        try Data("{two".utf8).write(to: configURL)
        _ = SettingsStore(fileURL: configURL, now: fixedNow)
        XCTAssertEqual(try files(prefix: "config.broken-").count, 2)
    }

    func testImportOlderProfileUsesDefaults() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object.removeValue(forKey: "units")
        object.removeValue(forKey: "rules")
        object["openAtLogin"] = true
        let profile = folder.appendingPathComponent("profile.json")
        try JSONSerialization.data(withJSONObject: object).write(to: profile)

        XCTAssertNoThrow(try store.importProfile(from: profile))
        XCTAssertEqual(store.settings.units, UnitPreferences())
        XCTAssertEqual(store.settings.rules.map(\.name), AppSettings.defaultRules().map(\.name))
        XCTAssertTrue(store.settings.openAtLogin)
    }

    func testFailedBackupOfUnreadableFileNeverClaimsOneAndKeepsOriginal() throws {
        let original = Data("{not json".utf8)
        try original.write(to: configURL)

        let store = SettingsStore(fileURL: configURL, now: fixedNow, fileManager: FailingBackupFileManager())

        XCTAssertEqual(store.loadOutcome, .backupFailed)
        let notice = try XCTUnwrap(store.startupNotice)
        XCTAssertFalse(notice.contains("kept as"))
        store.settings.openAtLogin = true
        store.flush()
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertEqual(try files(prefix: "config."), ["config.json"])
    }

    func testFailedBackupOfRepairedFileNeverClaimsOneAndKeepsOriginal() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object["rules"] = [
            ["id": UUID().uuidString, "name": "Odd", "enabled": true, "metric": "quantumFlux", "op": "above", "action": "banner"]
        ]
        let original = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try original.write(to: configURL)

        let store = SettingsStore(fileURL: configURL, now: fixedNow, fileManager: FailingBackupFileManager())

        XCTAssertEqual(store.loadOutcome, .backupFailed)
        XCTAssertNotNil(store.startupNotice)
        store.settings.openAtLogin = true
        store.flush()
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertEqual(try files(prefix: "config."), ["config.json"])
    }

    // MARK: Import validation

    func testImportOfForeignJSONThrowsAndChangesNothing() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow)
        store.settings.openAtLogin = true
        store.settings.hasCompletedSetup = true
        store.flush()
        let before = store.settings
        let configBytes = try Data(contentsOf: configURL)

        let foreign: [String] = [
            #"{"name":"x"}"#, "{}", "[]", #"{"name":"pkg","version":"1.0.0","theme":"dark"}"#, "42"
        ]
        for text in foreign {
            let profile = folder.appendingPathComponent("foreign.json")
            try Data(text.utf8).write(to: profile)
            XCTAssertThrowsError(try store.importProfile(from: profile, now: fixedNow), text) { error in
                XCTAssertEqual(error as? ProfileImportError, .notAProfile)
            }
        }
        XCTAssertEqual(store.settings, before)
        XCTAssertEqual(try Data(contentsOf: configURL), configBytes)
        XCTAssertEqual(try files(prefix: "config.before-import"), [])
        XCTAssertEqual(ProfileImportError.notAProfile.errorDescription, "This file is not an AtoBar profile.")
    }

    func testImportWithInvalidRuleSkipsItReportsRepairedAndBacksUpConfig() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow)
        store.settings.openAtLogin = true
        store.flush()
        let configBytes = try Data(contentsOf: configURL)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureData()) as? [String: Any])
        object["rules"] = [
            ["id": UUID().uuidString, "name": "Odd", "enabled": true, "metric": "quantumFlux", "op": "above", "action": "banner"]
        ]
        let profile = folder.appendingPathComponent("profile.json")
        try JSONSerialization.data(withJSONObject: object).write(to: profile)

        let repaired = try store.importProfile(from: profile, now: fixedNow)

        XCTAssertTrue(repaired)
        XCTAssertTrue(store.settings.rules.isEmpty)
        let backup = folder.appendingPathComponent("config.before-import-20261209-153045.json")
        XCTAssertEqual(try Data(contentsOf: backup), configBytes)
    }

    func testCleanImportReportsNotRepaired() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow)
        let profile = folder.appendingPathComponent("profile.json")
        try fixtureData().write(to: profile)
        XCTAssertFalse(try store.importProfile(from: profile, now: fixedNow))
    }

    func testProfileFileFilterKeepsOnlyProfileFilesInOrder() {
        let urls = [
            URL(fileURLWithPath: "/tmp/a.atobar"), URL(fileURLWithPath: "/tmp/b.json"),
            URL(fileURLWithPath: "/tmp/c.STATBAR"), URL(fileURLWithPath: "/tmp/atobar"),
            URL(string: "https://example.com/d.atobar")!, URL(fileURLWithPath: "/tmp/e.Atobar")
        ]
        XCTAssertEqual(ProfileFile.profiles(in: urls).map(\.lastPathComponent), ["a.atobar", "c.STATBAR", "e.Atobar"])
        XCTAssertTrue(ProfileFile.profiles(in: []).isEmpty)
    }

    func testValidateProfileAcceptsAProfileAndRejectsOthersWithoutChangingAnything() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow)
        store.settings.openAtLogin = true
        store.flush()
        let before = store.settings
        let configBytes = try Data(contentsOf: configURL)

        let good = folder.appendingPathComponent("good.atobar")
        try fixtureData().write(to: good)
        XCTAssertNoThrow(try SettingsStore.validateProfile(at: good))

        let bad = folder.appendingPathComponent("bad.atobar")
        try Data(#"{"name":"x"}"#.utf8).write(to: bad)
        XCTAssertThrowsError(try SettingsStore.validateProfile(at: bad)) { error in
            XCTAssertEqual(error as? ProfileImportError, .notAProfile)
        }
        let missing = folder.appendingPathComponent("missing.atobar")
        XCTAssertThrowsError(try SettingsStore.validateProfile(at: missing))

        XCTAssertEqual(store.settings, before)
        XCTAssertEqual(try Data(contentsOf: configURL), configBytes)
        XCTAssertEqual(try files(prefix: "config.before-import"), [])
    }

    // MARK: Debounced saves

    func testQuickChangesProduceOneWriteWithTheLastValue() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow, saveDelay: 0.05)
        for value in 1...20 {
            store.settings.sampleIntervalSeconds = Double(value)
        }
        XCTAssertEqual(store.writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path))

        let written = expectation(description: "debounced write")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { written.fulfill() }
        wait(for: [written], timeout: 2)

        XCTAssertEqual(store.writeCount, 1)
        let reloaded = SettingsStore(fileURL: configURL, now: fixedNow)
        XCTAssertEqual(reloaded.settings.sampleIntervalSeconds, 20)
    }

    func testFlushWritesPendingChangeAtOnceAndOnlyOnce() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow, saveDelay: 60)
        store.settings.openAtLogin = true
        store.settings.hasCompletedSetup = true
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path))

        store.flush()

        XCTAssertEqual(store.writeCount, 1)
        let reloaded = SettingsStore(fileURL: configURL, now: fixedNow)
        XCTAssertTrue(reloaded.settings.openAtLogin)
        XCTAssertTrue(reloaded.settings.hasCompletedSetup)

        store.flush()
        XCTAssertEqual(store.writeCount, 1, "nothing pending, so flush must not write again")
    }

    func testImportBacksUpTheLatestUnsavedSettings() throws {
        let store = SettingsStore(fileURL: configURL, now: fixedNow, saveDelay: 60)
        store.settings.openAtLogin = true
        let profile = folder.appendingPathComponent("profile.json")
        try fixtureData().write(to: profile)

        try store.importProfile(from: profile, now: fixedNow)

        let backup = folder.appendingPathComponent("config.before-import-20261209-153045.json")
        let backedUp = SettingsStore(fileURL: backup, now: fixedNow)
        XCTAssertTrue(backedUp.settings.openAtLogin)
    }
}
