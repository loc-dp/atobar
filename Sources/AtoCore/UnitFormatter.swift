import Foundation
import SettingsKit

public enum StatUnitFormatter {
    public static func formatTemperature(_ celsius: Double, unit: TemperatureUnit) -> String {
        String(format: "%.0f%@", unit.fromCelsius(celsius), unit.suffix)
    }

    public static func formatBandwidth(_ bytesPerSec: Double, unit: BandwidthUnit) -> String {
        let clamped = max(0, bytesPerSec)
        switch unit {
        case .bytes:
            return formatScaled(value: clamped, base: 1000, units: ["B/s", "KB/s", "MB/s", "GB/s"])
        case .bits:
            return formatScaled(value: clamped * 8.0, base: 1000, units: ["b/s", "Kb/s", "Mb/s", "Gb/s"])
        }
    }

    /// Short rate for the menubar, e.g. "7.1KB", "108MB", "12Mb" (no "/s", no space).
    public static func formatCompactRate(_ bytesPerSec: Double, unit: BandwidthUnit) -> String {
        let clamped = max(0, bytesPerSec)
        switch unit {
        case .bytes:
            return formatCompactScaled(value: clamped, units: ["B", "KB", "MB", "GB"])
        case .bits:
            return formatCompactScaled(value: clamped * 8.0, units: ["b", "Kb", "Mb", "Gb"])
        }
    }

    private static func formatCompactScaled(value: Double, units: [String]) -> String {
        var val = value
        var idx = 0
        while val >= 1000 && idx < units.count - 1 {
            val /= 1000
            idx += 1
        }
        if idx == 0 || val >= 10 {
            return String(format: "%.0f%@", val, units[idx])
        }
        return String(format: "%.1f%@", val, units[idx])
    }

    public static func formatBytes(_ bytes: UInt64, base: CapacityBase) -> String {
        let divisor = base == .si ? 1000.0 : 1024.0
        let units = base == .si ? ["B", "KB", "MB", "GB", "TB"] : ["B", "KiB", "MiB", "GiB", "TiB"]
        return formatScaled(value: Double(bytes), base: divisor, units: units)
    }

    public static func formatWindSpeed(_ kmh: Double, unit: WindSpeedUnit) -> String {
        switch unit {
        case .kmh:
            return String(format: "%.0f km/h", kmh)
        case .mph:
            return String(format: "%.0f mph", kmh * 0.621371)
        case .ms:
            return String(format: "%.1f m/s", kmh / 3.6)
        case .knots:
            return String(format: "%.0f kn", kmh * 0.539957)
        }
    }

    public static func formatPressure(_ hPa: Double, unit: PressureUnit) -> String {
        switch unit {
        case .hPa:
            return String(format: "%.0f hPa", hPa)
        case .mb:
            return String(format: "%.0f mb", hPa)
        case .inHg:
            return String(format: "%.2f inHg", hPa * 0.02953)
        }
    }

    public static func formatDistance(_ km: Double, unit: DistanceUnit) -> String {
        switch unit {
        case .km:
            return String(format: "%.1f km", km)
        case .miles:
            return String(format: "%.1f mi", km * 0.621371)
        }
    }

    public static func formatPrecipitation(_ mm: Double, unit: PrecipitationUnit) -> String {
        switch unit {
        case .mm:
            return String(format: "%.1f mm", mm)
        case .cm:
            return String(format: "%.2f cm", mm / 10.0)
        case .inches:
            return String(format: "%.2f in", mm / 25.4)
        }
    }

    public static func formatMinutes(_ totalMinutes: Int?) -> String {
        guard let mins = totalMinutes, mins >= 0 else { return "--:--" }
        let h = mins / 60
        let m = mins % 60
        return String(format: "%d:%02d", h, m)
    }

    private static func formatScaled(value: Double, base: Double, units: [String]) -> String {
        var val = value
        var idx = 0
        while val >= base && idx < units.count - 1 {
            val /= base
            idx += 1
        }
        if idx == 0 {
            return String(format: "%.0f %@", val, units[idx])
        }
        return String(format: val >= 100 ? "%.0f %@" : "%.1f %@", val, units[idx])
    }
}
