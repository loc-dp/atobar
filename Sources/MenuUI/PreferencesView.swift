import Foundation
import MenubarKit
import RulesKit
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Asks an open Settings window to show a pane. A window that is not open starts on the pane through
/// `initialPane` instead.
public final class PreferencesNavigation: ObservableObject {
    public struct Request: Equatable {
        /// Counts the requests, so that asking for the same pane again after the user left it is heard.
        let number: Int
        /// A pane's raw value, as `initialPane` takes it.
        let pane: String
    }

    @Published public private(set) var request: Request?

    public init() {}

    public func show(_ pane: String) {
        request = Request(number: (request?.number ?? 0) + 1, pane: pane)
    }
}

/// Settings window laid out like System Settings: a sidebar of colored icons and
/// grouped forms. The Menu Bar and Appearance panes show the real menubar
/// renderer with live data, so every change is visible immediately.
public struct PreferencesView: View {
    @ObservedObject public var settingsStore: SettingsStore
    /// Not observed here: only the panes that show live numbers (Sensors, About, the
    /// menu bar preview) observe it, so the rest of the form is not rebuilt every second.
    public let telemetry: TelemetryCoordinator
    /// The fans' single owner; nil hides the "return to automatic" button (preview renderer).
    public let fanMode: FanModeController?
    /// The battery's single owner; nil in live previews, which then have no Battery pane.
    public let battery: BatteryController?
    public var onRunSetup: () -> Void
    @ObservedObject private var navigation: PreferencesNavigation
    @State private var selection: PreferencesPane? = .general

    /// `initialPane` is a pane's raw value (e.g. "menubar"); used by the preview renderer.
    public init(
        settingsStore: SettingsStore,
        telemetry: TelemetryCoordinator,
        initialPane: String? = nil,
        fanMode: FanModeController? = nil,
        battery: BatteryController? = nil,
        navigation: PreferencesNavigation = PreferencesNavigation(),
        onRunSetup: @escaping () -> Void = {}
    ) {
        self.settingsStore = settingsStore
        self.telemetry = telemetry
        self.fanMode = fanMode
        self.battery = battery
        self.navigation = navigation
        self.onRunSetup = onRunSetup
        _selection = State(initialValue: initialPane.flatMap(PreferencesPane.init(rawValue:)) ?? .general)
    }

    public static let paneIDs = PreferencesPane.allCases.map(\.rawValue)

    public var body: some View {
        unbranded.tint(AtoBrand.accent)
    }

    /// There is nothing to set for a battery that nobody controls.
    private var panes: [PreferencesPane] { PreferencesPane.available(hasBattery: battery != nil) }

    @ViewBuilder private var unbranded: some View {
        NavigationSplitView {
            List(panes, selection: $selection) { pane in
                HStack(spacing: 9) {
                    SettingsIcon(symbol: pane.symbol, tint: pane.tint)
                    Text(L(pane.title))
                }
                .padding(.vertical, 1)
                .tag(pane)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
        } detail: {
            Group {
                switch selection ?? .general {
                case .general: GeneralPane(settingsStore: settingsStore, telemetry: telemetry, onRunSetup: onRunSetup)
                case .menubar: MenubarPane(settingsStore: settingsStore, telemetry: telemetry)
                case .appearance: AppearancePane(settingsStore: settingsStore, telemetry: telemetry)
                case .units: UnitsPane(settingsStore: settingsStore)
                case .sensors: SensorsPane(
                    settingsStore: settingsStore, telemetry: telemetry, fanMode: fanMode, battery: battery,
                    openRules: { selection = .alerts }
                )
                case .battery:
                    if let battery {
                        BatteryPane(
                            battery: battery, settingsStore: settingsStore, installer: .shared, telemetry: telemetry,
                            fanMode: fanMode
                        )
                    }
                case .alerts: AlertsPane(settingsStore: settingsStore, telemetry: telemetry)
                case .timeWeather: TimeWeatherPane(settingsStore: settingsStore)
                case .backup: BackupPane(settingsStore: settingsStore, recorder: telemetry.longHistory)
                case .about: AboutPane(settingsStore: settingsStore, telemetry: telemetry)
                }
            }
            .navigationTitle(L((selection ?? .general).title))
        }
        .frame(minWidth: 780, minHeight: 560)
        .onReceive(navigation.$request) { request in
            if let pane = PreferencesPane.requested(request, hasBattery: battery != nil) { selection = pane }
        }
    }
}

enum PreferencesPane: String, CaseIterable, Identifiable {
    case general, menubar, appearance, units, sensors, battery, alerts, timeWeather, backup, about

    var id: String { rawValue }

    /// The panes of a window: there is nothing to set for a battery that nobody controls.
    static func available(hasBattery: Bool) -> [PreferencesPane] {
        allCases.filter { $0 != .battery || hasBattery }
    }

    /// The pane that a request asks for, nil when there is none or this window has no such pane.
    static func requested(_ request: PreferencesNavigation.Request?, hasBattery: Bool) -> PreferencesPane? {
        guard let request, let pane = PreferencesPane(rawValue: request.pane) else { return nil }
        return available(hasBattery: hasBattery).contains(pane) ? pane : nil
    }

    var title: String {
        switch self {
        case .general: return "General"
        case .menubar: return "Menu Bar"
        case .appearance: return "Appearance"
        case .units: return "Units"
        case .sensors: return "Sensors & Fans"
        case .battery: return "Battery"
        case .alerts: return "Alerts & Rules"
        case .timeWeather: return "Time & Weather"
        case .backup: return "Backup"
        case .about: return "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .menubar: return "menubar.rectangle"
        case .appearance: return "paintpalette.fill"
        case .units: return "ruler.fill"
        case .sensors: return "thermometer.medium"
        case .battery: return "battery.100"
        case .alerts: return "bell.badge.fill"
        case .timeWeather: return "cloud.sun.fill"
        case .backup: return "externaldrive.fill"
        case .about: return "info.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: return .gray
        case .menubar: return .blue
        case .appearance: return .purple
        case .units: return .orange
        case .sensors: return .red
        case .battery: return .green
        case .alerts: return .pink
        case .timeWeather: return .cyan
        case .backup: return .indigo
        case .about: return .secondary
        }
    }
}

/// White symbol on a colored rounded square, like System Settings' sidebar.
struct SettingsIcon: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(tint.gradient)
            )
    }
}

/// Readable names for settings enums ("twentyFourHour" -> "24-hour").
enum SettingsNames {
    private static let overrides: [String: String] = [
        "cpuUsage": "CPU usage", "loadAverage1m": "Load average (1 min)", "memoryPressure": "Memory pressure",
        "freeMemoryPercent": "Free memory %", "freeDiskSpacePercent": "Free disk space %",
        "maxTemperatureCelsius": "Hottest temperature",
        "ssdTemperatureCelsius": "SSD temperature", "ssdLifeUsedPercent": "SSD life used", "gpuPowerWatts": "GPU power", "batteryLevelPercent": "Battery level %",
        "batteryTimeRemainingMinutes": "Battery time left (min)", "bluetoothBatteryPercent": "Bluetooth battery %",
        "internetConnected": "Internet connection", "publicIPChanged": "Public IP changed",
        "ipv4Changed": "IPv4 address changed", "ipv6Changed": "IPv6 address changed",
        "wifiSSIDChanged": "Wi-Fi network changed", "powerSourceChanged": "Power source changed",
        "hotkeyPressed": "Hotkey pressed",
        "banner": "Show notification", "openMenu": "Open module menu",
        "setFanCurve": "Run fan curve", "setFanAutomatic": "Return fans to automatic",
        "above": "is above", "below": "is below", "changed": "changes", "pressed": "is pressed",
        "celsius": "Celsius (°C)", "fahrenheit": "Fahrenheit (°F)", "kelvin": "Kelvin (K)",
        "bytes": "Bytes (KB/s)", "bits": "Bits (Kb/s)", "si": "Decimal (1 GB = 1000 MB)", "binary": "Binary (1 GiB = 1024 MiB)",
        "automatic": "Automatic", "twelveHour": "12-hour", "twentyFourHour": "24-hour",
        "systemAccent": "Accent", "ato": "Ato", "semiBold": "Semibold",
        "simple": "Simple", "detailed": "Detailed", "short": "Short", "long": "Long",
        "pressure": "Memory pressure", "usedPercent": "Used (%)", "usedBytes": "Used (GB)",
        "percent": "Percentage", "watts": "Battery power (W)", "percentAndLimit": "Percentage and limit",
        "cpuAverage": "CPU average", "hottest": "Hottest CPU/GPU sensor", "cpu": "CPU", "gpu": "GPU", "ssd": "SSD",
        "kmh": "km/h", "mph": "mph", "ms": "m/s", "knots": "Knots",
        "hPa": "hPa", "mb": "mbar", "inHg": "inHg",
        "km": "Kilometers", "miles": "Miles", "mm": "Millimeters", "cm": "Centimeters", "inches": "Inches"
    ]

    static func name(_ raw: String) -> String {
        if let override = overrides[raw] { return L(override) }
        // camelCase -> "Camel case"
        var result = ""
        for ch in raw {
            if ch.isUppercase, !result.isEmpty { result += " " }
            result.append(result.isEmpty ? Character(ch.uppercased()) : Character(ch.lowercased()))
        }
        return L(result)
    }
}

/// Menubar styles that make sense for each module, with names users recognize.
enum ModuleStyles {
    static func options(for id: ModuleID) -> [(mode: GraphDisplayMode, title: String)] {
        switch id {
        case .cpu: return [(.splitCoreBars, "Core bars"), (.sparkline, "History graph"), (.bars, "User / system bars"), (.text, "Percentage only")]
        case .gpu: return [(.sparkline, "History graph"), (.text, "Percentage only")]
        case .memory: return [(.pie, "Pressure ring"), (.sparkline, "History graph"), (.text, "Percentage only")]
        case .disks: return [(.pie, "Usage ring"), (.percentage, "Usage percentage only"), (.opposed, "Read / write graph"), (.text, "Read / write speed")]
        case .network: return [(.text, "Download / upload speed"), (.opposed, "Speed graph")]
        case .time: return [(.text, "Digital"), (.analog, "Analog"), (.fuzzy, "Words")]
        case .power: return [(.text, "Battery icon"), (.percentage, "Percentage only")]
        case .sensors, .weather: return [(.text, "Standard")]
        }
    }

    /// Whether the chosen style draws the small label above its value, so the label toggle is
    /// only offered where it does something.
    static func drawsLabel(_ config: ModuleConfig) -> Bool {
        switch config.id {
        case .cpu, .gpu, .memory, .sensors: return true
        case .disks: return config.displayMode == .pie || config.displayMode == .percentage
        case .power: return config.displayMode == .percentage
        case .network, .time, .weather: return false
        }
    }

    static func title(for config: ModuleConfig) -> String {
        options(for: config.id).first { $0.mode == config.displayMode }?.title
            ?? SettingsNames.name(config.displayMode.rawValue)
    }
}

// MARK: - General

private struct GeneralPane: View {
    @ObservedObject var settingsStore: SettingsStore
    let telemetry: TelemetryCoordinator
    let onRunSetup: () -> Void
    @State private var language = AppLanguage.current
    @State private var launchLanguage = AppLanguage.current

    var body: some View {
        Form {
            if let notice = settingsStore.startupNotice {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(notice)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Dismiss") { settingsStore.startupNotice = nil }
                    }
                }
            }

            Section {
                Toggle("Open AtoBar at login", isOn: Binding(
                    get: { settingsStore.settings.openAtLogin },
                    set: { settingsStore.setOpenAtLogin($0) }
                ))
                Picker("Update every", selection: $settingsStore.settings.sampleIntervalSeconds) {
                    Text("0.5 seconds").tag(0.5)
                    Text("1 second").tag(1.0)
                    Text("2 seconds").tag(2.0)
                    Text("5 seconds").tag(5.0)
                }
            } footer: {
                Text("Shorter intervals feel more live; longer ones use a little less energy.")
                    .settingsFooter()
            }

            Section {
                Picker("Language", selection: $language) {
                    ForEach(AppLanguage.allCases, id: \.self) { Text($0.nativeName).tag($0) }
                }
                .onChange(of: language) { AppLanguage.current = $0 }
                if language != launchLanguage {
                    LabeledContent("Restart to apply") {
                        Button("Relaunch Now") { Self.relaunch() }
                    }
                }
            } footer: {
                Text("AtoBar is in English and Vietnamese. System follows the language order in System Settings.")
                    .settingsFooter()
            }

            Section {
                Toggle("Combine stats into one menu bar item", isOn: $settingsStore.settings.theme.combinedMode)
            } header: {
                Text("Menu Bar")
            } footer: {
                Text("One item takes less space beside the notch. Separate items can each be ⌘-dragged to a different place.")
                    .settingsFooter()
            }

            Section {
                Toggle("Show HUD", isOn: $settingsStore.settings.hud.enabled)
                ForEach(HUDTile.allCases, id: \.self) { tile in
                    Toggle(tile.title, isOn: hudTileBinding(tile))
                        .disabled(!settingsStore.settings.hud.enabled)
                }
                Slider(value: $settingsStore.settings.hud.opacity, in: HUDPreferences.opacityRange) {
                    Text("Opacity")
                }
                .disabled(!settingsStore.settings.hud.enabled)
                Toggle("Show sparklines", isOn: $settingsStore.settings.hud.showSparklines)
                    .disabled(!settingsStore.settings.hud.enabled)
                Picker("Layout", selection: $settingsStore.settings.hud.layout) {
                    ForEach(HUDLayout.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(!settingsStore.settings.hud.enabled)
                Picker("Text size", selection: $settingsStore.settings.hud.textSize) {
                    ForEach(HUDTextSize.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(!settingsStore.settings.hud.enabled)
                Toggle("Click-through", isOn: $settingsStore.settings.hud.clickThrough)
                    .disabled(!settingsStore.settings.hud.enabled)
            } header: {
                Text("Floating HUD")
            } footer: {
                Text("Click a tile to open its module. Hold Option to move the HUD while click-through is on")
                    .settingsFooter()
            }

            Section {
                LabeledContent("Setup Assistant") {
                    Button("Run Again…", action: onRunSetup)
                }
                LabeledContent("Activity Monitor") {
                    Button("Open") {
                        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                        }
                    }
                }
                LabeledContent("Quit") {
                    Button("Quit AtoBar") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

extension GeneralPane {
    /// A tile's on/off switch. The tile list keeps `HUDTile` order whichever way it is edited.
    func hudTileBinding(_ tile: HUDTile) -> Binding<Bool> {
        Binding(
            get: { settingsStore.settings.hud.tiles.contains(tile) },
            set: { isOn in
                var chosen = Set(settingsStore.settings.hud.tiles)
                if isOn { chosen.insert(tile) } else { chosen.remove(tile) }
                settingsStore.settings.hud.tiles = HUDTile.allCases.filter(chosen.contains)
            }
        )
    }

    /// Starts a fresh copy of the app after this one quits, so a new language takes effect.
    static func relaunch() {
        let path = Bundle.main.bundlePath
        if path.hasSuffix(".app") {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            // Quitting can take some seconds when the battery has to be put back first. The new copy waits for
            // this one for as long as it takes.
            task.arguments = LaunchTurn.relaunchArguments(appPath: path, pid: getpid())
            try? task.run()
        }
        NSApp.terminate(nil)
    }
}

// MARK: - Menu Bar

private struct MenubarPane: View {
    @ObservedObject var settingsStore: SettingsStore
    let telemetry: TelemetryCoordinator

    private var ordered: [ModuleConfig] {
        settingsStore.settings.modules.sorted { $0.order < $1.order }
    }

    var body: some View {
        Form {
            Section {
                MenubarLivePreview(settingsStore: settingsStore, telemetry: telemetry)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            } footer: {
                Text("Live preview. Click a stat in the real menu bar to open its details.")
                    .settingsFooter()
            }

            Section {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { position, module in
                    ModuleSettingsRow(
                        settingsStore: settingsStore,
                        moduleID: module.id,
                        isFirst: position == 0,
                        isLast: position == ordered.count - 1
                    )
                }
            } header: {
                Text("Items")
            } footer: {
                Text("Enabled modules appear in the popover's switcher. “In menu bar” controls which of them take space in the menu bar.")
                    .settingsFooter()
            }
        }
        .formStyle(.grouped)
    }
}

private struct ModuleSettingsRow: View {
    @ObservedObject var settingsStore: SettingsStore
    let moduleID: ModuleID
    let isFirst: Bool
    let isLast: Bool
    @State private var expanded = false

    private var index: Int? {
        settingsStore.settings.modules.firstIndex { $0.id == moduleID }
    }

    var body: some View {
        if let idx = index {
            let module = settingsStore.settings.modules[idx]
            let combined = settingsStore.settings.theme.combinedMode
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Style", selection: $settingsStore.settings.modules[idx].displayMode) {
                        ForEach(ModuleStyles.options(for: moduleID), id: \.mode) { option in
                            Text(L(option.title)).tag(option.mode)
                        }
                    }
                    if combined {
                        Toggle("Show in menu bar", isOn: $settingsStore.settings.modules[idx].showInCombined)
                    }
                    if ModuleStyles.drawsLabel(module) {
                        Toggle("Show small label (CPU, MEM…)", isOn: $settingsStore.settings.modules[idx].showLabels)
                    }
                    moduleOptions(idx)
                }
                .padding(.top, 6)
                .padding(.leading, 30)
                .disabled(!module.enabled)
            } label: {
                HStack(spacing: 10) {
                    SettingsIcon(symbol: ModuleStyle.symbol(for: moduleID), tint: ModuleStyle.tint(for: moduleID), size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(moduleID.displayName)
                        Text(L(module.enabled
                             ? (combined && !module.showInCombined ? "Popover only" : ModuleStyles.title(for: module))
                             : "Off"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 2) {
                        Button { move(by: -1) } label: { Image(systemName: "chevron.up") }
                            .disabled(isFirst)
                            .help("Move left in the menu bar")
                        Button { move(by: 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(isLast)
                            .help("Move right in the menu bar")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    Toggle("", isOn: $settingsStore.settings.modules[idx].enabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
            }
        }
    }

    private func move(by delta: Int) {
        var modules = settingsStore.settings.modules.sorted { $0.order < $1.order }
        guard let from = modules.firstIndex(where: { $0.id == moduleID }) else { return }
        let to = from + delta
        guard modules.indices.contains(to) else { return }
        modules.swapAt(from, to)
        for (order, module) in modules.enumerated() {
            if let i = settingsStore.settings.modules.firstIndex(where: { $0.id == module.id }) {
                settingsStore.settings.modules[i].order = order
            }
        }
    }

    @ViewBuilder
    private func moduleOptions(_ idx: Int) -> some View {
        switch moduleID {
        case .cpu:
            Toggle("Show GPU next to CPU", isOn: $settingsStore.settings.modules[idx].showCPUAndGPUCombined)
        case .memory:
            Picker("Menu bar value", selection: $settingsStore.settings.modules[idx].memoryValue) {
                ForEach(MemoryMenubarValue.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
            }
        case .power:
            Picker("Menu bar value", selection: $settingsStore.settings.modules[idx].powerValue) {
                ForEach(PowerMenubarValue.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
            }
            Toggle("Show time remaining", isOn: $settingsStore.settings.modules[idx].showBatteryTime)
        case .disks:
            Toggle("Show drive health (S.M.A.R.T.)", isOn: $settingsStore.settings.modules[idx].monitorSMARTDisks)
        case .network:
            Toggle("Only show while a VPN is connected", isOn: $settingsStore.settings.modules[idx].onlyShowOnVPN)
            TextField("Ping host", text: $settingsStore.settings.modules[idx].pingHost)
            Toggle("Look up public IP address", isOn: $settingsStore.settings.fetchPublicIP)
            Text("Off by default. When on, AtoBar asks api.ipify.org for your public IP address every few minutes. Nothing else is sent.")
                .settingsFooter()
        case .sensors:
            Picker("Menu bar temperature", selection: $settingsStore.settings.modules[idx].menubarTemperature) {
                ForEach(MenubarTemperatureSource.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
            }
            Picker("Sensors listed", selection: $settingsStore.settings.modules[idx].sensorMode) {
                ForEach(SensorDetailMode.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
        case .time:
            Toggle("Show seconds", isOn: $settingsStore.settings.modules[idx].showSeconds)
            Toggle("Flash the colon", isOn: $settingsStore.settings.modules[idx].flashTimeSeparators)
            Toggle("Week numbers in calendar", isOn: $settingsStore.settings.modules[idx].showWeekNumbers)
            Picker("Week starts on", selection: $settingsStore.settings.modules[idx].firstDayOfWeek) {
                Text("Sunday").tag(1)
                Text("Monday").tag(2)
                Text("Saturday").tag(7)
            }
            Picker("Upcoming events", selection: $settingsStore.settings.modules[idx].eventLookaheadDays) {
                Text("Next 3 days").tag(3)
                Text("Next 7 days").tag(7)
                Text("Next 14 days").tag(14)
                Text("Next 30 days").tag(30)
            }
        case .weather:
            Picker("Menu bar text", selection: $settingsStore.settings.modules[idx].weatherStyle) {
                ForEach(WeatherMenubarStyle.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
            }
            Picker("Refresh", selection: $settingsStore.settings.modules[idx].weatherRefreshMinutes) {
                Text("Every 15 minutes").tag(15)
                Text("Every hour").tag(60)
            }
        default:
            EmptyView()
        }
    }
}

// MARK: - Appearance

private struct AppearancePane: View {
    @ObservedObject var settingsStore: SettingsStore
    let telemetry: TelemetryCoordinator

    private let columns = Array(repeating: GridItem(.fixed(44), spacing: 10), count: 7)

    var body: some View {
        Form {
            Section {
                MenubarLivePreview(settingsStore: settingsStore, telemetry: telemetry)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            }

            Section("Graph Color") {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(ColorPreset.allCases, id: \.self) { preset in
                        swatch(preset)
                    }
                }
                .padding(.vertical, 4)
                if settingsStore.settings.theme.colorPreset == .custom {
                    ColorPicker("Primary", selection: hexColorBinding(\.customHexColor), supportsOpacity: false)
                    ColorPicker("Secondary", selection: hexColorBinding(\.secondaryHexColor), supportsOpacity: false)
                }
            }

            Section("Text") {
                Picker("Weight", selection: $settingsStore.settings.theme.fontWeight) {
                    ForEach(FontWeightStyle.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
                }
                Picker("Size", selection: $settingsStore.settings.theme.fontSize) {
                    ForEach(FontSizeStyle.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .formStyle(.grouped)
    }

    private func swatch(_ preset: ColorPreset) -> some View {
        var theme = settingsStore.settings.theme
        theme.colorPreset = preset
        let selected = settingsStore.settings.theme.colorPreset == preset
        let fill: AnyShapeStyle = preset == .custom
            ? AnyShapeStyle(AngularGradient(colors: [.red, .yellow, .green, .blue, .purple, .red], center: .center))
            : AnyShapeStyle(Color(nsColor: ThemeResolver.primaryColor(for: theme)))
        return Button {
            settingsStore.settings.theme.colorPreset = preset
        } label: {
            VStack(spacing: 4) {
                Circle()
                    .fill(fill)
                    .frame(width: 24, height: 24)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
                    .padding(3)
                    .overlay(Circle().strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
                Text(SettingsNames.name(preset.rawValue))
                    .font(.system(size: 9))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .frame(width: 44)
        }
        .buttonStyle(.plain)
    }

    private func hexColorBinding(_ keyPath: WritableKeyPath<ThemePreferences, UInt32>) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: ThemeResolver.nsColor(hex: settingsStore.settings.theme[keyPath: keyPath])) },
            set: { newColor in
                guard let c = NSColor(newColor).usingColorSpace(.sRGB) else { return }
                let r = UInt32(max(0, min(255, (c.redComponent * 255).rounded())))
                let g = UInt32(max(0, min(255, (c.greenComponent * 255).rounded())))
                let b = UInt32(max(0, min(255, (c.blueComponent * 255).rounded())))
                settingsStore.settings.theme[keyPath: keyPath] = (r << 16) | (g << 8) | b
            }
        )
    }
}

// MARK: - Units

private struct UnitsPane: View {
    @ObservedObject var settingsStore: SettingsStore

    var body: some View {
        Form {
            Section("Measurements") {
                unitPicker("Temperature", $settingsStore.settings.units.temperature)
                unitPicker("Network speed", $settingsStore.settings.units.bandwidth)
                unitPicker("Disk & memory sizes", $settingsStore.settings.units.capacity)
                unitPicker("Time format", $settingsStore.settings.units.timeFormat)
            }
            Section("Weather") {
                unitPicker("Wind speed", $settingsStore.settings.units.wind)
                unitPicker("Pressure", $settingsStore.settings.units.pressure)
                unitPicker("Distance", $settingsStore.settings.units.distance)
            }
        }
        .formStyle(.grouped)
    }

    private func unitPicker<T: RawRepresentable & CaseIterable & Hashable>(_ title: String, _ binding: Binding<T>) -> some View
    where T.RawValue == String, T.AllCases: RandomAccessCollection {
        Picker(L(title), selection: binding) {
            ForEach(T.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
        }
    }
}

// MARK: - Sensors & Fans

private struct SensorsPane: View {
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var telemetry: TelemetryCoordinator
    @ObservedObject private var helperInstaller = FanHelperInstallController.shared
    let fanMode: FanModeController?
    let battery: BatteryController?
    let openRules: () -> Void
    @State private var isAskingToRemove = false

    private var sensorsIndex: Int? { settingsStore.settings.modules.firstIndex { $0.id == .sensors } }

    var body: some View {
        let sensors = telemetry.snapshot.sensors
        let available = sensors.fanControlAvailable
        let isOutdated = helperInstaller.helper == .outdated
        let offersInstall = helperInstaller.canInstallInApp
            && FanHelperInstallController.offersInstall(for: helperInstaller.helper, fanControlWorks: available)
        Form {
            if let idx = sensorsIndex {
                Section {
                    Picker("Sensors listed", selection: $settingsStore.settings.modules[idx].sensorMode) {
                        Text("Main groups").tag(SensorDetailMode.simple)
                        Text("Every sensor").tag(SensorDetailMode.detailed)
                    }
                    .pickerStyle(.segmented)
                    let temps = sensors.sensors.filter { $0.kind == .temperature && $0.id != SensorsSample.hottestSensorID }
                    LabeledContent(
                        "Found",
                        value: LF("%d groups from %d sensors, %d fans", temps.filter(\.isSimple).count, sensors.temperatureSensorCount ?? temps.filter { !$0.isSimple }.count, sensors.fans.count)
                    )
                } header: {
                    Text("Sensors")
                } footer: {
                    Text("Temperatures, power and fan speeds are read directly from the SMC without admin rights.")
                        .settingsFooter()
                }
            }

            Section {
                LabeledContent("AtoBar helper") {
                    HStack(spacing: 6) {
                        Circle().fill(available && !isOutdated ? AtoBrand.good : AtoBrand.warn).frame(width: 8, height: 8)
                        Text(L(isOutdated ? "Update available" : available ? "Installed" : "Not installed"))
                    }
                }
                if offersInstall {
                    LabeledContent("Setup") {
                        HStack(spacing: 8) {
                            if helperInstaller.isBusy {
                                ProgressView().controlSize(.small)
                            }
                            Button(FanHelperInstallController.buttonTitle(for: helperInstaller.helper)) {
                                helperInstaller.install(telemetry: telemetry)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(helperInstaller.isBusy)
                        }
                    }
                }
                if !available || (isOutdated && !offersInstall) {
                    FanHelperAdvancedDisclosure()
                }
                if available {
                    ForEach(sensors.fans) { fan in
                        LabeledContent(L(fan.label), value: fan.currentRPM < 1 ? L("Off") : "\(Int(fan.currentRPM)) rpm" + (fan.isManual ? " · " + L("manual") : ""))
                    }
                    if let fanMode {
                        LabeledContent("Speeds") {
                            // Goes through the fan controller, the fans' only writer: Automatic
                            // preset, then hand back fans another tool left in manual.
                            Button("Return Fans to Automatic") {
                                fanMode.selectPreset(.automatic)
                                fanMode.checkLeftover(snapshot: telemetry.snapshot)
                            }
                        }
                    }
                    LabeledContent("Remove") {
                        HStack(spacing: 8) {
                            if helperInstaller.isBusy, !offersInstall {
                                ProgressView().controlSize(.small)
                            }
                            // The same question as in Battery: nothing ends before the answer.
                            Button("Remove Helper…", role: .destructive) { isAskingToRemove = true }
                                .disabled(helperInstaller.isBusy)
                                .confirmationDialog("Remove the AtoBar helper?", isPresented: $isAskingToRemove) {
                                    Button("Remove Helper", role: .destructive) {
                                        helperInstaller.uninstall(telemetry: telemetry, fanMode: fanMode, battery: battery)
                                    }
                                } message: {
                                    Text(BatteryPaneLogic.removalQuestion(battery?.state ?? BatteryControlState()))
                                }
                        }
                    }
                }
                if let error = helperInstaller.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        // It can contain a command to run.
                        .textSelection(.enabled)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent("Status") {
                    Button("Check Again") { helperInstaller.checkAgain(telemetry: telemetry) }
                }
            } header: {
                Text("Fan Control")
            } footer: {
                if available {
                    if isOutdated {
                        Text("Discharge and calibration need the newer helper. The fans keep working with the old one until you update.")
                            .settingsFooter()
                    }
                    Text("The AtoBar helper is a small tool that runs with administrator rights and does not ask for your password again. All it can do is set fan speeds, switch the charger off and on, limit charging on Macs that support it, set the MagSafe light and keep the Mac awake with the lid closed. AtoBar always returns fans to automatic when it quits.")
                        .settingsFooter()
                } else if helperInstaller.canInstallInApp {
                    Text("Asks for your Mac password once to install the small AtoBar helper. No Terminal needed. AtoBar always returns fans to automatic when it quits.")
                        .settingsFooter()
                } else {
                    Text("Fan control is not set up. Fan speeds are read-only.")
                        .settingsFooter()
                }
            }

            Section {
                LabeledContent("Fan curves") {
                    Button("Set Up in Alerts & Rules…", action: openRules)
                }
            } footer: {
                if available {
                    Text("A rule with the “Run fan curve” action drives the fans from temperature while its condition holds.")
                        .settingsFooter()
                } else {
                    Text("A rule with the “Run fan curve” action does nothing until fan control is set up.")
                        .settingsFooter()
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { helperInstaller.askHelper() }
    }
}

// MARK: - Alerts & Rules

private struct AlertsPane: View {
    @ObservedObject var settingsStore: SettingsStore
    /// Not observed here: only the fan curve preview follows live readings.
    let telemetry: TelemetryCoordinator

    var body: some View {
        Form {
            if settingsStore.settings.rules.isEmpty {
                Section {
                    Text("No rules yet. Rules can notify you, open a module's menu or drive the fans when a condition holds.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach($settingsStore.settings.rules) { $rule in
                Section {
                    RuleEditor(
                        rule: $rule,
                        temperatureUnit: settingsStore.settings.units.temperature,
                        publicIPLookupOn: settingsStore.settings.fetchPublicIP,
                        telemetry: telemetry
                    ) {
                        settingsStore.settings.rules.removeAll { $0.id == rule.id }
                    }
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button {
                        settingsStore.settings.rules.append(
                            RuleDefinition(name: "High CPU", metric: .cpuUsage, op: .above, threshold: 85, durationSeconds: 10)
                        )
                    } label: {
                        Label("Add Rule", systemImage: "plus")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct RuleEditor: View {
    @Binding var rule: RuleDefinition
    let temperatureUnit: TemperatureUnit
    /// `AppSettings.fetchPublicIP`: "Public IP changed" never fires while it is off.
    let publicIPLookupOn: Bool
    /// Only the fan-curve preview and note observe it, so the rule form is not rebuilt every second.
    let telemetry: TelemetryCoordinator
    let onDelete: () -> Void

    private var usesThreshold: Bool { rule.op == .above || rule.op == .below }

    var body: some View {
        HStack {
            Toggle("", isOn: $rule.enabled).toggleStyle(.switch).controlSize(.small).labelsHidden()
            // A default rule shows its name in the app's language; the stored name changes only when edited.
            TextField("Name", text: Binding(
                get: { rule.displayName() },
                set: { if $0 != rule.displayName() { rule.name = $0 } }
            ))
                .textFieldStyle(.plain)
                .font(.headline)
            Spacer()
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete rule")
        }
        Picker("When", selection: $rule.metric) {
            ForEach(RuleMetric.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
        }
        if rule.metric == .publicIPChanged && !publicIPLookupOn {
            Text("Needs Public IP lookup turned on (Settings > Menu Bar > Network).")
                .settingsFooter()
        }
        Picker("Condition", selection: $rule.op) {
            ForEach(RuleOperator.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
        }
        .onChange(of: rule.op) { op in
            // A "changed" match lasts one tick, so a duration would stop it from ever firing.
            if op == .changed { rule.durationSeconds = 0 }
        }
        if usesThreshold {
            LabeledContent("Threshold") {
                HStack(spacing: 4) {
                    // A temperature threshold is typed in the user's unit and stored in Celsius.
                    TextField("", value: Binding(
                        get: { rule.threshold(in: temperatureUnit) },
                        set: { rule.setThreshold($0, in: temperatureUnit) }
                    ), format: .number)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                    if rule.metric.isTemperature {
                        Text(temperatureUnit.symbol).foregroundStyle(.secondary)
                    }
                }
            }
            LabeledContent("For at least") {
                HStack(spacing: 4) {
                    TextField("", value: $rule.durationSeconds, format: .number)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 60)
                    Text("seconds").foregroundStyle(.secondary)
                }
            }
        }
        // A stored `.alert` shows as "Show notification" (it behaves the same).
        Picker("Then", selection: Binding(get: { rule.action.canonical }, set: { rule.action = $0 })) {
            ForEach(RuleActionType.pickerCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
        }
        if rule.metric == .hotkeyPressed {
            HotkeyRecorderRow(keyCode: $rule.hotkeyCode)
        }
        if rule.action == .openMenu {
            Picker("Module", selection: Binding(
                get: { rule.targetModule ?? .cpu },
                set: { rule.targetModule = $0 }
            )) {
                ForEach(ModuleID.allCases) { Text($0.displayName).tag($0) }
            }
            // The picker shows CPU while nothing is stored; store it so the rule acts on what is shown.
            .onAppear { if rule.targetModule == nil { rule.targetModule = .cpu } }
        }
        if rule.action == .setFanCurve {
            Picker("Temperature sensor", selection: $rule.fanCurveSensor) {
                ForEach(FanCurveSensor.allCases, id: \.self) { Text(SettingsNames.name($0.rawValue)).tag($0) }
            }
            LiveFanCurveEditor(
                points: $rule.fanCurve, sensor: rule.fanCurveSensor,
                temperatureUnit: temperatureUnit, telemetry: telemetry
            )
            FanCurveHelperNote(telemetry: telemetry)
        }
    }
}

/// The note under a fan-curve rule: says so when fan control is not set up, instead of
/// leaving the rule to do nothing silently.
private struct FanCurveHelperNote: View {
    @ObservedObject var telemetry: TelemetryCoordinator

    var body: some View {
        if telemetry.snapshot.sensors.fanControlAvailable {
            Text("Needs the AtoBar helper (Sensors & Fans). Fans return to automatic when the condition stops holding.")
                .settingsFooter()
        } else {
            Text("Fan control is not set up, so this rule cannot change fan speeds (Settings > Sensors & Fans). Fans return to automatic when the condition stops holding.")
                .settingsFooter()
        }
    }
}

/// The fan curve editor with the live reading of the rule's sensor. Observing the telemetry here
/// keeps the rest of the rule form from redrawing on every sample.
private struct LiveFanCurveEditor: View {
    @Binding var points: [FanCurvePoint]
    let sensor: FanCurveSensor
    let temperatureUnit: TemperatureUnit
    @ObservedObject var telemetry: TelemetryCoordinator

    var body: some View {
        let sensors = telemetry.snapshot.sensors
        let rpms = sensors.fans.map(\.currentRPM)
        FanCurveEditorView(
            points: $points,
            temperatureUnit: temperatureUnit,
            currentTemperatureCelsius: MenubarReadout.temperature(sensors, fanCurveSensor: sensor),
            currentRPM: rpms.isEmpty ? nil : rpms.reduce(0, +) / Double(rpms.count)
        )
    }
}

/// Records the key of a "Hotkey pressed" rule. The monitor acts on Command+Option plus this key.
private struct HotkeyRecorderRow: View {
    @Binding var keyCode: UInt32?
    @State private var isRecording = false
    @State private var recorder: Any?
    @State private var accessibilityGranted = true

    var body: some View {
        LabeledContent("Shortcut") {
            HStack(spacing: 8) {
                Button(buttonTitle) { isRecording ? stopRecording() : startRecording() }
                if keyCode != nil {
                    Button("Clear Shortcut") {
                        stopRecording()
                        keyCode = nil
                    }
                }
            }
        }
        .onAppear { accessibilityGranted = AXIsProcessTrusted() }
        .onDisappear { stopRecording() }
        // The user grants access in System Settings and comes back to the app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibilityGranted = AXIsProcessTrusted()
        }
        if !accessibilityGranted {
            HStack {
                Text("Global hotkeys need Accessibility access.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Accessibility Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private var buttonTitle: String {
        if isRecording { return L("Press a key (Esc cancels)") }
        guard let keyCode else { return L("Record Shortcut") }
        return HotkeyKeyNames.shortcut(forKeyCode: keyCode)
    }

    private func startRecording() {
        HotkeyMonitor.isRecording = true
        isRecording = true
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Escape cancels; any other key is the shortcut. The event is consumed either way.
            if event.keyCode != 53 { keyCode = UInt32(event.keyCode) }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let recorder { NSEvent.removeMonitor(recorder) }
        recorder = nil
        isRecording = false
        HotkeyMonitor.isRecording = false
    }
}

// MARK: - Time & Weather

private struct TimeWeatherPane: View {
    @ObservedObject var settingsStore: SettingsStore
    @State private var newCityName = ""
    @State private var newTimeZone = TimeZone.current.identifier

    var body: some View {
        Form {
            Section("Weather Location") {
                Toggle("Use current location", isOn: $settingsStore.settings.weatherLocation.useCurrentLocation)
                if !settingsStore.settings.weatherLocation.useCurrentLocation {
                    CitySearchField(placeholder: "Search city") { pick in
                        var location = settingsStore.settings.weatherLocation
                        location.cityName = pick.name
                        location.latitude = pick.latitude
                        location.longitude = pick.longitude
                        location.useCurrentLocation = false
                        settingsStore.settings.weatherLocation = location
                    }
                    TextField("City", text: $settingsStore.settings.weatherLocation.cityName)
                    LabeledContent("Latitude") {
                        TextField("", value: $settingsStore.settings.weatherLocation.latitude, format: .number)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Longitude") {
                        TextField("", value: $settingsStore.settings.weatherLocation.longitude, format: .number)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }

            Section("World Clocks") {
                ForEach(settingsStore.settings.worldClocks) { city in
                    LabeledContent {
                        Button {
                            settingsStore.settings.worldClocks.removeAll { $0.id == city.id }
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove")
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(city.name)
                            Text(city.timeZoneIdentifier).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                CitySearchField(placeholder: "Search city", isPickable: { $0.timezone != nil }) { pick in
                    guard let zone = pick.timezone else { return }
                    settingsStore.settings.worldClocks.append(
                        WorldClockCity(name: pick.name, timeZoneIdentifier: zone, latitude: pick.latitude, longitude: pick.longitude)
                    )
                }
                HStack {
                    TextField("City name", text: $newCityName)
                    Picker("", selection: $newTimeZone) {
                        ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    Button("Add") {
                        let name = newCityName.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        settingsStore.settings.worldClocks.append(WorldClockCity(name: name, timeZoneIdentifier: newTimeZone))
                        newCityName = ""
                    }
                    .disabled(newCityName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Backup

private struct BackupPane: View {
    @ObservedObject var settingsStore: SettingsStore
    let recorder: HistoryRecorder
    @State private var confirmReset = false
    @State private var message: String?
    @State private var exportRange = HistoryRange.day

    /// Windows read from the database; the live 1m and 5m windows have no stored rows.
    private static let exportRanges: [HistoryRange] = [.hour, .day, .week, .month]

    var body: some View {
        Form {
            Section {
                LabeledContent("Export") {
                    Button("Save Profile…") { export() }
                }
                LabeledContent("Import") {
                    Button("Open Profile…") { importProfile() }
                }
            } header: {
                Text("Profiles")
            } footer: {
                Text(message ?? L("An .atobar profile holds every setting, so you can move your setup to another Mac."))
                    .settingsFooter()
            }

            Section {
                Toggle("Keep history", isOn: $settingsStore.settings.history.keepHistory)
                // Stored samples may remain after recording is turned off, so these stay available.
                LabeledContent("Export") {
                    HStack {
                        Picker("", selection: $exportRange) {
                            ForEach(Self.exportRanges) { Text($0.shortLabel).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button("Export history…") {
                            HistoryExport.exportStored(recorder: recorder, range: exportRange, metrics: HistoryMetric.allCases)
                        }
                    }
                }
                LabeledContent("Delete") {
                    Button("Delete history…", role: .destructive) {
                        HistoryExport.confirmAndDeleteAll(recorder: recorder)
                    }
                }
            } header: {
                Text("History")
            } footer: {
                Text("Charts can show 24 hours, 7 days and 30 days from averages kept in a local database, with the names of the apps that used the most CPU and memory. Export writes a CSV of the averages with times in your time zone.")
                    .settingsFooter()
            }

            Section {
                LabeledContent("Settings file") {
                    Button("Show in Finder") {
                        settingsStore.flush()
                        NSWorkspace.shared.activateFileViewerSelecting([SettingsStore.defaultConfigURL()])
                    }
                }
                LabeledContent("Reset") {
                    Button("Restore Defaults…", role: .destructive) { confirmReset = true }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Restore default settings?", isPresented: $confirmReset) {
            Button("Restore Defaults", role: .destructive) {
                var fresh = AppSettings()
                fresh.hasCompletedSetup = true
                fresh.openAtLogin = settingsStore.settings.openAtLogin
                settingsStore.settings = fresh
                message = L("Defaults restored.")
            }
        } message: {
            Text("Menu bar layout, colors, units and rules go back to their defaults.")
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "atobar") ?? .json]
        panel.nameFieldStringValue = "AtoBar.atobar"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try settingsStore.exportProfile(to: url)
            message = LF("Saved to %@.", url.lastPathComponent)
        } catch {
            message = LF("Could not save: %@", error.localizedDescription)
        }
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        // Older .statbar profiles from before the rename still open.
        panel.allowedContentTypes = ["atobar", "statbar"].compactMap { UTType(filenameExtension: $0) } + [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let skipped = try settingsStore.importProfile(from: url)
            message = skipped
                ? LF("Imported %@. Some invalid entries were skipped.", url.lastPathComponent)
                : LF("Imported %@.", url.lastPathComponent)
        } catch {
            message = LF("Could not import: %@", error.localizedDescription)
        }
    }
}

// MARK: - About

private struct AboutPane: View {
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var telemetry: TelemetryCoordinator
    @ObservedObject private var updates = UpdateController.shared
    /// Nil (link hidden) until Info.plist has a valid https `AtoBarSupportURL`.
    private let supportURL = UpdateConfig.supportURL(from: Bundle.main.infoDictionary?[UpdateConfig.supportURLKey])

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return LF("Version %@ (%@)", short, build)
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 72, height: 72)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("AtoBar").font(AtoBrand.heading(22))
                        Text(version).foregroundStyle(.secondary)
                        Text("An Ato Lab product").font(.callout.weight(.medium)).foregroundStyle(AtoBrand.accent)
                        Text("System monitor for the macOS menu bar. Runs on this Mac with no account. Network use is limited to the latency ping, the optional weather lookup and the optional public IP lookup.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if updates.isConfigured {
                            Text("Update checks contact GitHub only when you ask or turn on weekly checks.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let supportURL {
                            Link("Support AtoBar", destination: supportURL).font(.callout)
                        }
                    }
                }
                .padding(.vertical, 6)
            }

            if updates.isConfigured {
                updatesSection
            }

            Section("This Mac") {
                let machine = MachineInfo.effective
                LabeledContent("Model", value: machine.modelName)
                LabeledContent("Chip", value: machine.chipName)
                LabeledContent("Cores", value: "\(telemetry.snapshot.cpu.cores.count)")
                LabeledContent("macOS", value: machine.macOSVersion)
            }
        }
        .formStyle(.grouped)
    }

    private var updatesSection: some View {
        Section("Updates") {
            HStack {
                Button("Check for Updates…") { updates.checkNow(settingsStore: settingsStore) }
                    .disabled(updates.state == .checking)
                Spacer()
                switch updates.state {
                case .idle:
                    EmptyView()
                case .checking:
                    Text("Checking…").foregroundStyle(.secondary)
                case .upToDate:
                    Text("AtoBar is up to date.").foregroundStyle(.secondary)
                case .available(let version, let url):
                    Text(LF("Version %@ is available.", version)).foregroundStyle(.secondary)
                    Button("Open Release Page") { NSWorkspace.shared.open(url) }
                case .failed(let error):
                    Text(UpdateController.message(for: error)).foregroundStyle(.secondary)
                }
            }
            Toggle("Check for updates weekly", isOn: $settingsStore.settings.checkUpdatesWeekly)
            Text("Off by default. Asks api.github.com for the latest release, about once a week when on. Nothing is downloaded or installed.")
                .settingsFooter()
        }
    }
}

/// The collapsed "Advanced: fan control for source builds" disclosure holding the helper install
/// command. Shared by Settings and the setup wizard so the Terminal flow never shows elsewhere.
struct FanHelperAdvancedDisclosure: View {
    @State private var expanded = false
    @State private var copied = false

    var body: some View {
        DisclosureGroup("Advanced: fan control for source builds", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                Text("The AtoBar helper is a small tool that lets AtoBar set fan speeds and control charging. It needs the AtoBar source folder and your admin password once. Run this in Terminal from the source folder:")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(FanControlClient.installCommand)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
                    Button(L(copied ? "Copied" : "Copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(FanControlClient.installCommand, forType: .string)
                        copied = true
                    }
                    Spacer()
                }
            }
            .padding(.top, 4)
        }
    }
}

extension Text {
    func settingsFooter() -> some View {
        self.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
#endif
