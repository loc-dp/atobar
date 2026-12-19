import XCTest
@testable import SettingsKit

final class SettingsDecodingTests: XCTestCase {
    // MARK: - Helpers

    private typealias JSONPath = [Any]

    private func encoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    private func jsonObject(_ settings: AppSettings) throws -> Any {
        try JSONSerialization.jsonObject(with: encoder().encode(settings))
    }

    private func decode(_ object: Any) throws -> (settings: AppSettings, report: SettingsDecodeReport) {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let decoder = JSONDecoder()
        let report = SettingsDecodeReport()
        decoder.userInfo[.settingsDecodeReport] = report
        return (try decoder.decode(AppSettings.self, from: data), report)
    }

    private func fixtureObject() throws -> Any {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "config-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    }

    /// Every scalar (and empty container) of a JSON tree, keyed by a readable path such as `rules[0].fanCurve[1].rpmPercent`.
    private func leaves(_ object: Any, path: String = "") -> [String: NSObject] {
        if let dict = object as? [String: Any], !dict.isEmpty {
            var out: [String: NSObject] = [:]
            for (key, value) in dict {
                out.merge(leaves(value, path: path.isEmpty ? key : path + "." + key)) { a, _ in a }
            }
            return out
        }
        if let array = object as? [Any], !array.isEmpty {
            var out: [String: NSObject] = [:]
            for (index, value) in array.enumerated() {
                out.merge(leaves(value, path: path + "[\(index)]")) { a, _ in a }
            }
            return out
        }
        return [path: object as? NSObject ?? NSNull()]
    }

    /// Paths of every dictionary key at every depth, including inside array elements.
    private func keyPaths(_ object: Any, prefix: JSONPath = []) -> [JSONPath] {
        var out: [JSONPath] = []
        if let dict = object as? [String: Any] {
            for (key, value) in dict {
                let path = prefix + [key]
                out.append(path)
                out += keyPaths(value, prefix: path)
            }
        } else if let array = object as? [Any] {
            for (index, value) in array.enumerated() {
                out += keyPaths(value, prefix: prefix + [index])
            }
        }
        return out
    }

    private func removing(_ path: JSONPath, from object: Any) -> Any {
        guard let head = path.first else { return object }
        let rest = Array(path.dropFirst())
        if let key = head as? String, var dict = object as? [String: Any] {
            if rest.isEmpty {
                dict.removeValue(forKey: key)
            } else if let child = dict[key] {
                dict[key] = removing(rest, from: child)
            }
            return dict
        }
        if let index = head as? Int, var array = object as? [Any] {
            array[index] = removing(rest, from: array[index])
            return array
        }
        return object
    }

    private func replacing(_ path: JSONPath, with newValue: Any, in object: Any) -> Any {
        guard let head = path.first else { return newValue }
        let rest = Array(path.dropFirst())
        if let key = head as? String, var dict = object as? [String: Any] {
            dict[key] = replacing(rest, with: newValue, in: dict[key] as Any)
            return dict
        }
        if let index = head as? Int, var array = object as? [Any] {
            array[index] = replacing(rest, with: newValue, in: array[index])
            return array
        }
        return object
    }

    private func removingAllKeys(named name: String, from object: Any) -> Any {
        if var dict = object as? [String: Any] {
            dict.removeValue(forKey: name)
            return dict.mapValues { removingAllKeys(named: name, from: $0) }
        }
        if let array = object as? [Any] {
            return array.map { removingAllKeys(named: name, from: $0) }
        }
        return object
    }

    private func pathString(_ path: JSONPath) -> String {
        var out = ""
        for part in path {
            if let index = part as? Int {
                out += "[\(index)]"
            } else if let key = part as? String {
                out += out.isEmpty ? key : "." + key
            }
        }
        return out
    }

    /// A settings value with every field of every type set away from its default.
    private func nonDefaultSettings() -> AppSettings {
        var s = AppSettings()
        s.hasCompletedSetup = true
        s.sampleIntervalSeconds = 2.5
        s.openAtLogin = true
        s.fanPreset = .silent
        s.history.keepHistory = false
        s.fetchPublicIP = true
        s.checkUpdatesWeekly = true
        s.lastUpdateCheck = Date(timeIntervalSinceReferenceDate: 700_000_000)
        s.pinnedPorts = [5432, 3000]
        s.portsView = .ports

        s.theme.colorPreset = .purple
        s.theme.customHexColor = 0x112233
        s.theme.secondaryHexColor = 0x445566
        s.theme.fontWeight = .bold
        s.theme.fontSize = .large
        s.theme.combinedMode = false

        s.units.temperature = .fahrenheit
        s.units.bandwidth = .bits
        s.units.capacity = .binary
        s.units.wind = .knots
        s.units.pressure = .inHg
        s.units.distance = .miles
        s.units.precipitation = .inches
        s.units.timeFormat = .twelveHour

        s.modules = AppSettings.defaultModules().map { base in
            var m = base
            m.enabled = !base.enabled
            m.order = base.order + 10
            m.displayMode = .analog
            m.showLabels = !base.showLabels
            m.showInCombined = !base.showInCombined
            m.showCPUAndGPUCombined = !base.showCPUAndGPUCombined
            m.monitorSMARTDisks = !base.monitorSMARTDisks
            m.pingHost = "8.8.8.8"
            m.onlyShowOnVPN = !base.onlyShowOnVPN
            m.sensorMode = .detailed
            m.menubarTemperature = .ssd
            m.memoryValue = .usedBytes
            m.powerValue = .watts
            m.showBatteryTime = !base.showBatteryTime
            m.flashTimeSeparators = !base.flashTimeSeparators
            m.showSeconds = !base.showSeconds
            m.firstDayOfWeek = 1
            m.showWeekNumbers = !base.showWeekNumbers
            m.eventLookaheadDays = 14
            m.weatherStyle = .long
            m.weatherRefreshMinutes = 30
            return m
        }

        s.worldClocks = [
            WorldClockCity(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!,
                name: "Paris",
                timeZoneIdentifier: "Europe/Paris",
                latitude: 48.8566,
                longitude: 2.3522
            ),
            WorldClockCity(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!,
                name: "Sydney",
                timeZoneIdentifier: "Australia/Sydney"
            )
        ]

        s.weatherLocation = WeatherLocationConfig(
            useCurrentLocation: true,
            cityName: "Hanoi",
            latitude: 21.0285,
            longitude: 105.8542
        )

        s.rules = [
            RuleDefinition(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!,
                name: "Hot",
                enabled: false,
                metric: .maxTemperatureCelsius,
                op: .below,
                threshold: 42.5,
                durationSeconds: 12,
                cooldownSeconds: 300,
                action: .setFanCurve,
                targetModule: .sensors,
                hotkeyCode: 49,
                fanCurve: [
                    FanCurvePoint(temperatureCelsius: 40, rpmPercent: 25),
                    FanCurvePoint(temperatureCelsius: 80, rpmPercent: 75)
                ],
                fanCurveSensor: .gpu
            ),
            RuleDefinition(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!,
                name: "Key",
                enabled: true,
                metric: .hotkeyPressed,
                op: .pressed,
                threshold: 1,
                durationSeconds: 0,
                cooldownSeconds: 10,
                action: .openMenu,
                targetModule: .network,
                hotkeyCode: 12,
                fanCurve: [FanCurvePoint(temperatureCelsius: 55, rpmPercent: 60)]
            )
        ]
        return s
    }

    private func moduleIndex(_ id: ModuleID, in object: Any) -> Int? {
        guard let dict = object as? [String: Any], let modules = dict["modules"] as? [[String: Any]] else { return nil }
        return modules.firstIndex { $0["id"] as? String == id.rawValue }
    }

    // MARK: - Tests

    func testFrozenV1FixtureDecodesToDefaults() throws {
        let (decoded, report) = try decode(try fixtureObject())
        XCTAssertFalse(report.repaired)
        // Default rules and world clocks carry random UUIDs, so compare with every `id` key removed.
        let decodedJSON = removingAllKeys(named: "id", from: try jsonObject(decoded))
        let defaultJSON = removingAllKeys(named: "id", from: try jsonObject(AppSettings()))
        let decodedDict = try XCTUnwrap(decodedJSON as? NSDictionary)
        let defaultDict = try XCTUnwrap(defaultJSON as? NSDictionary)
        XCTAssertEqual(decodedDict, defaultDict)
    }

    func testHistoryPreferencesDefaultAndRoundTrip() throws {
        XCTAssertTrue(AppSettings().history.keepHistory)
        var settings = AppSettings()
        settings.history.keepHistory = false
        let data = try encoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertFalse(decoded.history.keepHistory)
        // A file without the key keeps history on.
        let (fromFixture, report) = try decode(try fixtureObject())
        XCTAssertTrue(fromFixture.history.keepHistory)
        XCTAssertFalse(report.repaired)
    }

    func testUnreadableHistoryValueFallsBackToDefault() throws {
        let (decoded, report) = try decode(["history": 5])
        XCTAssertTrue(decoded.history.keepHistory)
        XCTAssertTrue(report.repaired)
        let (inner, innerReport) = try decode(["history": ["keepHistory": "yes"]])
        XCTAssertTrue(inner.history.keepHistory)
        XCTAssertTrue(innerReport.repaired)
    }

    func testRoundTripPreservesEveryNonDefaultField() throws {
        let original = nonDefaultSettings()
        let data = try encoder().encode(original)
        let report = SettingsDecodeReport()
        let decoder = JSONDecoder()
        decoder.userInfo[.settingsDecodeReport] = report
        let decoded = try decoder.decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertFalse(report.repaired)
    }

    func testNonDefaultFixtureDiffersFromDefaultsEverywhere() throws {
        let base = leaves(try jsonObject(nonDefaultSettings()))
        let defaults = leaves(try jsonObject(AppSettings()))
        for (path, value) in base {
            let isThemeOrUnits = path.hasPrefix("theme.") || path.hasPrefix("units.")
            let isTopLevelScalar = !path.contains(".") && !path.contains("[")
            guard isThemeOrUnits || isTopLevelScalar else { continue }
            XCTAssertNotEqual(value, defaults[path], "nonDefaultSettings() leaves \(path) at its default")
        }
        // Every module field except its id differs from that module's default.
        let defaultModules = AppSettings.defaultModules()
        for (index, module) in nonDefaultSettings().modules.enumerated() {
            let baseLeaves = leaves(try JSONSerialization.jsonObject(with: encoder().encode(module)))
            let defaultEntry = try XCTUnwrap(defaultModules.first { $0.id == module.id }, "index \(index)")
            let defaultLeaves = leaves(try JSONSerialization.jsonObject(with: encoder().encode(defaultEntry)))
            for (key, value) in baseLeaves where key != "id" {
                XCTAssertNotEqual(value, defaultLeaves[key], "module \(module.id.rawValue) leaves \(key) at its default")
            }
        }
    }

    func testWorldClockCoordinatesRoundTrip() throws {
        let city = WorldClockCity(name: "Hue", timeZoneIdentifier: "Asia/Ho_Chi_Minh", latitude: 16.46, longitude: 107.59)
        let data = try encoder().encode(city)
        let decoded = try JSONDecoder().decode(WorldClockCity.self, from: data)
        XCTAssertEqual(decoded, city)
        XCTAssertEqual(decoded.latitude, 16.46)
        XCTAssertEqual(decoded.longitude, 107.59)
    }

    func testWorldClockWithoutCoordinatesDecodes() throws {
        let json: [String: Any] = ["worldClocks": [["timeZoneIdentifier": "Asia/Tokyo", "name": "Tokyo"]]]
        let (settings, report) = try decode(json)
        let city = try XCTUnwrap(settings.worldClocks.first)
        XCTAssertEqual(settings.worldClocks.count, 1)
        XCTAssertNil(city.latitude)
        XCTAssertNil(city.longitude)
        XCTAssertFalse(report.repaired)
    }

    func testDropEachKeyKeepsEverythingElse() throws {
        let base = try jsonObject(nonDefaultSettings())
        let baseLeaves = leaves(base)
        // Identity keys make the whole element unusable, so it is dropped and arrays shift.
        let identityKeys: [String: Set<String>] = [
            "modules": ["id"],
            "rules": ["metric", "op", "action"],
            "worldClocks": ["timeZoneIdentifier"]
        ]

        let paths = keyPaths(base)
        XCTAssertGreaterThan(paths.count, 100)
        for path in paths {
            let mutated = removing(path, from: base)
            let decoded: AppSettings
            do {
                decoded = try decode(mutated).settings
            } catch {
                XCTFail("Dropping \(pathString(path)) made decoding throw: \(error)")
                continue
            }
            let out = leaves(try jsonObject(decoded))

            // Prefix of the leaves that shift when the dropped key's element is removed from its array.
            var skippedArray: String?
            if path.count == 3, let array = path[0] as? String, path[1] is Int, let key = path[2] as? String,
               identityKeys[array]?.contains(key) == true {
                skippedArray = array + "["
            } else if path.count == 5, path[0] as? String == "rules", let rule = path[1] as? Int,
                      path[2] as? String == "fanCurve", path[3] is Int, let key = path[4] as? String,
                      ["temperatureCelsius", "rpmPercent"].contains(key) {
                skippedArray = "rules[\(rule)].fanCurve["
            }

            let dropped = pathString(path)
            for (leaf, value) in baseLeaves {
                if leaf == dropped || leaf.hasPrefix(dropped + ".") || leaf.hasPrefix(dropped + "[") { continue }
                if let skippedArray, leaf.hasPrefix(skippedArray) { continue }
                XCTAssertEqual(out[leaf], value, "Dropping \(dropped) changed \(leaf)")
            }
        }
    }

    func testDroppedKeysTakeTheirDefaults() throws {
        let base = try jsonObject(nonDefaultSettings())
        let cpuIndex = try XCTUnwrap(moduleIndex(.cpu, in: base))

        var mutated = removing(["theme", "fontSize"], from: base)
        mutated = removing(["units", "temperature"], from: mutated)
        mutated = removing(["modules", cpuIndex, "pingHost"], from: mutated)
        mutated = removing(["sampleIntervalSeconds"], from: mutated)
        mutated = removing(["rules", 0, "cooldownSeconds"], from: mutated)

        let (decoded, report) = try decode(mutated)
        XCTAssertEqual(decoded.theme.fontSize, .small)
        XCTAssertEqual(decoded.units.temperature, .celsius)
        XCTAssertEqual(decoded.modules.first { $0.id == .cpu }?.pingHost, "1.1.1.1")
        XCTAssertEqual(decoded.sampleIntervalSeconds, 1.0)
        XCTAssertEqual(decoded.rules[0].cooldownSeconds, 60)
        XCTAssertFalse(report.repaired)
    }

    func testUnknownEnumInModuleKeepsModule() throws {
        let base = try jsonObject(nonDefaultSettings())
        let cpuIndex = try XCTUnwrap(moduleIndex(.cpu, in: base))
        let mutated = replacing(["modules", cpuIndex, "displayMode"], with: "hologram", in: base)

        let (decoded, report) = try decode(mutated)
        XCTAssertEqual(decoded.modules.count, ModuleID.allCases.count)
        let cpu = try XCTUnwrap(decoded.modules.first { $0.id == .cpu })
        let defaultCPU = try XCTUnwrap(AppSettings.defaultModules().first { $0.id == .cpu })
        XCTAssertEqual(cpu.displayMode, defaultCPU.displayMode)
        // The rest of the module keeps what the file said.
        XCTAssertEqual(cpu.pingHost, "8.8.8.8")
        XCTAssertTrue(report.repaired)
    }

    func testPowerValueDefaultsToPercentAndDecodesWhatTheFileSays() throws {
        let base = try jsonObject(nonDefaultSettings())
        let powerIndex = try XCTUnwrap(moduleIndex(.power, in: base))
        func powerValue(_ object: Any) throws -> (PowerMenubarValue?, SettingsDecodeReport) {
            let (decoded, report) = try decode(object)
            return (decoded.modules.first { $0.id == .power }?.powerValue, report)
        }

        let (missing, missingReport) = try powerValue(removing(["modules", powerIndex, "powerValue"], from: base))
        XCTAssertEqual(missing, .percent)
        XCTAssertFalse(missingReport.repaired)

        let (watts, wattsReport) = try powerValue(replacing(["modules", powerIndex, "powerValue"], with: "watts", in: base))
        XCTAssertEqual(watts, .watts)
        XCTAssertFalse(wattsReport.repaired)

        let (bogus, bogusReport) = try powerValue(replacing(["modules", powerIndex, "powerValue"], with: "bogus", in: base))
        XCTAssertEqual(bogus, .percent)
        XCTAssertTrue(bogusReport.repaired)
    }

    func testUnknownRuleMetricDropsOnlyThatRule() throws {
        let base = try jsonObject(nonDefaultSettings())
        let mutated = replacing(["rules", 0, "metric"], with: "quantumFlux", in: base)

        let (decoded, report) = try decode(mutated)
        XCTAssertEqual(decoded.rules.count, nonDefaultSettings().rules.count - 1)
        XCTAssertEqual(decoded.rules.first, nonDefaultSettings().rules[1])
        XCTAssertTrue(report.repaired)
    }

    func testModulesRepairedWhenMissingOrDuplicated() throws {
        let base = try jsonObject(nonDefaultSettings())
        let weatherIndex = try XCTUnwrap(moduleIndex(.weather, in: base))
        let cpuIndex = try XCTUnwrap(moduleIndex(.cpu, in: base))
        var modules = try XCTUnwrap((base as? [String: Any])?["modules"] as? [[String: Any]])
        let cpu = modules[cpuIndex]
        modules.remove(at: weatherIndex)
        modules.append(cpu)
        let mutated = replacing(["modules"], with: modules, in: base)

        let (decoded, report) = try decode(mutated)
        XCTAssertEqual(decoded.modules.map(\.id).sorted { $0.rawValue < $1.rawValue },
                       ModuleID.allCases.sorted { $0.rawValue < $1.rawValue })
        XCTAssertEqual(Set(decoded.modules.map(\.id)).count, decoded.modules.count)
        let weather = try XCTUnwrap(decoded.modules.first { $0.id == .weather })
        let maxOtherOrder = decoded.modules.filter { $0.id != .weather }.map(\.order).max() ?? 0
        XCTAssertGreaterThan(weather.order, maxOtherOrder)
        XCTAssertTrue(report.repaired)
    }

    func testFanCurvePointMissingRPMIsDropped() throws {
        let base = try jsonObject(nonDefaultSettings())
        let mutated = removing(["rules", 0, "fanCurve", 0, "rpmPercent"], from: base)

        let (decoded, report) = try decode(mutated)
        XCTAssertEqual(decoded.rules[0].fanCurve, [FanCurvePoint(temperatureCelsius: 80, rpmPercent: 75)])
        XCTAssertEqual(decoded.rules[1], nonDefaultSettings().rules[1])
        XCTAssertTrue(report.repaired)
    }

    func testMissingKeyIsNotARepair() throws {
        let base = try jsonObject(nonDefaultSettings())
        let (_, report) = try decode(removing(["theme", "fontSize"], from: base))
        XCTAssertFalse(report.repaired)
    }

    func testFanPresetDefaultsWhenMissing() throws {
        let (decoded, report) = try decode(try fixtureObject())
        XCTAssertEqual(decoded.fanPreset, .automatic)
        XCTAssertFalse(report.repaired)
    }

    func testUnknownFanPresetFallsBack() throws {
        let base = try jsonObject(nonDefaultSettings())
        let (decoded, report) = try decode(replacing(["fanPreset"], with: "turbo", in: base))
        XCTAssertEqual(decoded.fanPreset, .automatic)
        XCTAssertEqual(decoded.rules, nonDefaultSettings().rules)
        XCTAssertTrue(report.repaired)
    }

    // MARK: - Pinned ports

    func testPinnedPortsDefaultEmptyAndRoundTrip() throws {
        XCTAssertEqual(AppSettings().pinnedPorts, [])
        XCTAssertEqual(try decode(try fixtureObject()).settings.pinnedPorts, [])
        var s = AppSettings()
        s.pinnedPorts = [5432, 3000]
        XCTAssertEqual(try decode(try jsonObject(s)).settings.pinnedPorts, [5432, 3000])
    }

    func testPinnedPortsDropBadAndDuplicateEntries() throws {
        let (decoded, report) = try decode(["pinnedPorts": [3000, "x", 70000, 3000, 80]])
        XCTAssertEqual(decoded.pinnedPorts, [3000, 80])
        XCTAssertTrue(report.repaired)
        let (notArray, report2) = try decode(["pinnedPorts": "3000"])
        XCTAssertEqual(notArray.pinnedPorts, [])
        XCTAssertTrue(report2.repaired)
    }

    // MARK: - Public IP lookup

    func testFetchPublicIPIsOffByDefaultAndForOldConfigs() throws {
        XCTAssertFalse(AppSettings().fetchPublicIP)
        // The v1 fixture predates the setting.
        XCTAssertFalse(try decode(try fixtureObject()).settings.fetchPublicIP)
        XCTAssertFalse(try decode([String: Any]()).settings.fetchPublicIP)
    }

    func testFetchPublicIPRoundTripsAndIgnoresBadValues() throws {
        XCTAssertTrue(try decode(["fetchPublicIP": true]).settings.fetchPublicIP)
        var on = AppSettings()
        on.fetchPublicIP = true
        XCTAssertTrue(try decode(try jsonObject(on)).settings.fetchPublicIP)
        let (bad, report) = try decode(["fetchPublicIP": "yes"])
        XCTAssertFalse(bad.fetchPublicIP)
        XCTAssertNotNil(report)
    }
}
