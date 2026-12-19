import Combine
import Foundation
#if os(macOS)
import ServiceManagement
#endif

public struct WorldClockCity: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var timeZoneIdentifier: String
    /// Optional own position for sun times. Both must be set to be used; otherwise the zone's main city applies.
    public var latitude: Double?
    public var longitude: Double?

    public init(id: UUID = UUID(), name: String, timeZoneIdentifier: String, latitude: Double? = nil, longitude: Double? = nil) {
        self.id = id
        self.name = name
        self.timeZoneIdentifier = timeZoneIdentifier
        self.latitude = latitude
        self.longitude = longitude
    }

    /// `timeZoneIdentifier` is what makes a city usable, so a city without it is dropped by the caller.
    public init(from decoder: Decoder) throws {
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let zone = try c.decode(String.self, forKey: .timeZoneIdentifier)
        self.id = c.lenient(.id, default: UUID(), report: report)
        self.name = c.lenient(.name, default: zone, report: report)
        self.timeZoneIdentifier = zone
        self.latitude = c.lenientOptional(.latitude, report: report)
        self.longitude = c.lenientOptional(.longitude, report: report)
    }
}

public struct WeatherLocationConfig: Codable, Equatable, Sendable {
    public var useCurrentLocation: Bool
    public var cityName: String
    public var latitude: Double
    public var longitude: Double

    public init(
        useCurrentLocation: Bool = false,
        cityName: String = "San Francisco",
        latitude: Double = 37.7749,
        longitude: Double = -122.4194
    ) {
        self.useCurrentLocation = useCurrentLocation
        self.cityName = cityName
        self.latitude = latitude
        self.longitude = longitude
    }

    public init(from decoder: Decoder) throws {
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = WeatherLocationConfig()
        self.useCurrentLocation = c.lenient(.useCurrentLocation, default: base.useCurrentLocation, report: report)
        self.cityName = c.lenient(.cityName, default: base.cityName, report: report)
        self.latitude = c.lenient(.latitude, default: base.latitude, report: report)
        self.longitude = c.lenient(.longitude, default: base.longitude, report: report)
    }
}

public struct FanCurvePoint: Codable, Equatable, Identifiable, Sendable {
    /// Identity for the curve editor's list only. It is not encoded, so the settings file format is
    /// unchanged, and it is ignored by `==`.
    public let id = UUID()
    public var temperatureCelsius: Double
    public var rpmPercent: Double

    private enum CodingKeys: String, CodingKey {
        case temperatureCelsius, rpmPercent
    }

    public init(temperatureCelsius: Double, rpmPercent: Double) {
        self.temperatureCelsius = temperatureCelsius
        self.rpmPercent = rpmPercent
    }

    /// Both values define the point; a point missing either is dropped by the caller rather than
    /// inventing a 0 in a thermal fan curve.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.temperatureCelsius = try c.decode(Double.self, forKey: .temperatureCelsius)
        self.rpmPercent = try c.decode(Double.self, forKey: .rpmPercent)
    }

    public static func == (lhs: FanCurvePoint, rhs: FanCurvePoint) -> Bool {
        lhs.temperatureCelsius == rhs.temperatureCelsius && lhs.rpmPercent == rhs.rpmPercent
    }
}

public enum RuleMetric: String, Codable, CaseIterable, Sendable {
    case cpuUsage
    case loadAverage1m
    case memoryPressure
    case freeMemoryPercent
    case freeDiskSpacePercent
    case maxTemperatureCelsius
    case ssdTemperatureCelsius
    case ssdLifeUsedPercent
    case gpuPowerWatts
    case batteryLevelPercent
    case batteryTimeRemainingMinutes
    case bluetoothBatteryPercent
    case internetConnected
    case publicIPChanged
    case ipv4Changed
    case ipv6Changed
    case wifiSSIDChanged
    case powerSourceChanged
    case hotkeyPressed

    /// Temperature metrics: their threshold is stored in Celsius whatever unit the user reads.
    public var isTemperature: Bool { self == .maxTemperatureCelsius || self == .ssdTemperatureCelsius }
}

public enum RuleOperator: String, Codable, CaseIterable, Sendable {
    case above
    case below
    case changed
    case pressed
}

public enum RuleActionType: String, Codable, CaseIterable, Sendable {
    case banner
    /// Kept so old configs decode. An app cannot pick the banner or alert style (the user does that
    /// per app in System Settings), so it behaves exactly like `.banner`.
    case alert
    case openMenu
    case setFanCurve
    case setFanAutomatic

    /// The action a rule with this value runs and the picker shows.
    public var canonical: RuleActionType { self == .alert ? .banner : self }

    /// The choices the rule editor offers: every case except the legacy `.alert`.
    public static var pickerCases: [RuleActionType] { allCases.filter { $0 != .alert } }
}

/// Which temperature a fan curve rule reads. `hottest` is what curves always used.
public enum FanCurveSensor: String, Codable, CaseIterable, Sendable {
    case hottest
    case cpu
    case gpu
}

public struct RuleDefinition: Codable, Identifiable, Equatable, Sendable {
    /// The names AtoBar ships its default rules with. Only these are translated for display;
    /// the stored name is never rewritten, and a name the user typed shows as typed.
    public static let defaultNames: Set<String> = Set(AppSettings.defaultRules().map(\.name))

    /// `name` as shown: a default name in the app's language, any other name unchanged.
    public func displayName(translate: (String) -> String = L) -> String {
        Self.defaultNames.contains(name) ? translate(name) : name
    }

    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var metric: RuleMetric
    public var op: RuleOperator
    public var threshold: Double
    public var durationSeconds: TimeInterval
    public var cooldownSeconds: TimeInterval
    public var action: RuleActionType
    public var targetModule: ModuleID?
    public var hotkeyCode: UInt32?
    public var fanCurve: [FanCurvePoint]
    /// The temperature a fan curve rule follows; other rules ignore it.
    public var fanCurveSensor: FanCurveSensor

    public init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        metric: RuleMetric,
        op: RuleOperator,
        threshold: Double = 0,
        durationSeconds: TimeInterval = 5,
        cooldownSeconds: TimeInterval = 60,
        action: RuleActionType = .banner,
        targetModule: ModuleID? = nil,
        hotkeyCode: UInt32? = nil,
        fanCurve: [FanCurvePoint] = [],
        fanCurveSensor: FanCurveSensor = .hottest
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.metric = metric
        self.op = op
        self.threshold = threshold
        self.durationSeconds = durationSeconds
        self.cooldownSeconds = cooldownSeconds
        self.action = action
        self.targetModule = targetModule
        self.hotkeyCode = hotkeyCode
        self.fanCurve = fanCurve
        self.fanCurveSensor = fanCurveSensor
    }

    /// The threshold as the user reads and types it: in `unit` for a temperature rule (stored in
    /// Celsius), unchanged for every other metric.
    public func threshold(in unit: TemperatureUnit) -> Double {
        metric.isTemperature ? unit.fromCelsius(threshold) : threshold
    }

    /// Stores a threshold the user typed in `unit`, converting a temperature back to Celsius.
    public mutating func setThreshold(_ typed: Double, in unit: TemperatureUnit) {
        threshold = metric.isTemperature ? unit.toCelsius(typed) : typed
    }

    /// `metric`, `op` and `action` define what a rule does; if one is missing or unknown the caller drops the rule.
    public init(from decoder: Decoder) throws {
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = RuleDefinition(
            name: "",
            metric: try c.decode(RuleMetric.self, forKey: .metric),
            op: try c.decode(RuleOperator.self, forKey: .op),
            action: try c.decode(RuleActionType.self, forKey: .action)
        )
        self.id = c.lenient(.id, default: base.id, report: report)
        self.name = c.lenient(.name, default: base.name, report: report)
        self.enabled = c.lenient(.enabled, default: base.enabled, report: report)
        self.metric = base.metric
        self.op = base.op
        self.threshold = c.lenient(.threshold, default: base.threshold, report: report)
        self.durationSeconds = c.lenient(.durationSeconds, default: base.durationSeconds, report: report)
        self.cooldownSeconds = c.lenient(.cooldownSeconds, default: base.cooldownSeconds, report: report)
        self.action = base.action
        self.targetModule = c.lenientOptional(.targetModule, report: report)
        self.hotkeyCode = c.lenientOptional(.hotkeyCode, report: report)
        self.fanCurve = c.lossyArray(.fanCurve, default: base.fanCurve, report: report)
        self.fanCurveSensor = c.lenient(.fanCurveSensor, default: base.fanCurveSensor, report: report)
    }
}

public struct ModuleConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: ModuleID
    public var enabled: Bool
    public var order: Int
    public var displayMode: GraphDisplayMode
    public var showLabels: Bool
    public var showInCombined: Bool
    public var showCPUAndGPUCombined: Bool
    public var monitorSMARTDisks: Bool
    public var pingHost: String
    public var onlyShowOnVPN: Bool
    public var sensorMode: SensorDetailMode
    public var menubarTemperature: MenubarTemperatureSource
    public var memoryValue: MemoryMenubarValue
    public var powerValue: PowerMenubarValue
    public var showBatteryTime: Bool
    public var flashTimeSeparators: Bool
    public var showSeconds: Bool
    public var firstDayOfWeek: Int
    public var showWeekNumbers: Bool
    public var eventLookaheadDays: Int
    public var weatherStyle: WeatherMenubarStyle
    public var weatherRefreshMinutes: Int

    public init(id: ModuleID, enabled: Bool = true, order: Int, displayMode: GraphDisplayMode) {
        self.id = id
        self.enabled = enabled
        self.order = order
        self.displayMode = displayMode
        self.showLabels = true
        self.showInCombined = enabled
        self.showCPUAndGPUCombined = false
        self.monitorSMARTDisks = true
        self.pingHost = "1.1.1.1"
        self.onlyShowOnVPN = false
        self.sensorMode = .simple
        self.menubarTemperature = .cpuAverage
        self.memoryValue = .pressure
        self.powerValue = .percent
        self.showBatteryTime = false
        self.flashTimeSeparators = false
        self.showSeconds = false
        self.firstDayOfWeek = 2
        self.showWeekNumbers = false
        self.eventLookaheadDays = 7
        self.weatherStyle = .short
        self.weatherRefreshMinutes = 15
    }

    /// `id` says which module this is; without a known one the caller drops the entry. Every other
    /// field starts from the shipped default for that module.
    public init(from decoder: Decoder) throws {
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(ModuleID.self, forKey: .id)
        let base = AppSettings.defaultModules().first(where: { $0.id == id })
            ?? ModuleConfig(id: id, enabled: false, order: 99, displayMode: .text)
        self.id = id
        self.enabled = c.lenient(.enabled, default: base.enabled, report: report)
        self.order = c.lenient(.order, default: base.order, report: report)
        self.displayMode = c.lenient(.displayMode, default: base.displayMode, report: report)
        self.showLabels = c.lenient(.showLabels, default: base.showLabels, report: report)
        self.showInCombined = c.lenient(.showInCombined, default: base.showInCombined, report: report)
        self.showCPUAndGPUCombined = c.lenient(.showCPUAndGPUCombined, default: base.showCPUAndGPUCombined, report: report)
        self.monitorSMARTDisks = c.lenient(.monitorSMARTDisks, default: base.monitorSMARTDisks, report: report)
        self.pingHost = c.lenient(.pingHost, default: base.pingHost, report: report)
        self.onlyShowOnVPN = c.lenient(.onlyShowOnVPN, default: base.onlyShowOnVPN, report: report)
        self.sensorMode = c.lenient(.sensorMode, default: base.sensorMode, report: report)
        self.menubarTemperature = c.lenient(.menubarTemperature, default: base.menubarTemperature, report: report)
        self.memoryValue = c.lenient(.memoryValue, default: base.memoryValue, report: report)
        self.powerValue = c.lenient(.powerValue, default: base.powerValue, report: report)
        self.showBatteryTime = c.lenient(.showBatteryTime, default: base.showBatteryTime, report: report)
        self.flashTimeSeparators = c.lenient(.flashTimeSeparators, default: base.flashTimeSeparators, report: report)
        self.showSeconds = c.lenient(.showSeconds, default: base.showSeconds, report: report)
        self.firstDayOfWeek = c.lenient(.firstDayOfWeek, default: base.firstDayOfWeek, report: report)
        self.showWeekNumbers = c.lenient(.showWeekNumbers, default: base.showWeekNumbers, report: report)
        self.eventLookaheadDays = c.lenient(.eventLookaheadDays, default: base.eventLookaheadDays, report: report)
        self.weatherStyle = c.lenient(.weatherStyle, default: base.weatherStyle, report: report)
        self.weatherRefreshMinutes = c.lenient(.weatherRefreshMinutes, default: base.weatherRefreshMinutes, report: report)
    }
}

/// Whether the long history (per-minute means kept in a local database) is recorded.
public struct HistoryPreferences: Codable, Equatable, Sendable {
    public var keepHistory: Bool = true

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keepHistory = c.lenient(.keepHistory, default: keepHistory, report: report)
    }
}

/// A tile of the on-screen HUD. Each tile shows one module's live value.
public enum HUDTile: String, Codable, CaseIterable, Sendable {
    case cpu, gpu, memory, temperature, network, power

    /// The module whose snapshot feeds this tile.
    public var module: ModuleID {
        switch self {
        case .cpu: return .cpu
        case .gpu: return .gpu
        case .memory: return .memory
        case .temperature: return .sensors
        case .network: return .network
        case .power: return .sensors
        }
    }
}

/// How the HUD lays its tiles out.
public enum HUDLayout: String, Codable, CaseIterable, Sendable {
    case horizontal, vertical
}

/// The size of the HUD's text. `medium` is the original look.
public enum HUDTextSize: String, Codable, CaseIterable, Sendable {
    case small, medium, large
}

/// The floating HUD: whether it shows, which tiles, how opaque, and where the user left it.
public struct HUDPreferences: Codable, Equatable, Sendable {
    public static let opacityRange: ClosedRange<Double> = 0.4...1.0

    public var enabled: Bool = false
    public var tiles: [HUDTile] = HUDTile.allCases
    /// Clamped to `opacityRange` on decode.
    public var opacity: Double = 0.9
    public var clickThrough: Bool = false
    /// A small history line under or beside each tile's value.
    public var showSparklines: Bool = false
    public var layout: HUDLayout = .horizontal
    public var textSize: HUDTextSize = .medium
    public var originX: Double?
    public var originY: Double?

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.lenient(.enabled, default: enabled, report: report)
        let rawTiles: [HUDTile] = c.lossyArray(.tiles, default: tiles, report: report)
        var seenTiles = Set<HUDTile>()
        tiles = rawTiles.filter { seenTiles.insert($0).inserted }
        if tiles.count != rawTiles.count { report?.repaired = true }
        let rawOpacity: Double = c.lenient(.opacity, default: opacity, report: report)
        opacity = rawOpacity.isFinite
            ? min(max(rawOpacity, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
            : opacity
        clickThrough = c.lenient(.clickThrough, default: clickThrough, report: report)
        showSparklines = c.lenient(.showSparklines, default: showSparklines, report: report)
        layout = c.lenient(.layout, default: layout, report: report)
        textSize = c.lenient(.textSize, default: textSize, report: report)
        originX = c.lenientOptional(.originX, report: report)
        originY = c.lenientOptional(.originY, report: report)
    }
}

/// The two views of the Network popover's ports card.
public enum PortsView: String, Codable, CaseIterable, Sendable {
    case projects
    case ports
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var hasCompletedSetup: Bool = false
    public var sampleIntervalSeconds: TimeInterval = 1.0
    public var openAtLogin: Bool = false
    public var theme: ThemePreferences = ThemePreferences()
    public var units: UnitPreferences = UnitPreferences()
    public var modules: [ModuleConfig] = AppSettings.defaultModules()
    public var worldClocks: [WorldClockCity] = [
        WorldClockCity(name: "UTC", timeZoneIdentifier: "UTC"),
        WorldClockCity(name: "Tokyo", timeZoneIdentifier: "Asia/Tokyo"),
        WorldClockCity(name: "London", timeZoneIdentifier: "Europe/London")
    ]
    public var weatherLocation: WeatherLocationConfig = WeatherLocationConfig()
    public var rules: [RuleDefinition] = AppSettings.defaultRules()
    /// Saved fan preset. Manual fan speeds are kept in memory only and never saved here.
    public var fanPreset: FanPreset = .automatic
    public var history: HistoryPreferences = HistoryPreferences()
    public var hud: HUDPreferences = HUDPreferences()
    /// Whether the Network module may ask api.ipify.org for the public IP address. Off until the
    /// user turns it on, also for configs written before this setting existed.
    public var fetchPublicIP: Bool = false
    /// Whether AtoBar may ask GitHub for the latest release about once a week. Off until the user
    /// turns it on, and only offered when the app was built with an update repository.
    public var checkUpdatesWeekly: Bool = false
    /// When the last update check was attempted, so the weekly check runs at most once per 7 days.
    public var lastUpdateCheck: Date?
    /// Ports pinned to the top of the Network popover's listening-ports card, in the order pinned.
    public var pinnedPorts: [UInt16] = []
    /// What the Network popover's ports card shows.
    public var portsView: PortsView = .projects
    /// Battery control choices. Off until the user turns it on, also for configs written before it existed.
    public var battery: BatteryPreferences = BatteryPreferences()

    public init() {}

    /// Decoding is lenient, so `{}` or another app's JSON would decode to defaults. A profile import
    /// therefore requires a top-level object with at least one key that is specific to AtoBar
    /// settings. `theme`, `units` and `openAtLogin` are left out: other apps use those names too.
    public static func looksLikeProfile(_ object: [String: Any]) -> Bool {
        let distinctive: [CodingKeys] = [
            .hasCompletedSetup, .sampleIntervalSeconds, .modules, .worldClocks, .weatherLocation, .rules
        ]
        return distinctive.contains { object[$0.stringValue] != nil }
    }

    /// Every field falls back to its default when missing or unreadable, so a file written by an older
    /// or newer build never throws away the rest of the user's settings.
    public init(from decoder: Decoder) throws {
        self.init()
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hasCompletedSetup = c.lenient(.hasCompletedSetup, default: hasCompletedSetup, report: report)
        sampleIntervalSeconds = c.lenient(.sampleIntervalSeconds, default: sampleIntervalSeconds, report: report)
        openAtLogin = c.lenient(.openAtLogin, default: openAtLogin, report: report)
        theme = c.lenient(.theme, default: theme, report: report)
        units = c.lenient(.units, default: units, report: report)
        let repaired = Self.repairModules(c.lossyArray(.modules, default: modules, report: report))
        modules = repaired.modules
        if repaired.changed { report?.repaired = true }
        worldClocks = c.lossyArray(.worldClocks, default: worldClocks, report: report)
        weatherLocation = c.lenient(.weatherLocation, default: weatherLocation, report: report)
        rules = c.lossyArray(.rules, default: rules, report: report)
        fanPreset = c.lenient(.fanPreset, default: .automatic, report: report)
        history = c.lenient(.history, default: history, report: report)
        hud = c.lenient(.hud, default: hud, report: report)
        fetchPublicIP = c.lenient(.fetchPublicIP, default: fetchPublicIP, report: report)
        checkUpdatesWeekly = c.lenient(.checkUpdatesWeekly, default: checkUpdatesWeekly, report: report)
        lastUpdateCheck = c.lenientOptional(.lastUpdateCheck, report: report)
        var seenPorts = Set<UInt16>()
        pinnedPorts = c.lossyArray(.pinnedPorts, default: pinnedPorts, report: report)
            .filter { seenPorts.insert($0).inserted }
        portsView = c.lenient(.portsView, default: portsView, report: report)
        battery = c.lenient(.battery, default: battery, report: report)
    }

    /// Keeps the first entry of each module id and appends any module the file lacks, after the
    /// current highest `order`, so every `ModuleID` is present exactly once.
    public static func repairModules(_ modules: [ModuleConfig]) -> (modules: [ModuleConfig], changed: Bool) {
        var seen = Set<ModuleID>()
        var result = modules.filter { seen.insert($0.id).inserted }
        var changed = result.count != modules.count
        var nextOrder = (result.map(\.order).max() ?? -1) + 1
        for var missing in defaultModules() where !seen.contains(missing.id) {
            missing.order = nextOrder
            nextOrder += 1
            result.append(missing)
            changed = true
        }
        return (result, changed)
    }

    /// Defaults aim for a compact combined item (~200pt) that fits beside the notch:
    /// CPU, memory ring, startup-disk usage ring and temperature. Network is still
    /// sampled and reachable from the popover's module switcher, just not shown in
    /// the menubar.
    public static func defaultModules() -> [ModuleConfig] {
        let disks = ModuleConfig(id: .disks, enabled: true, order: 3, displayMode: .pie)
        var network = ModuleConfig(id: .network, enabled: true, order: 4, displayMode: .text)
        network.showInCombined = false
        return [
            ModuleConfig(id: .cpu, enabled: true, order: 0, displayMode: .splitCoreBars),
            ModuleConfig(id: .gpu, enabled: false, order: 1, displayMode: .sparkline),
            ModuleConfig(id: .memory, enabled: true, order: 2, displayMode: .pie),
            disks,
            network,
            ModuleConfig(id: .sensors, enabled: true, order: 5, displayMode: .text),
            // Power and Time are off by default: macOS already shows a battery icon and a clock.
            ModuleConfig(id: .power, enabled: false, order: 6, displayMode: .text),
            ModuleConfig(id: .weather, enabled: false, order: 7, displayMode: .text),
            ModuleConfig(id: .time, enabled: false, order: 8, displayMode: .text)
        ]
    }

    public static func defaultRules() -> [RuleDefinition] {
        [
            RuleDefinition(
                name: "High CPU Sustained",
                enabled: false,
                metric: .cpuUsage,
                op: .above,
                threshold: 90,
                durationSeconds: 30,
                action: .banner,
                targetModule: .cpu
            ),
            RuleDefinition(
                name: "Thermal Fan Curve",
                enabled: false,
                metric: .maxTemperatureCelsius,
                op: .above,
                threshold: 75,
                durationSeconds: 5,
                action: .setFanCurve,
                fanCurve: [
                    FanCurvePoint(temperatureCelsius: 45, rpmPercent: 20),
                    FanCurvePoint(temperatureCelsius: 65, rpmPercent: 50),
                    FanCurvePoint(temperatureCelsius: 85, rpmPercent: 90),
                    FanCurvePoint(temperatureCelsius: 95, rpmPercent: 100)
                ]
            ),
            RuleDefinition(
                name: "Public IP Changed",
                enabled: false,
                metric: .publicIPChanged,
                op: .changed,
                durationSeconds: 0,
                action: .banner,
                targetModule: .network
            )
        ]
    }
}

/// What happened when the config file was read at launch.
public enum SettingsLoadOutcome: Equatable {
    /// No config file yet (first launch).
    case noFile
    /// Read cleanly; missing keys took their defaults.
    case loaded
    /// Read, but something unusable was replaced or dropped. The original was copied to `backup`.
    case repaired(backup: URL)
    /// Not readable at all. The file was moved to `backup` and defaults are in use.
    case unreadable(backup: URL)
    /// The file needed repair or could not be read, and keeping a copy failed. The original stays at
    /// `config.json` and is not overwritten this session.
    case backupFailed
}

public enum ProfileImportError: LocalizedError, Equatable {
    case notAProfile

    public var errorDescription: String? {
        switch self {
        case .notAProfile: return L("This file is not an AtoBar profile.")
        }
    }
}

/// Which files AtoBar opens as settings profiles (Finder double-click, Open With, drop on the Dock icon).
public enum ProfileFile {
    /// `.statbar` profiles from before the rename still open.
    public static let extensions = ["atobar", "statbar"]

    public static func isProfile(_ url: URL) -> Bool {
        url.isFileURL && extensions.contains(url.pathExtension.lowercased())
    }

    /// The profile files among `urls`, in their original order.
    public static func profiles(in urls: [URL]) -> [URL] {
        urls.filter(isProfile)
    }
}

public final class SettingsStore: ObservableObject {
    @Published public var settings: AppSettings {
        didSet {
            save()
        }
    }

    /// Set only when the config file could not be read; shown in Settings until dismissed.
    @Published public var startupNotice: String?

    public let fileURL: URL
    public let loadOutcome: SettingsLoadOutcome
    private let encoder: JSONEncoder
    /// How long after the last change the file is written. Slider drags and typing change
    /// `settings` many times a second; only the last value needs to reach the disk.
    private let saveDelay: TimeInterval
    /// The scheduled write, if a change has not reached the disk yet. Main thread only.
    private var pendingSave: DispatchWorkItem?
    /// Number of times the file was written, so tests can tell one write from many.
    private(set) var writeCount = 0
    /// True when the original file could not be backed up; saving would destroy the only copy.
    private let savingDisabled: Bool

    /// `now` only names backup files, so tests can pin it. `saveDelay` is the debounce for writes.
    public init(fileURL: URL? = nil, now: Date = Date(), fileManager: FileManager = .default, saveDelay: TimeInterval = 0.4) {
        self.saveDelay = saveDelay
        let url = fileURL ?? SettingsStore.defaultConfigURL()
        self.fileURL = url
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        let result = Self.load(from: url, now: now, fileManager: fileManager)
        self.settings = result.settings
        self.loadOutcome = result.outcome
        switch result.outcome {
        case .unreadable(let backup):
            self.startupNotice = LF(
                "AtoBar couldn't read its settings and started with defaults. Your old file was kept as %@.",
                backup.lastPathComponent
            )
            self.savingDisabled = false
        case .backupFailed:
            self.startupNotice = L("AtoBar couldn't keep a copy of your old settings file, so changes won't be saved until you relaunch it.")
            self.savingDisabled = true
        case .noFile, .loaded, .repaired:
            self.savingDisabled = false
        }
    }

    public static func defaultConfigURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("AtoBar", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    private static func load(from url: URL, now: Date, fileManager fm: FileManager) -> (settings: AppSettings, outcome: SettingsLoadOutcome) {
        guard fm.fileExists(atPath: url.path) else { return (AppSettings(), .noFile) }
        let decoder = JSONDecoder()
        let report = SettingsDecodeReport()
        decoder.userInfo[.settingsDecodeReport] = report
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode(AppSettings.self, from: data) else {
            // Keep what the user had: the next save would otherwise overwrite it with defaults.
            let backup = backupURL(for: url, kind: "broken", now: now, fileManager: fm)
            if (try? fm.moveItem(at: url, to: backup)) != nil
                || (try? fm.copyItem(at: url, to: backup)) != nil {
                return (AppSettings(), .unreadable(backup: backup))
            }
            return (AppSettings(), .backupFailed)
        }
        guard report.repaired else { return (decoded, .loaded) }
        let backup = backupURL(for: url, kind: "repaired", now: now, fileManager: fm)
        if (try? fm.copyItem(at: url, to: backup)) != nil {
            return (decoded, .repaired(backup: backup))
        }
        return (decoded, .backupFailed)
    }

    /// `config.<kind>-YYYYMMDD-HHmmss.json` beside the config, with `-2`, `-3`... if that name is taken.
    private static func backupURL(for url: URL, kind: String, now: Date, fileManager fm: FileManager) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let folder = url.deletingLastPathComponent()
        let stem = "config.\(kind)-\(formatter.string(from: now))"
        var candidate = folder.appendingPathComponent(stem + ".json")
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(stem)-\(n).json")
            n += 1
        }
        return candidate
    }

    /// Schedules a write `saveDelay` seconds from now, replacing any write already scheduled, so a
    /// burst of changes ends in one write of the last value. Use `flush()` to write at once.
    public func save() {
        dispatchPrecondition(condition: .onQueue(.main))
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDelay, execute: item)
    }

    /// Writes a change that is still waiting for its delay. Call it before the app exits and
    /// before anything reads the file from disk. Does nothing when nothing is pending.
    public func flush() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let item = pendingSave else { return }
        item.cancel()
        pendingSave = nil
        writeToDisk()
    }

    private func writeToDisk() {
        guard !savingDisabled else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? encoder.encode(settings) {
            try? data.write(to: fileURL, options: .atomic)
            writeCount += 1
        }
    }

    public func exportProfile(to url: URL) throws {
        let data = try encoder.encode(settings)
        try data.write(to: url, options: .atomic)
    }

    /// Opens an exported profile and makes it the current settings. Returns true when some invalid
    /// entries in the file were skipped. Throws `ProfileImportError.notAProfile` for any JSON that is
    /// not an AtoBar profile (see `AppSettings.looksLikeProfile`), leaving settings and `config.json`
    /// untouched. The current `config.json` is copied to `config.before-import-<time>.json` first.
    @discardableResult
    public func importProfile(from url: URL, now: Date = Date()) throws -> Bool {
        let (imported, repaired) = try Self.decodeProfile(at: url)
        let fm = FileManager.default
        // The backup copies the file, so it must hold the latest settings first.
        flush()
        if !savingDisabled, fm.fileExists(atPath: fileURL.path) {
            let backup = Self.backupURL(for: fileURL, kind: "before-import", now: now, fileManager: fm)
            try? fm.copyItem(at: fileURL, to: backup)
        }
        var next = imported
        // A profile never turns battery control on or off, so those choices stay the user's.
        next.battery = imported.battery.imported(over: settings.battery)
        settings = next
        return repaired
    }

    /// Reads and checks a profile exactly as `importProfile` would, without changing anything.
    /// Throws what `importProfile` throws, so a caller can ask for confirmation first.
    public static func validateProfile(at url: URL) throws {
        _ = try decodeProfile(at: url)
    }

    private static func decodeProfile(at url: URL) throws -> (settings: AppSettings, repaired: Bool) {
        let data = try Data(contentsOf: url)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              AppSettings.looksLikeProfile(object) else {
            throw ProfileImportError.notAProfile
        }
        let decoder = JSONDecoder()
        let report = SettingsDecodeReport()
        decoder.userInfo[.settingsDecodeReport] = report
        let imported = try decoder.decode(AppSettings.self, from: data)
        return (imported, report.repaired)
    }

    public func moduleConfig(for id: ModuleID) -> ModuleConfig {
        settings.modules.first(where: { $0.id == id })
            ?? ModuleConfig(id: id, enabled: false, order: 99, displayMode: .text)
    }

    public func updateModule(_ config: ModuleConfig) {
        if let idx = settings.modules.firstIndex(where: { $0.id == config.id }) {
            settings.modules[idx] = config
        } else {
            settings.modules.append(config)
        }
    }

    public func moveModules(fromOffsets: IndexSet, toOffset: Int) {
        var ordered = settings.modules.sorted(by: { $0.order < $1.order })
        let moving = fromOffsets.sorted().map { ordered[$0] }
        for index in fromOffsets.sorted(by: >) {
            ordered.remove(at: index)
        }
        let clampedOffset = min(max(0, toOffset - fromOffsets.filter { $0 < toOffset }.count), ordered.count)
        ordered.insert(contentsOf: moving, at: clampedOffset)
        for i in ordered.indices {
            ordered[i].order = i
        }
        settings.modules = ordered
    }

    public func setOpenAtLogin(_ enabled: Bool) {
        settings.openAtLogin = enabled
        #if os(macOS)
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Registration requires signed app bundle when running outside Xcode.
            }
        }
        #endif
    }
}
