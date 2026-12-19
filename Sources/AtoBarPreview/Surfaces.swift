import AppKit
import AtoCore
import AtoDemo
import MenuUI
import MenubarKit
import RulesKit
import SettingsKit
import SwiftUI
import TimeWeatherKit

/// The data a render reads: fixed demo data, or a few seconds of this Mac's readings.
@MainActor
final class RenderEnvironment {
    let store: SettingsStore
    let telemetry: TelemetryCoordinator
    let weather: WeatherService
    let calendar: TimeCalendarService
    /// Nil in live renders: the Fans card and Settings show read-only fans.
    let fanMode: FanModeController?
    /// Nil unless a demo scene was chosen: the Power popover then has no Charging card.
    let battery: BatteryController?
    let isDemo: Bool
    private let configURL: URL
    private let batteryMarkerURL: URL

    private init(
        store: SettingsStore, telemetry: TelemetryCoordinator, weather: WeatherService,
        calendar: TimeCalendarService, fanMode: FanModeController?, battery: BatteryController?, isDemo: Bool,
        configURL: URL, batteryMarkerURL: URL = DemoBatteryControl.temporaryMarkerURL()
    ) {
        self.store = store
        self.telemetry = telemetry
        self.weather = weather
        self.calendar = calendar
        self.fanMode = fanMode
        self.battery = battery
        self.isDemo = isDemo
        self.configURL = configURL
        self.batteryMarkerURL = batteryMarkerURL
    }

    /// A throwaway settings file, so the user's real config is never touched.
    private static func throwawayStore() -> (SettingsStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("atobar-preview-\(UUID().uuidString).json")
        return (SettingsStore(fileURL: url), url)
    }

    /// Fixed data only: nothing is sampled, fetched or asked for, and no reading comes from this Mac.
    static func demo(battery scene: DemoBatteryScene? = nil) -> RenderEnvironment {
        clearOwnDefaults()
        MachineInfo.override = MachineInfo(modelName: "MacBook Pro", chipName: "Apple M3 Pro", macOSVersion: "15.2")
        AppClock.override = DemoClock.now
        NSTimeZone.default = DemoClock.timeZone

        let (store, configURL) = throwawayStore()
        var settings = store.settings
        for i in settings.modules.indices { settings.modules[i].enabled = true }
        // The demo weather is Hanoi's, so sunrise and sunset in the Time popover are too.
        settings.weatherLocation = WeatherLocationConfig(cityName: "Hanoi", latitude: 21.0285, longitude: 105.8542)
        settings.fanPreset = .balanced
        store.settings = settings

        let telemetry = TelemetryCoordinator(settingsStore: store, historyStore: DemoHistoryStore(battery: scene))
        var demo = DemoTelemetry.snapshot()
        if let scene {
            demo.battery = DemoBatteryControl.sample(for: scene, from: demo.battery)
            demo.sensors = DemoBatteryControl.sensors(for: scene, from: demo.sensors)
            // One helper does both, so the fans cannot be controlled without it either.
            if scene == .needsHelper { demo.sensors.fanControlAvailable = false }
        }
        telemetry.loadDemo(snapshot: demo, histories: DemoTelemetry.histories(), live: DemoTelemetry.liveHistory(battery: scene))
        let fanMode = FanModeController(
            fanControl: DemoFanControl(isAvailable: demo.sensors.fanControlAvailable), initialPreset: .balanced,
            onPresetChosen: { _ in }, now: { AppClock.now }
        )
        // One tick so the Fans card shows the preset driving the fans (the demo controller writes nothing).
        fanMode.tick(snapshot: telemetry.snapshot, ruleDemandPercent: nil)
        let snapshot = telemetry.snapshot
        let apps = (snapshot.cpu.topProcesses + snapshot.memory.topProcesses + snapshot.disk.topProcesses)
            .compactMap { group in group.bundlePath.map { (group.primaryPID, $0) } }
        MarketingPreviews.useProcessIcons(bundlePaths: Dictionary(apps, uniquingKeysWith: { first, _ in first }))
        let markerURL = DemoBatteryControl.temporaryMarkerURL()
        let battery = scene.flatMap { Self.battery(in: $0, store, markerURL) }
        // As in the app: the Sensors surfaces show the same helper as the battery ones.
        if let battery { FanHelperInstallController.shared.follow(battery) }
        return RenderEnvironment(
            store: store, telemetry: telemetry, weather: DemoServices.weather(), calendar: DemoServices.calendar(),
            fanMode: fanMode, battery: battery, isDemo: true,
            configURL: configURL, batteryMarkerURL: markerURL
        )
    }

    /// Samples this Mac with the real samplers for `seconds`. Weather and calendar stay empty.
    static func live(sampleSeconds seconds: TimeInterval) -> RenderEnvironment {
        let (store, configURL) = throwawayStore()
        let telemetry = TelemetryCoordinator(settingsStore: store, historyStore: nil)
        var settings = store.settings
        for i in settings.modules.indices where settings.modules[i].id != .weather {
            settings.modules[i].enabled = true
        }
        store.settings = settings
        telemetry.start()
        print("sampling for \(Int(seconds)) seconds…")
        Capture.settle(seconds)
        return RenderEnvironment(
            store: store, telemetry: telemetry, weather: WeatherService(), calendar: TimeCalendarService(),
            fanMode: nil, battery: nil, isDemo: false, configURL: configURL
        )
    }

    /// The controller needs the main run loop to get into its scene.
    private static func battery(
        in scene: DemoBatteryScene, _ store: SettingsStore, _ markerURL: URL
    ) -> BatteryController? {
        var controller: BatteryController?
        Task {
            controller = await DemoBatteryControl.controller(for: scene, settingsStore: store, markerURL: markerURL)
        }
        Capture.wait(timeout: 10) { controller != nil }
        return controller
    }

    func tearDown() {
        telemetry.stop()
        try? FileManager.default.removeItem(at: configURL)
        try? FileManager.default.removeItem(at: batteryMarkerURL)
    }

    /// Empties this renderer's own `UserDefaults` domain (the chart range and anything a view
    /// stored), so a render never depends on an earlier one. Never the AtoBar app's domain.
    private static func clearOwnDefaults() {
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        guard domain != "app.atolab.bar" else { return }
        UserDefaults.standard.removePersistentDomain(forName: domain)
    }
}

/// One rendered image, drawn once per theme.
struct Shot {
    let name: String
    let kind: ShotKind
    let render: @MainActor (_ dark: Bool, _ url: URL) throws -> Void
}

/// Every surface the renderer draws, in manifest order.
@MainActor
struct Surfaces {
    let env: RenderEnvironment
    /// Windows are drawn offscreen instead of captured from the screen.
    var drawsWindows = false

    /// The shots a live render keeps: the ones that read nothing private beyond this Mac's readings.
    static let liveNames: Set<String> = [
        "menubar-all", "menubar-compact", "menubar-variants",
        "popover-cpu", "popover-memory", "popover-disks", "popover-network", "popover-sensors", "popover-power",
        "settings-general", "settings-menubar", "settings-appearance", "settings-sensors", "settings-alerts", "settings-about",
        "setup-0", "setup-1", "setup-2", "setup-3"
    ]

    var shots: [Shot] {
        env.isDemo ? allShots : allShots.filter { Self.liveNames.contains($0.name) }
    }

    private var allShots: [Shot] {
        var shots: [Shot] = [
            Shot(name: "menubar-all", kind: .menubar) { try menubar([enabledModules], spacing: 8, dark: $0, to: $1) },
            Shot(name: "menubar-compact", kind: .menubar) {
                try menubar([compactModules], spacing: 3, separators: true, dark: $0, to: $1)
            },
            Shot(name: "menubar-variants", kind: .menubar) { try menubar([variantModules], spacing: 8, dark: $0, to: $1) },
            Shot(name: "menubar-themes", kind: .menubar) { dark, url in
                let presets: [ColorPreset] = [.ato, .blue, .green, .purple, .pink, .mono]
                try menubar(presets.map { _ in compactModules }, themes: presets, spacing: 8, dark: dark, to: url)
            }
        ]
        for id in ModuleID.allCases {
            shots.append(Shot(name: "popover-\(id.rawValue)", kind: .popover) { try popover(id, dark: $0, to: $1) })
        }
        shots += [
            Shot(name: "popover-cpu-processes", kind: .popover) { try popover(.cpu, scroll: 1, dark: $0, to: $1) },
            Shot(name: "popover-network-ports", kind: .popover) { try popover(.network, scroll: 0.58, dark: $0, to: $1) },
            Shot(name: "popover-sensors-fans", kind: .popover) { try popover(.sensors, scroll: 0.3, dark: $0, to: $1) }
        ]
        for (label, range) in [("1h", HistoryRange.hour), ("24h", .day), ("7d", .week), ("30d", .month)] {
            shots.append(Shot(name: "history-cpu-\(label)", kind: .popover) { try popover(.cpu, range: range, dark: $0, to: $1) })
        }
        if env.battery != nil {
            // The day shows the charge limit's dashed line, which only a battery scene has. The Charging card
            // pushes the cards below the chart out of the first screen, so the Devices card needs its own scroll.
            shots += [
                Shot(name: "popover-power-24h", kind: .popover) { try popover(.power, range: .day, dark: $0, to: $1) },
                Shot(name: "popover-power-devices", kind: .popover) { try popover(.power, scroll: 1, dark: $0, to: $1) }
            ]
        }
        shots += [
            Shot(name: "hud-grid", kind: .panel) { try hud(.horizontal, dark: $0, to: $1) },
            Shot(name: "hud-list", kind: .panel) { try hud(.vertical, dark: $0, to: $1) },
            Shot(name: "fan-curve-editor", kind: .panel) { try fanCurveEditor(dark: $0, to: $1) }
        ]
        var panes = ["general", "menubar", "appearance", "sensors", "alerts", "about"]
        if env.battery != nil { panes.insert("battery", at: 4) }
        for pane in panes {
            shots.append(Shot(name: "settings-\(pane)", kind: .window) { dark, url in
                try window(
                    PreferencesView(
                        settingsStore: env.store, telemetry: env.telemetry, initialPane: pane, fanMode: env.fanMode,
                        battery: env.battery
                    ),
                    size: NSSize(width: 820, height: 600), dark: dark, to: url
                )
            })
        }
        for step in 0...3 {
            shots.append(Shot(name: "setup-\(step)", kind: .window) { dark, url in
                try window(
                    SetupWizardView(settingsStore: env.store, telemetry: env.telemetry, initialStep: step, onComplete: {}),
                    size: NSSize(width: 600, height: 500), dark: dark, to: url
                )
            })
        }
        return shots
    }

    private func window<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL) throws {
        if drawsWindows {
            try Capture.drawnWindow(view, size: size, dark: dark, to: url)
        } else {
            try Capture.window(view, size: size, dark: dark, to: url)
        }
    }

    // MARK: - Menu bar

    private var enabledModules: [ModuleConfig] {
        env.store.settings.modules.filter(\.enabled).sorted { $0.order < $1.order }
    }

    /// The default combined item's modules.
    private var compactModules: [ModuleConfig] {
        AppSettings.defaultModules().filter { $0.enabled && $0.showInCombined }
    }

    /// Non-default menu bar readings, one item each.
    private var variantModules: [ModuleConfig] {
        func variant(_ id: ModuleID, _ change: (inout ModuleConfig) -> Void) -> ModuleConfig {
            var config = env.store.moduleConfig(for: id)
            change(&config)
            return config
        }
        return [
            variant(.disks) { $0.displayMode = .percentage },
            variant(.memory) { $0.displayMode = .pie; $0.memoryValue = .usedPercent },
            variant(.memory) { $0.displayMode = .text; $0.memoryValue = .usedBytes },
            variant(.sensors) { $0.menubarTemperature = .hottest },
            variant(.sensors) { $0.menubarTemperature = .ssd },
            variant(.power) { $0.displayMode = .percentage; $0.showBatteryTime = true },
            variant(.power) { $0.showBatteryTime = true },
            variant(.power) { $0.displayMode = .percentage; $0.powerValue = .watts },
            variant(.power) { $0.powerValue = .watts },
            variant(.power) { $0.displayMode = .percentage; $0.powerValue = .percentAndLimit },
            variant(.power) { $0.powerValue = .percentAndLimit },
            variant(.weather) { $0.enabled = true }
        ]
    }

    private func moduleView(_ config: ModuleConfig, theme: ThemePreferences) -> MetricRenderView {
        let units = env.store.settings.units
        let view = MetricRenderView(moduleID: config.id, config: config, theme: theme, units: units)
        let (primary, secondary) = env.telemetry.menubarHistories(for: config)
        view.update(
            config: config,
            theme: theme,
            units: units,
            snapshot: env.telemetry.snapshot,
            primaryHistory: primary,
            secondaryHistory: secondary,
            weather: env.weather.current,
            weatherStatus: env.weather.locationStatus
        )
        return view
    }

    /// One menu bar strip per row (each in its own theme, or the settings' theme), laid out the way
    /// the menu bar would, stacked top to bottom on a transparent backdrop.
    private func menubar(
        _ rows: [[ModuleConfig]], themes: [ColorPreset]? = nil, spacing: CGFloat, separators: Bool = false,
        dark: Bool, to url: URL
    ) throws {
        let rowHeight: CGFloat = 24
        let rowGap: CGFloat = 6
        let strips: [[NSView]] = rows.enumerated().map { index, modules in
            var theme = env.store.settings.theme
            if let themes { theme.colorPreset = themes[index] }
            var views: [NSView] = []
            for (i, module) in modules.enumerated() {
                if separators && i > 0 { views.append(MenubarSeparatorView(frame: .zero)) }
                views.append(moduleView(module, theme: theme))
            }
            return views
        }
        let width = strips.map { $0.reduce(CGFloat(16)) { $0 + $1.frame.width + spacing } }.max() ?? 0
        let height = CGFloat(rows.count) * rowHeight + CGFloat(max(0, rows.count - 1)) * rowGap
        // Clear, so the site draws its own translucent menu bar material under the items.
        let backdrop = BackdropView(frame: NSRect(x: 0, y: 0, width: ceil(width), height: height), color: .clear)
        backdrop.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        for (row, views) in strips.enumerated() {
            let y = height - CGFloat(row + 1) * rowHeight - CGFloat(row) * rowGap
            var x: CGFloat = 8
            for view in views {
                view.setFrameOrigin(NSPoint(x: x, y: y + 1))
                backdrop.addSubview(view)
                x += view.frame.width + spacing
            }
        }
        try Capture.offscreen(backdrop, to: url)
    }

    // MARK: - Popovers

    /// A module's popover with its charts on `range`. `scroll` moves its scrolling content
    /// (0 = top, 1 = bottom) to show a card further down.
    private func popover(
        _ id: ModuleID, range: HistoryRange = .minute, scroll: CGFloat? = nil, dark: Bool, to url: URL
    ) throws {
        UserDefaults.standard.set(range.rawValue, forKey: MarketingPreviews.historyRangeKey)
        let root = ModulePopoverRoot(
            moduleID: id,
            telemetry: env.telemetry,
            settingsStore: env.store,
            timeCalendar: env.calendar,
            weatherService: env.weather,
            fanMode: env.fanMode,
            battery: env.battery,
            onOpenPreferences: {}
        )
        var loaded = true
        // Clear, rectangular and unrounded: in the app the popover is a translucent material, so
        // the site draws that material (rounded, blurred wallpaper, shadow) behind the capture.
        try Capture.hosted(root, dark: dark, backdrop: .clear, to: url) { hosting in
            if range.isPersistent {
                // The stored windows are read in the background once the chart asks for them.
                loaded = Capture.wait(timeout: 10) { env.telemetry.longHistory.loadedAt(range: range) != nil }
                Capture.settle(0.3)
            }
            if let scroll { Capture.scroll(hosting, to: scroll) }
        }
        UserDefaults.standard.removeObject(forKey: MarketingPreviews.historyRangeKey)
        if !loaded { throw CaptureError.timeout("\(range.rawValue) history for \(url.lastPathComponent)") }
    }

    // MARK: - Panels

    private func hud(_ layout: HUDLayout, dark: Bool, to url: URL) throws {
        let tiles = HUDTile.allCases
        let values = HUDTile.valueTexts(for: tiles, snapshot: env.telemetry.snapshot, units: env.store.settings.units)
        let series = Dictionary(uniqueKeysWithValues: tiles.map { ($0, $0.sparklineSeries(from: env.telemetry.history)) })
        let card = MarketingPreviews.hud(layout: layout, tiles: tiles, values: values, series: series)
        // Clear around the card's rounded corners, so the site can float it on its wallpaper.
        try Capture.hosted(card, dark: dark, backdrop: .clear, padding: 8, to: url)
    }

    private func fanCurveEditor(dark: Bool, to url: URL) throws {
        let sensors = env.telemetry.snapshot.sensors
        let rpms = sensors.fans.map(\.currentRPM)
        let editor = MarketingPreviews.fanCurveEditor(
            points: [
                FanCurvePoint(temperatureCelsius: 45, rpmPercent: 20),
                FanCurvePoint(temperatureCelsius: 60, rpmPercent: 40),
                FanCurvePoint(temperatureCelsius: 75, rpmPercent: 70),
                FanCurvePoint(temperatureCelsius: 90, rpmPercent: 100)
            ],
            unit: env.store.settings.units.temperature,
            currentTemperatureCelsius: sensors.cpuTemperatureCelsius ?? 55,
            currentRPM: rpms.isEmpty ? 0 : rpms.reduce(0, +) / Double(rpms.count)
        )
        // Clear, like the popovers: the site draws the panel material behind it.
        try Capture.hosted(editor.frame(width: 400).padding(16), dark: dark, backdrop: .clear, to: url)
    }
}
