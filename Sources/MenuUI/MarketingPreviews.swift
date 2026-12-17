import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Marketing and preview renders only: public entry points for views that are internal to MenuUI,
/// filled from given values instead of live telemetry.
@MainActor
public enum MarketingPreviews {
    /// The `UserDefaults` key the popover charts' range picker stores its `HistoryRange` raw value under.
    public static let historyRangeKey = HistoryRangeStorage.key

    /// Process rows show the app at each bundle path for its PID instead of looking the PID up on
    /// this Mac, whose processes are unrelated to the demo's; any other PID shows the plain
    /// executable icon. The icon is the bundle's own icon file, without the badges Finder adds
    /// (for example to an app this macOS cannot open); a missing bundle shows the generic app icon.
    /// Rows that name a bundle path (listening ports) get the same icons by path.
    public static func useProcessIcons(bundlePaths: [Int32: String]) {
        func icon(_ path: String) -> NSImage {
            guard let bundle = Bundle(path: path),
                  let file = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
                  let icon = bundle.image(forResource: file)
            else { return ProcessIconCache.genericAppIcon }
            return icon
        }
        let byPath = Dictionary(bundlePaths.values.map { ($0, icon($0)) }, uniquingKeysWith: { first, _ in first })
        ProcessIconCache.fixedBundleIcons = byPath
        ProcessIconCache.fixedIcons = bundlePaths.mapValues { byPath[$0] ?? ProcessIconCache.genericAppIcon }
    }

    /// The floating HUD card. A tile with a series draws a sparkline; `values` holds each tile's text.
    public static func hud(
        layout: HUDLayout, tiles: [HUDTile], values: [HUDTile: String], series: [HUDTile: [Double]]
    ) -> AnyView {
        let model = HUDViewModel()
        model.tiles = tiles
        model.values = values
        model.layout = layout
        model.opacity = 1
        model.showsSparklines = !series.isEmpty
        model.series = series
        return AnyView(HUDView(model: model))
    }

    /// The custom fan curve editor, as a rule shows it, with a live temperature and fan speed.
    public static func fanCurveEditor(
        points: [FanCurvePoint], unit: TemperatureUnit, currentTemperatureCelsius: Double, currentRPM: Double
    ) -> AnyView {
        AnyView(FanCurveEditorPreview(
            points: points, unit: unit, temperature: currentTemperatureCelsius, rpm: currentRPM
        ))
    }
}

/// Holds the points the editor binds to.
private struct FanCurveEditorPreview: View {
    @State var points: [FanCurvePoint]
    let unit: TemperatureUnit
    let temperature: Double
    let rpm: Double

    var body: some View {
        FanCurveEditorView(
            points: $points, temperatureUnit: unit, currentTemperatureCelsius: temperature, currentRPM: rpm
        )
        .tint(AtoBrand.accent)
    }
}
#endif
