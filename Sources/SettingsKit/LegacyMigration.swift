import Foundation

/// One-time move of data left behind by the app's old name (StatBar, bundle id com.statbar.app).
/// Old files are copied, never deleted, so going back to an old build keeps working.
public enum LegacyMigration {
    public static let legacyBundleID = "com.statbar.app"
    public static let doneKey = "atobar.migratedFromStatBar"

    public static func legacyConfigURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("StatBar", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    /// What happened to the old config file.
    public enum ConfigOutcome: Equatable {
        /// The old config was copied to the new location.
        case migrated
        /// There was no old config, or a new one already exists, so nothing needed copying.
        case nothingToMigrate
        /// The old config exists but could not be read or written. Worth trying again next launch.
        case failed
    }

    /// Runs until it succeeds once per user. A failed config copy leaves the done flag unset so the
    /// next launch retries. Returns true when an old config was brought over.
    @discardableResult
    public static func runIfNeeded(
        defaults: UserDefaults = .standard,
        legacyDefaults: UserDefaults? = UserDefaults(suiteName: legacyBundleID),
        legacyConfig: URL = legacyConfigURL(),
        newConfig: URL = SettingsStore.defaultConfigURL()
    ) -> Bool {
        guard !defaults.bool(forKey: doneKey) else { return false }
        if let legacyDefaults {
            migrateDefaults(from: legacyDefaults, to: defaults)
        }
        let outcome = migrateConfig(from: legacyConfig, to: newConfig)
        if outcome != .failed { defaults.set(true, forKey: doneKey) }
        return outcome == .migrated
    }

    /// Copies the old config when there is no new one yet. A config still on the old
    /// default color (system accent) moves to the Ato color, since that is the new default.
    @discardableResult
    public static func migrateConfig(from oldURL: URL, to newURL: URL) -> ConfigOutcome {
        let fm = FileManager.default
        guard fm.fileExists(atPath: oldURL.path), !fm.fileExists(atPath: newURL.path) else {
            return .nothingToMigrate
        }
        guard let data = try? Data(contentsOf: oldURL) else { return .failed }
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var output = data
        if var settings = try? decoder.decode(AppSettings.self, from: data) {
            if settings.theme.colorPreset == .systemAccent {
                settings.theme.colorPreset = .ato
            }
            // Battery control starts off after a migration, as after a profile import.
            settings.battery = settings.battery.imported(over: BatteryPreferences())
            if let encoded = try? encoder.encode(settings) { output = encoded }
        }
        do {
            try fm.createDirectory(at: newURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try output.write(to: newURL, options: .atomic)
            return .migrated
        } catch {
            return .failed
        }
    }

    /// Carries over the chart range and the menu bar item positions, renaming keys.
    public static func migrateDefaults(from old: UserDefaults, to new: UserDefaults) {
        let renames: [(String, String)] = [("statbar.popover.historyRange", "atobar.popover.historyRange")]
        for (oldKey, newKey) in renames where new.object(forKey: newKey) == nil {
            if let value = old.object(forKey: oldKey) { new.set(value, forKey: newKey) }
        }
        let prefix = "NSStatusItem Preferred Position StatBar"
        for (key, value) in old.dictionaryRepresentation() where key.hasPrefix(prefix) {
            let newKey = "NSStatusItem Preferred Position AtoBar" + key.dropFirst(prefix.count)
            if new.object(forKey: newKey) == nil { new.set(value, forKey: newKey) }
        }
    }
}
