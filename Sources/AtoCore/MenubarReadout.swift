import Foundation
import SettingsKit

/// The numbers a menu bar item shows for the choices in its module settings. Pure, so the menu
/// bar, the live preview and tests read the same values.
public enum MenubarReadout {
    /// Ring fill, 0...1. A byte count fills the ring by how full RAM is.
    public static func memoryFraction(_ memory: MemorySample, value: MemoryMenubarValue) -> Double {
        let percent = value == .pressure ? memory.pressurePercent : memory.usedPercent
        return min(1, max(0, percent / 100))
    }

    public static func memoryText(_ memory: MemorySample, value: MemoryMenubarValue, base: CapacityBase) -> String {
        switch value {
        case .pressure: return String(format: "%.0f%%", memory.pressurePercent)
        case .usedPercent: return String(format: "%.0f%%", memory.usedPercent)
        case .usedBytes: return StatUnitFormatter.formatBytes(memory.usedBytes, base: base)
        }
    }

    /// Widest text the reading can take, so the item does not change width as the value moves.
    public static func memoryTemplate(value: MemoryMenubarValue, base: CapacityBase) -> String {
        switch value {
        case .pressure, .usedPercent: return "100%"
        case .usedBytes: return base == .si ? "99.9 GB" : "99.9 GiB"
        }
    }

    /// Nil when the Mac has no such sensor or it has not been read yet.
    public static func temperature(_ sensors: SensorsSample, source: MenubarTemperatureSource) -> Double? {
        switch source {
        case .cpuAverage:
            for id in ["group.cpu.p", "group.cpu", "group.cpu.e", SensorsSample.hottestSensorID] {
                if let reading = sensors.reading(id: id) { return reading.value }
            }
            return sensors.maxTemperatureCelsius
        case .hottest:
            return sensors.maxTemperatureCelsius
        case .gpu:
            return sensors.reading(id: "group.gpu")?.value
        case .ssd:
            return sensors.reading(id: "group.ssd")?.value
        }
    }

    /// The temperature a fan curve rule follows. Nil when that sensor has no reading, so a curve
    /// on an absent GPU sensor asks for nothing and the fans stay automatic.
    public static func temperature(_ sensors: SensorsSample, fanCurveSensor: FanCurveSensor) -> Double? {
        switch fanCurveSensor {
        case .hottest: return temperature(sensors, source: .hottest)
        case .cpu: return temperature(sensors, source: .cpuAverage)
        case .gpu: return temperature(sensors, source: .gpu)
        }
    }

    public static func temperatureLabel(_ source: MenubarTemperatureSource) -> String {
        switch source {
        case .cpuAverage: return "TEMP"
        case .hottest: return "HOT"
        case .gpu: return "GPU"
        case .ssd: return "SSD"
        }
    }

    /// The startup volume, or the first volume when "/" is not listed.
    public static func startupVolume(_ disk: DiskSample) -> DiskVolumeStat? {
        disk.volumes.first { $0.mountPath == "/" } ?? disk.volumes.first
    }

    /// "h:mm" to empty or to full, "--:--" while macOS is still estimating, nil when there is no
    /// time to show (no battery, full, or on power without charging).
    public static func batteryTimeText(_ battery: BatterySample) -> String? {
        guard battery.hasBattery else { return nil }
        // The state and minutes may still be those of the charge before the cut: only a battery
        // state with a known time is about the battery now, and the rest has no time to show.
        if battery.adapterPausedByAtoBar {
            guard battery.state == .draining, battery.timeRemainingMinutes != nil else { return nil }
            return StatUnitFormatter.formatMinutes(battery.timeRemainingMinutes)
        }
        switch battery.state {
        case .draining, .charging: return StatUnitFormatter.formatMinutes(battery.timeRemainingMinutes)
        case .charged, .paused, .unknown: return nil
        }
    }

    /// Battery power with one decimal, signed with a true minus (U+2212) while it flows out of the battery.
    /// "-- W" while it is unreadable: no estimate stands in for a missing sensor.
    public static func batteryWattsText(_ watts: Double?) -> String {
        guard let watts, watts.isFinite else { return "-- W" }
        let text = String(format: "%.1f", abs(watts))
        // A battery at rest reads a few milliwatts either way: it shows "0.0 W", never "−0.0 W".
        let isZero = Double(text) == 0
        return (watts < 0 && !isZero ? "\u{2212}" : "") + text + " W"
    }

    /// "/80%": the limit alone, to draw beside a battery icon that already holds the percentage. Nil when
    /// no limit is in force.
    public static func batteryLimitSuffix(_ battery: BatterySample) -> String? {
        battery.chargeLimit.map { "/\($0)%" }
    }

    /// The text for the Power item. `.percentAndLimit` shows the percentage alone while no limit is in force.
    public static func batteryValueText(_ battery: BatterySample, value: PowerMenubarValue) -> String {
        let percent = String(format: "%.0f", min(100, max(0, battery.chargePercent)))
        switch value {
        case .percent: return "\(percent)%"
        case .watts: return batteryWattsText(battery.batteryWatts)
        case .percentAndLimit: return "\(percent)\(batteryLimitSuffix(battery) ?? "%")"
        }
    }
}
