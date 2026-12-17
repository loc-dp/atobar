import Foundation

public enum ModuleID: String, Codable, CaseIterable, Identifiable, Sendable {
    case cpu
    case gpu
    case memory
    case disks
    case network
    case sensors
    case power
    case time
    case weather

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return L("Memory")
        case .disks: return L("Disks")
        case .network: return L("Network")
        case .sensors: return L("Sensors")
        case .power: return L("Power")
        case .time: return L("Time")
        case .weather: return L("Weather")
        }
    }
}

public enum ColorPreset: String, Codable, CaseIterable, Sendable {
    /// Ato Lab brand orange, the default.
    case ato
    case systemAccent
    case mono
    case aqua
    case blue
    case graphite
    case green
    case indigo
    case orange
    case pink
    case purple
    case red
    case yellow
    case custom

    public var rgbHex: UInt32? {
        switch self {
        case .systemAccent, .custom: return nil
        case .ato: return 0xFF5500
        case .mono: return 0xE5E5EA
        case .aqua: return 0x32ADE6
        case .blue: return 0x0A84FF
        case .graphite: return 0x8E8E93
        case .green: return 0x30D158
        case .indigo: return 0x5E5CE6
        case .orange: return 0xFF9F0A
        case .pink: return 0xFF375F
        case .purple: return 0xBF5AF2
        case .red: return 0xFF453A
        case .yellow: return 0xFFD60A
        }
    }
}

public enum FontWeightStyle: String, Codable, CaseIterable, Sendable {
    case light
    case regular
    case semiBold
    case bold
    case condensed
}

public enum FontSizeStyle: String, Codable, CaseIterable, Sendable {
    case small
    case large
}

public enum GraphDisplayMode: String, Codable, CaseIterable, Sendable {
    case stacked
    case opposed
    case centered
    case sparkline
    case bars
    case splitCoreBars
    case pie
    case text
    case analog
    case fuzzy
    /// Number only, no graph or ring. Used where `.text` already means something else (disk speed,
    /// battery icon and percentage).
    case percentage
}

public enum TemperatureUnit: String, Codable, CaseIterable, Sendable {
    case celsius
    case fahrenheit
    case kelvin

    /// Converts a Celsius value (how every temperature is stored) into this unit.
    public func fromCelsius(_ celsius: Double) -> Double {
        switch self {
        case .celsius: return celsius
        case .fahrenheit: return celsius * 9.0 / 5.0 + 32.0
        case .kelvin: return celsius + 273.15
        }
    }

    /// Converts a value the user entered in this unit back to Celsius for storing.
    public func toCelsius(_ value: Double) -> Double {
        switch self {
        case .celsius: return value
        case .fahrenheit: return (value - 32.0) * 5.0 / 9.0
        case .kelvin: return value - 273.15
        }
    }

    /// The unit symbol alone, for a field label: "°C", "°F" or "K".
    public var symbol: String {
        switch self {
        case .celsius: return "°C"
        case .fahrenheit: return "°F"
        case .kelvin: return "K"
        }
    }

    /// The text that follows a number: the symbol, with a space before "K" ("80°C", "353 K").
    public var suffix: String { self == .kelvin ? " K" : symbol }
}

public enum BandwidthUnit: String, Codable, CaseIterable, Sendable {
    case bytes
    case bits
}

public enum CapacityBase: String, Codable, CaseIterable, Sendable {
    case si
    case binary
}

public enum WindSpeedUnit: String, Codable, CaseIterable, Sendable {
    case kmh
    case mph
    case ms
    case knots
}

public enum PressureUnit: String, Codable, CaseIterable, Sendable {
    case hPa
    case mb
    case inHg
}

public enum DistanceUnit: String, Codable, CaseIterable, Sendable {
    case km
    case miles
}

public enum PrecipitationUnit: String, Codable, CaseIterable, Sendable {
    case mm
    case cm
    case inches
}

public enum TimeFormatPreference: String, Codable, CaseIterable, Sendable {
    case automatic
    case twelveHour
    case twentyFourHour
}

public enum SensorDetailMode: String, Codable, CaseIterable, Sendable {
    case simple
    case detailed
}

public enum WeatherMenubarStyle: String, Codable, CaseIterable, Sendable {
    case short
    case long
}

/// Which number the memory module shows in the menu bar.
public enum MemoryMenubarValue: String, Codable, CaseIterable, Sendable {
    /// Kernel memory pressure. macOS keeps RAM full of cache, so this is the meaningful default.
    case pressure
    case usedPercent
    case usedBytes
}

/// Which number the power module shows in the menu bar.
public enum PowerMenubarValue: String, Codable, CaseIterable, Sendable {
    case percent
    /// The battery's power: negative while it discharges.
    case watts
    /// The charge, and the limit it is held to while battery control holds one.
    case percentAndLimit
}

/// Which temperature the sensors module shows in the menu bar.
public enum MenubarTemperatureSource: String, Codable, CaseIterable, Sendable {
    case cpuAverage
    case hottest
    case gpu
    case ssd
}

public struct UnitPreferences: Codable, Equatable, Sendable {
    public var temperature: TemperatureUnit = .celsius
    public var bandwidth: BandwidthUnit = .bytes
    public var capacity: CapacityBase = .si
    public var wind: WindSpeedUnit = .kmh
    public var pressure: PressureUnit = .hPa
    public var distance: DistanceUnit = .km
    public var precipitation: PrecipitationUnit = .mm
    public var timeFormat: TimeFormatPreference = .twentyFourHour

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        temperature = c.lenient(.temperature, default: temperature, report: report)
        bandwidth = c.lenient(.bandwidth, default: bandwidth, report: report)
        capacity = c.lenient(.capacity, default: capacity, report: report)
        wind = c.lenient(.wind, default: wind, report: report)
        pressure = c.lenient(.pressure, default: pressure, report: report)
        distance = c.lenient(.distance, default: distance, report: report)
        precipitation = c.lenient(.precipitation, default: precipitation, report: report)
        timeFormat = c.lenient(.timeFormat, default: timeFormat, report: report)
    }
}

public struct ThemePreferences: Codable, Equatable, Sendable {
    public var colorPreset: ColorPreset = .ato
    public var customHexColor: UInt32 = 0x0A84FF
    public var secondaryHexColor: UInt32 = 0x30D158
    public var fontWeight: FontWeightStyle = .regular
    public var fontSize: FontSizeStyle = .small
    /// On by default: separate items rarely fit beside the notch on MacBooks.
    public var combinedMode: Bool = true

    public init() {}

    public init(from decoder: Decoder) throws {
        self.init()
        let report = decoder.settingsDecodeReport
        let c = try decoder.container(keyedBy: CodingKeys.self)
        colorPreset = c.lenient(.colorPreset, default: colorPreset, report: report)
        customHexColor = c.lenient(.customHexColor, default: customHexColor, report: report)
        secondaryHexColor = c.lenient(.secondaryHexColor, default: secondaryHexColor, report: report)
        fontWeight = c.lenient(.fontWeight, default: fontWeight, report: report)
        fontSize = c.lenient(.fontSize, default: fontSize, report: report)
        combinedMode = c.lenient(.combinedMode, default: combinedMode, report: report)
    }
}
