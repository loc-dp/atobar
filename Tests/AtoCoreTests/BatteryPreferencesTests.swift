import XCTest
@testable import SettingsKit

final class BatteryPreferencesTests: XCTestCase {
    private func decode(_ json: String) throws -> BatteryPreferences {
        try JSONDecoder().decode(BatteryPreferences.self, from: Data(json.utf8))
    }

    private func decodeSettings(_ json: String, report: SettingsDecodeReport? = nil) throws -> AppSettings {
        let decoder = JSONDecoder()
        if let report { decoder.userInfo[.settingsDecodeReport] = report }
        return try decoder.decode(AppSettings.self, from: Data(json.utf8))
    }

    func testDefaults() {
        let battery = BatteryPreferences()
        XCTAssertFalse(battery.enabled)
        XCTAssertFalse(battery.sailing)
        XCTAssertFalse(battery.disconnectWhenHot)
        XCTAssertFalse(battery.automaticDischarge)
        XCTAssertFalse(battery.allowLidClosed)
        XCTAssertEqual(battery.limit, 80)
        XCTAssertTrue(battery.heatProtection)
        XCTAssertEqual(battery.heatThresholdCelsius, 38)
        XCTAssertEqual(AppSettings().battery, battery)
    }

    func testConfigWithoutBatteryBlock() throws {
        let report = SettingsDecodeReport()
        let settings = try decodeSettings("{}", report: report)
        XCTAssertEqual(settings.battery, BatteryPreferences())
        XCTAssertFalse(report.repaired)
    }

    func testBadFieldKeepsTheOthers() throws {
        let settings = try decodeSettings(#"{"battery":{"limit":"x","sailing":true}}"#)
        XCTAssertEqual(settings.battery.limit, 80)
        XCTAssertTrue(settings.battery.sailing)
    }

    func testBadFieldMarksTheReportRepaired() throws {
        let report = SettingsDecodeReport()
        _ = try decodeSettings(#"{"battery":{"limit":"x"}}"#, report: report)
        XCTAssertTrue(report.repaired)
    }

    func testBadBatteryBlockFallsBackToDefaults() throws {
        let settings = try decodeSettings(#"{"battery":"x","hasCompletedSetup":true}"#)
        XCTAssertEqual(settings.battery, BatteryPreferences())
        XCTAssertTrue(settings.hasCompletedSetup)
    }

    func testUnknownLEDKeepsTheOthers() throws {
        let battery = try decode(#"{"led":"purple","limit":90}"#)
        XCTAssertEqual(battery.led, .system)
        XCTAssertEqual(battery.limit, 90)
        XCTAssertEqual(try decode(#"{"led":"amber"}"#).led, .amber)
    }

    func testAutomaticLEDDecodesAndRoundTrips() throws {
        XCTAssertEqual(try decode(#"{"led":"automatic"}"#).led, .automatic)
        var battery = BatteryPreferences()
        battery.led = .automatic
        let data = try JSONEncoder().encode(battery)
        XCTAssertEqual(try JSONDecoder().decode(BatteryPreferences.self, from: data).led, .automatic)
        XCTAssertEqual(BatteryLEDMode.allCases.last, .automatic)
    }

    func testOutOfRangeIsClamped() throws {
        XCTAssertEqual(try decode(#"{"limit":5}"#).limit, 20)
        XCTAssertEqual(try decode(#"{"limit":300}"#).limit, 100)
        XCTAssertEqual(try decode(#"{"heatThresholdCelsius":10}"#).heatThresholdCelsius, 30)
        XCTAssertEqual(try decode(#"{"heatThresholdCelsius":90}"#).heatThresholdCelsius, 45)
        XCTAssertEqual(try decode(#"{"sailingDrop":0}"#).sailingDrop, 5)
        XCTAssertEqual(try decode(#"{"sailingDrop":99}"#).sailingDrop, 30)
    }

    func testInRangeValuesAreKept() throws {
        let battery = try decode(#"{"limit":20,"heatThresholdCelsius":45,"sailingDrop":30}"#)
        XCTAssertEqual(battery.limit, 20)
        XCTAssertEqual(battery.heatThresholdCelsius, 45)
        XCTAssertEqual(battery.sailingDrop, 30)
    }

    func testRoundTrip() throws {
        var battery = BatteryPreferences()
        battery.enabled = true
        battery.limit = 90
        battery.sailing = true
        battery.sailingDrop = 15
        battery.heatThresholdCelsius = 40
        battery.led = .green
        battery.hold80AfterQuit = true
        let data = try JSONEncoder().encode(battery)
        XCTAssertEqual(try JSONDecoder().decode(BatteryPreferences.self, from: data), battery)
    }

    func testImportedProfileTakesEverythingElse() {
        var profile = BatteryPreferences()
        profile.limit = 90
        profile.sailing = true
        profile.sailingDrop = 15
        profile.heatProtection = false
        profile.heatThresholdCelsius = 42
        profile.led = .off
        var current = BatteryPreferences()
        current.limit = 60
        current.led = .amber
        let result = profile.imported(over: current)
        XCTAssertEqual(result, profile)
    }

    /// Automatic discharge cuts the power, and the hold stays after quitting: only the user turns them on or off.
    func testImportedProfileKeepsWhatCutsThePowerOrStaysAfterQuitting() {
        for (wanted, own) in [(true, false), (false, true)] {
            var profile = BatteryPreferences()
            profile.automaticDischarge = wanted
            profile.hold80AfterQuit = wanted
            profile.limit = 90
            var current = BatteryPreferences()
            current.automaticDischarge = own
            current.hold80AfterQuit = own
            let result = profile.imported(over: current)
            XCTAssertEqual(result.automaticDischarge, own)
            XCTAssertEqual(result.hold80AfterQuit, own)
            XCTAssertEqual(result.limit, 90)
        }
    }

    // MARK: Schedules and links

    func testSchedulesAndLinksAreOffByDefault() throws {
        XCTAssertEqual(BatteryPreferences().schedules, [])
        XCTAssertFalse(BatteryPreferences().controlLinks)
        let report = SettingsDecodeReport()
        let battery = try decodeSettings(#"{"battery":{"limit":90}}"#, report: report).battery
        XCTAssertEqual(battery.schedules, [])
        XCTAssertFalse(battery.controlLinks)
        XCTAssertFalse(report.repaired)
    }

    func testSchedulesAndLinksRoundTrip() throws {
        var battery = BatteryPreferences()
        battery.controlLinks = true
        battery.schedules = [
            BatterySchedule(weekdays: [2, 3], hour: 7, minute: 30, action: .setLimit(90)),
            BatterySchedule(isEnabled: false, hour: 22, minute: 0, action: .calibrate)
        ]
        let data = try JSONEncoder().encode(battery)
        XCTAssertEqual(try JSONDecoder().decode(BatteryPreferences.self, from: data), battery)
    }

    func testBadScheduleIsDroppedAndTheOthersStay() throws {
        let report = SettingsDecodeReport()
        let json = """
        {"battery":{"controlLinks":true,"schedules":[
          {"hour":7,"minute":0,"action":{"topUp":{}}},
          {"hour":25,"minute":0,"action":{"topUp":{}}},
          {"hour":7,"minute":61,"action":{"calibrate":{}}},
          {"hour":7,"minute":0,"weekdays":[0],"action":{"calibrate":{}}},
          {"hour":7,"minute":0,"action":{"explode":{}}},
          "nonsense",
          {"hour":21,"minute":15,"weekdays":[1,7],"action":{"setLimit":{"_0":85}}}
        ]}}
        """
        let battery = try decodeSettings(json, report: report).battery
        XCTAssertEqual(battery.schedules.map(\.action), [.topUp, .setLimit(85)])
        XCTAssertEqual(battery.schedules.last?.weekdays, [1, 7])
        XCTAssertTrue(battery.controlLinks)
        XCTAssertTrue(report.repaired)
    }

    func testSchedulesThatAreNotAListFallBackToNone() throws {
        let battery = try decodeSettings(#"{"battery":{"schedules":"x","controlLinks":"yes","limit":90}}"#).battery
        XCTAssertEqual(battery.schedules, [])
        XCTAssertFalse(battery.controlLinks)
        XCTAssertEqual(battery.limit, 90)
    }

    /// A profile can come from anyone: it must not make control act by itself.
    func testImportedProfileKeepsTheCurrentSchedulesAndLinks() {
        var profile = BatteryPreferences()
        profile.controlLinks = true
        profile.schedules = [BatterySchedule(hour: 3, minute: 0, action: .calibrate)]
        profile.limit = 90
        var current = BatteryPreferences()
        let own = BatterySchedule(hour: 7, minute: 0, action: .topUp)
        current.schedules = [own]
        let result = profile.imported(over: current)
        XCTAssertEqual(result.schedules, [own])
        XCTAssertFalse(result.controlLinks)
        XCTAssertEqual(result.limit, 90)

        current.controlLinks = true
        profile.controlLinks = false
        XCTAssertTrue(profile.imported(over: current).controlLinks)
    }

    // MARK: Run on the charger

    func testRunOnChargerIsOffByDefaultAndRoundTrips() throws {
        XCTAssertFalse(BatteryPreferences().runOnCharger)
        let report = SettingsDecodeReport()
        XCTAssertFalse(try decodeSettings(#"{"battery":{"limit":90}}"#, report: report).battery.runOnCharger)
        XCTAssertFalse(report.repaired)

        var battery = BatteryPreferences()
        battery.runOnCharger = true
        let data = try JSONEncoder().encode(battery)
        XCTAssertEqual(try JSONDecoder().decode(BatteryPreferences.self, from: data), battery)
        XCTAssertTrue(try JSONDecoder().decode(BatteryPreferences.self, from: data).runOnCharger)
    }

    func testRunOnChargerThatIsNotABoolFallsBackToOff() throws {
        let battery = try decodeSettings(#"{"battery":{"runOnCharger":"yes","limit":90}}"#).battery
        XCTAssertFalse(battery.runOnCharger)
        XCTAssertEqual(battery.limit, 90)
    }

    /// A profile can come from anyone: it must not decide what the battery does while plugged in.
    func testImportedProfileKeepsTheCurrentRunOnCharger() {
        var profile = BatteryPreferences()
        profile.runOnCharger = true
        profile.limit = 90
        var current = BatteryPreferences()
        let result = profile.imported(over: current)
        XCTAssertFalse(result.runOnCharger)
        XCTAssertEqual(result.limit, 90)

        current.runOnCharger = true
        profile.runOnCharger = false
        XCTAssertTrue(profile.imported(over: current).runOnCharger)
    }

    private func writeProfile(_ battery: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("profile.json")
        try Data(#"{"hasCompletedSetup":true,"battery":\#(battery)}"#.utf8).write(to: url)
        return url
    }

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("atobar-battery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    func testImportNeverTurnsOnControl() throws {
        try withFolder { folder in
            let profile = try writeProfile(
                #"{"enabled":true,"disconnectWhenHot":true,"allowLidClosed":true,"limit":90}"#,
                in: folder)
            let store = SettingsStore(fileURL: folder.appendingPathComponent("config.json"))
            try store.importProfile(from: profile)
            XCTAssertFalse(store.settings.battery.enabled)
            XCTAssertFalse(store.settings.battery.disconnectWhenHot)
            XCTAssertFalse(store.settings.battery.allowLidClosed)
            XCTAssertEqual(store.settings.battery.limit, 90)
        }
    }

    func testImportNeverTurnsOffControl() throws {
        try withFolder { folder in
            let profile = try writeProfile(
                #"{"enabled":false,"disconnectWhenHot":false,"allowLidClosed":false,"limit":90}"#,
                in: folder)
            let store = SettingsStore(fileURL: folder.appendingPathComponent("config.json"))
            store.settings.battery.enabled = true
            store.settings.battery.disconnectWhenHot = true
            store.settings.battery.allowLidClosed = true
            try store.importProfile(from: profile)
            XCTAssertTrue(store.settings.battery.enabled)
            XCTAssertTrue(store.settings.battery.disconnectWhenHot)
            XCTAssertTrue(store.settings.battery.allowLidClosed)
            XCTAssertEqual(store.settings.battery.limit, 90)
        }
    }

    func testLegacyMigrationNeverTurnsOnControl() throws {
        try withFolder { folder in
            let oldURL = folder.appendingPathComponent("old.json")
            let newURL = folder.appendingPathComponent("new.json")
            try Data(
                #"{"battery":{"enabled":true,"disconnectWhenHot":true,"allowLidClosed":true,"acceptedUntestedNotice":true,"automaticDischarge":true,"hold80AfterQuit":true,"limit":90}}"#
                    .utf8).write(to: oldURL)
            XCTAssertEqual(LegacyMigration.migrateConfig(from: oldURL, to: newURL), .migrated)
            let battery = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: newURL)).battery
            XCTAssertFalse(battery.enabled)
            XCTAssertFalse(battery.disconnectWhenHot)
            XCTAssertFalse(battery.allowLidClosed)
                XCTAssertFalse(battery.automaticDischarge)
            XCTAssertFalse(battery.hold80AfterQuit)
            XCTAssertEqual(battery.limit, 90)
        }
    }
}
