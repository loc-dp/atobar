import Foundation
import SettingsKit

/// The text each HUD tile shows. Pure, so the HUD can compare two results and skip a redraw
/// when nothing the card shows has changed.
extension HUDTile {
    /// The tile's value as text, or "–" when the snapshot has none.
    public func valueText(snapshot: TelemetrySnapshot, units: UnitPreferences) -> String {
        switch self {
        case .cpu:
            return String(format: "%.0f%%", snapshot.cpu.totalPercent)
        case .gpu:
            return String(format: "%.0f%%", snapshot.gpu.utilizationPercent)
        case .memory:
            return String(format: "%.0f%%", snapshot.memory.pressurePercent)
        case .temperature:
            guard let celsius = snapshot.sensors.cpuTemperatureCelsius else { return "–" }
            return StatUnitFormatter.formatTemperature(celsius, unit: units.temperature)
        case .network:
            let down = StatUnitFormatter.formatCompactRate(snapshot.network.downloadBytesPerSec, unit: units.bandwidth)
            let up = StatUnitFormatter.formatCompactRate(snapshot.network.uploadBytesPerSec, unit: units.bandwidth)
            return "↓ \(down) ↑ \(up)"
        case .power:
            // PSTR, the system's total power draw.
            guard let watts = snapshot.sensors.reading(id: "PSTR")?.value else { return "–" }
            return String(format: "%.1f W", watts)
        }
    }

    /// The text of every tile in `tiles`, keyed by tile.
    public static func valueTexts(
        for tiles: [HUDTile], snapshot: TelemetrySnapshot, units: UnitPreferences
    ) -> [HUDTile: String] {
        var texts: [HUDTile: String] = [:]
        for tile in tiles {
            texts[tile] = tile.valueText(snapshot: snapshot, units: units)
        }
        return texts
    }
}
