import Foundation
import RulesKit
import SettingsKit
import AtoCore
import TimeWeatherKit
#if os(macOS)
import AppKit
import SwiftUI

public struct ModulePopoverRoot: View {
    public let moduleID: ModuleID
    @ObservedObject public var telemetry: TelemetryCoordinator
    @ObservedObject public var settingsStore: SettingsStore
    @ObservedObject public var timeCalendar: TimeCalendarService
    @ObservedObject public var weatherService: WeatherService
    /// Published separately from `telemetry`, so a finished read of the stored history redraws the charts.
    @ObservedObject private var longHistory: HistoryRecorder
    /// The fans' owner; nil shows a read-only Fans card.
    public let fanMode: FanModeController?
    /// The battery's owner; nil in live previews.
    public let battery: BatteryController?
    public var onOpenPreferences: () -> Void
    /// Where the charging card's helper update goes: Settings on the Battery pane. Without it the card opens
    /// Settings as `onOpenPreferences` does.
    public var onOpenBatterySettings: (() -> Void)?
    /// Module picked in the switcher; nil means the one that was clicked.
    @State private var selectedModule: ModuleID?
    @AppStorage(HistoryRangeStorage.key) private var rangeRaw = HistoryRange.minute.rawValue

    public init(
        moduleID: ModuleID,
        telemetry: TelemetryCoordinator,
        settingsStore: SettingsStore,
        timeCalendar: TimeCalendarService,
        weatherService: WeatherService,
        fanMode: FanModeController?,
        battery: BatteryController? = nil,
        onOpenPreferences: @escaping () -> Void,
        onOpenBatterySettings: (() -> Void)? = nil
    ) {
        self.moduleID = moduleID
        self.telemetry = telemetry
        self.longHistory = telemetry.longHistory
        self.settingsStore = settingsStore
        self.timeCalendar = timeCalendar
        self.weatherService = weatherService
        self.fanMode = fanMode
        self.battery = battery
        self.onOpenPreferences = onOpenPreferences
        self.onOpenBatterySettings = onOpenBatterySettings
    }

    private var currentModule: ModuleID {
        selectedModule ?? moduleID
    }

    /// Every enabled module, so ones hidden from the menubar (e.g. Disks in the
    /// compact layout) stay one click away.
    private var switchableModules: [ModuleID] {
        settingsStore.settings.modules
            .filter(\.enabled)
            .sorted { $0.order < $1.order }
            .map(\.id)
    }

    private var units: UnitPreferences { settingsStore.settings.units }

    private var chart: ChartContext {
        let keepHistory = settingsStore.settings.history.keepHistory
        let stored = HistoryRange(rawValue: rangeRaw) ?? .minute
        return ChartContext(
            range: ChartRules.effectiveRange(stored: stored, keepHistory: keepHistory),
            sampleInterval: max(0.5, settingsStore.settings.sampleIntervalSeconds),
            keepHistory: keepHistory,
            recorder: longHistory,
            twelveHour: settingsStore.settings.units.timeFormat == .twelveHour
        )
    }

    public var body: some View {
        unbranded.tint(AtoBrand.accent)
    }

    @ViewBuilder private var unbranded: some View {
        VStack(alignment: .leading, spacing: PopoverMetrics.sectionSpacing) {
            if switchableModules.count > 1 {
                ModuleSwitcher(modules: switchableModules, selection: Binding(
                    get: { currentModule },
                    set: { selectedModule = $0 }
                ))
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: PopoverMetrics.sectionSpacing) {
                    content(for: currentModule)
                }
            }
            .frame(maxHeight: 580)
            .fixedSize(horizontal: false, vertical: true)

            footer
        }
        .padding(12)
        .frame(width: PopoverMetrics.width)
        // Tell the sampler which module is on screen so it gathers detail only for it.
        .onAppear { telemetry.focusedModule = currentModule }
        .onChange(of: currentModule) { telemetry.focusedModule = $0 }
        .onDisappear { telemetry.focusedModule = nil }
    }

    @ViewBuilder
    private func content(for module: ModuleID) -> some View {
        let snapshot = telemetry.snapshot
        let history = telemetry.history
        switch module {
        case .cpu:
            CPUPopoverSection(
                cpu: snapshot.cpu, history: history, chart: chart,
                search: snapshot.processSearch, setSearchQuery: { telemetry.processSearchQuery = $0 }
            )
        case .gpu:
            GPUPopoverSection(gpu: snapshot.gpu, history: history, chart: chart, units: units)
        case .memory:
            MemoryPopoverSection(
                memory: snapshot.memory, history: history, chart: chart, units: units,
                search: snapshot.processSearch, setSearchQuery: { telemetry.processSearchQuery = $0 }
            )
        case .disks:
            DiskPopoverSection(
                disk: snapshot.disk,
                history: history,
                chart: chart,
                units: units,
                config: settingsStore.moduleConfig(for: .disks)
            )
        case .network:
            NetworkPopoverSection(
                network: snapshot.network, history: history, chart: chart, units: units, docker: telemetry.docker,
                fetchPublicIP: $settingsStore.settings.fetchPublicIP,
                pinnedPorts: $settingsStore.settings.pinnedPorts,
                portsView: $settingsStore.settings.portsView
            )
        case .sensors:
            SensorsPopoverSection(
                sensors: snapshot.sensors,
                history: history,
                chart: chart,
                config: settingsStore.moduleConfig(for: .sensors),
                units: units,
                fanMode: fanMode,
                onCheckFanControl: { FanHelperInstallController.shared.checkAgain(telemetry: telemetry) },
                onInstallFanControl: FanHelperInstallController.shared.canInstallInApp
                    ? { FanHelperInstallController.shared.install(telemetry: telemetry) }
                    : nil
            )
        case .power:
            PowerPopoverSection(
                battery: snapshot.battery, sensors: snapshot.sensors, history: history, chart: chart,
                gpuWatts: snapshot.gpu.powerWatts, energy: snapshot.energy,
                charging: battery.map {
                    ChargingCard(
                        battery: $0,
                        installer: .shared,
                        led: settingsStore.settings.battery.led,
                        runOnCharger: settingsStore.settings.battery.runOnCharger,
                        tint: ModuleStyle.tint(for: .power),
                        telemetry: telemetry,
                        onOpenSettings: onOpenBatterySettings ?? onOpenPreferences
                    )
                }
            )
        case .time:
            TimePopoverSection(
                settings: settingsStore.settings,
                timeConfig: settingsStore.moduleConfig(for: .time),
                timeCalendar: timeCalendar
            )
        case .weather:
            WeatherPopoverSection(
                weather: weatherService.current,
                locationStatus: weatherService.locationStatus,
                units: units,
                onRefresh: {
                    Task { await weatherService.refreshNow(location: settingsStore.settings.weatherLocation) }
                }
            )
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
            } label: {
                Label("Activity Monitor", systemImage: "waveform.path.ecg")
            }
            Spacer()
            Menu {
                ForEach(SystemSettingsTarget.all) { item in
                    Button("Open \(item.title)") { item.open() }
                }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("System Settings")
            Button("Settings…", action: onOpenPreferences)
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
}

/// Chart window shared by every card in a popover.
@MainActor
struct ChartContext {
    /// The window drawn: a stored one only while history is kept.
    let range: HistoryRange
    let sampleInterval: Double
    let keepHistory: Bool
    let recorder: HistoryRecorder
    /// The clock's 12/24-hour setting, for the time of a hovered stored mark.
    let twelveHour: Bool

    /// Seconds between points of a live window. Meaningless (0) for stored windows; use `timing`.
    var secondsPerPoint: Double { Double(range.samplesPerPoint) * sampleInterval }
    var windowLabel: String { historyWindowLabel(range, sampleInterval: sampleInterval) }

    /// Live windows read the in-memory history; stored ones the database, thinned to at most
    /// `HistorySlots.maxChartMarks` marks. Empty until the first read lands.
    func values(_ metric: HistoryMetric, live: TieredHistory) -> [Double?] {
        guard range.isPersistent else { return live.values(range).map { Optional($0) } }
        return recorder.marks(metric, range: range, maxMarks: HistorySlots.maxChartMarks)
    }

    /// The apps behind a stored window's marks; nil on live windows. CPU shares come with the Mac's
    /// total, so the chart can say how much the listed apps leave unexplained.
    func apps(_ kind: AppUsageKind, showsRest: Bool = true, format: @escaping (Double) -> String) -> ChartApps? {
        guard range.isPersistent else { return nil }
        let totals = kind == .cpu && showsRest
            ? recorder.marks(.cpu, range: range, maxMarks: HistorySlots.maxChartMarks) : nil
        return ChartApps(marks: recorder.topApps(kind, range: range), totals: totals, format: format)
    }

    /// The "Export CSV…" action of a card that charts `metrics`.
    func export(_ metrics: [HistoryMetric], history: HistoryStore) -> ChartExport {
        var live: [HistoryMetric: [Double]] = [:]
        var columns = metrics
        if HistoryRange.liveRanges.contains(range) {
            for metric in metrics {
                if let points = Self.livePoints(metric, history: history, range: range) { live[metric] = points }
            }
            // A metric with no RAM series (on_ac) would be an empty column.
            columns = metrics.filter { live[$0] != nil }
        }
        return ChartExport(metrics: columns, range: range, recorder: recorder, secondsPerPoint: secondsPerPoint, live: live)
    }

    /// The in-memory series behind a stored metric; nil for one with no live counterpart (`onAC`).
    private static func livePoints(_ metric: HistoryMetric, history: HistoryStore, range: HistoryRange) -> [Double]? {
        let tiers: TieredHistory
        switch metric {
        case .cpu: tiers = history.cpu
        case .cpuPerf: tiers = history.cpuPerformance
        case .cpuEff: tiers = history.cpuEfficiency
        case .gpu: tiers = history.gpu
        case .memory: tiers = history.memory
        case .diskRead: tiers = history.diskRead
        case .diskWrite: tiers = history.diskWrite
        case .netDown: tiers = history.netDown
        case .netUp: tiers = history.netUp
        case .ping: tiers = history.ping
        case .temperature: tiers = history.temperature
        case .systemPower: tiers = history.systemPower
        case .fanRPM: tiers = history.fanRPM
        case .batteryPercent: tiers = history.batteryPercent
        case .chargeLimit: tiers = history.chargeLimit
        case .onAC: return nil
        }
        return tiers.values(range)
    }

    var timing: ChartTiming {
        guard let tier = range.tier else { return ChartTiming(secondsPerPoint: secondsPerPoint) }
        let style: ChartClock.Style
        switch range {
        case .week: style = .week
        case .month: style = .month
        default: style = .day
        }
        let group = HistorySlots.groupSize(count: range.slotCount, maxMarks: HistorySlots.maxChartMarks)
        return ChartTiming(
            clock: ChartClock(tier: tier, group: group, style: style, twelveHour: twelveHour),
            alignedAt: recorder.windowEnd(range: range)
        )
    }
}

/// An app's share of the whole Mac's CPU.
func cpuShareLabel(_ percent: Double) -> String { String(format: "%.1f%%", percent) }

/// Mean of the slots that hold a value.
func average(_ values: [Double?]) -> Double? {
    let present = values.compactMap { $0 }
    return present.isEmpty ? nil : present.reduce(0, +) / Double(present.count)
}

/// Window label on the left, range picker on the right; sits under a chart.
private struct ChartFooter: View {
    let chart: ChartContext

    var body: some View {
        ZStack(alignment: .leading) {
            HistoryRangePicker(offersStoredRanges: chart.keepHistory)
            Text(chart.windowLabel)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
        }
    }
}

/// Row of module icons; the selected one sits on an accent-tinted pill.
private struct ModuleSwitcher: View {
    let modules: [ModuleID]
    @Binding var selection: ModuleID

    var body: some View {
        HStack(spacing: 2) {
            ForEach(modules) { id in
                Button {
                    selection = id
                } label: {
                    Image(systemName: ModuleStyle.symbol(for: id))
                        .font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .foregroundStyle(selection == id ? ModuleStyle.tint(for: id) : Color.secondary)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selection == id ? ModuleStyle.tint(for: id).opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(id.displayName)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }
}

enum ModuleStyle {
    static func symbol(for id: ModuleID) -> String {
        switch id {
        case .cpu: return "cpu"
        case .gpu: return "square.3.layers.3d"
        case .memory: return "memorychip"
        case .disks: return "internaldrive"
        case .network: return "network"
        case .sensors: return "thermometer.medium"
        case .power: return "battery.75"
        case .time: return "clock"
        case .weather: return "cloud.sun"
        }
    }

    static func tint(for id: ModuleID) -> Color {
        switch id {
        case .cpu: return .blue
        case .gpu: return .purple
        case .memory: return .green
        case .disks: return .teal
        case .network: return .indigo
        case .sensors: return .orange
        case .power: return .green
        case .time: return .pink
        case .weather: return .cyan
        }
    }
}

func processRows<Item: ProcessRowSource>(
    _ processes: [Item],
    limit: Int = 6,
    series: ProcessSeries,
    value: (Item) -> Double,
    childValue: (ProcessStat) -> Double = { _ in 0 },
    format: (Double) -> String
) -> [ProcessRowModel] {
    let top = Array(processes.prefix(limit))
    let peak = max(top.map(value).max() ?? 0, 0.0001)
    return top.map { p in
        let children = p.rowChildren.map { child in
            ProcessRowModel(
                id: "\(p.rowID)#\(child.pid)",
                primaryPID: child.pid,
                name: child.name,
                value: format(childValue(child)),
                fraction: 0,
                subject: .process(child)
            )
        }
        return ProcessRowModel(
            id: p.rowID,
            primaryPID: p.rowPID,
            name: p.rowName,
            value: format(value(p)),
            fraction: value(p) / peak,
            history: series.values(for: p.rowID),
            memberCount: p.rowMemberCount,
            children: children,
            hiddenChildCount: max(0, p.rowMemberCount - children.count),
            subject: p.rowSubject
        )
    }
}

/// The "Top Processes" card of the CPU and Memory popovers, with a header button that reveals a
/// search field. Searching lists the matches among every sampled process group instead of the top
/// rows; closing the field or the popover goes back to the top rows.
private struct SearchableProcessCard: View {
    let trailing: String
    let tint: Color
    var sparklineFromZero = true
    let topRows: [ProcessRowModel]
    /// The latest matches from the sampler, if any.
    let search: ProcessSearchResult?
    /// Rows for a result of the sampler's search.
    let searchRows: (ProcessSearchResult) -> [ProcessRowModel]
    /// Tells the sampler what to match; an empty string stops the search.
    let setQuery: (String) -> Void

    @State private var isSearching = false
    @State private var query = ""
    @State private var pending: Task<Void, Never>?
    @FocusState private var fieldFocused: Bool

    private var normalized: String { ProcessSearch.normalize(query) }
    private var isMatching: Bool { isSearching && !normalized.isEmpty }

    var body: some View {
        PopoverCard(title: "Top Processes", trailing: trailing, searchActive: Binding(
            get: { isSearching },
            set: { open in
                isSearching = open
                if open { fieldFocused = true } else { close() }
            }
        )) {
            if isSearching {
                field
            }
            if isMatching {
                let result = search
                let rows = result.map(searchRows) ?? []
                ProcessList(
                    rows: rows, tint: tint, sparklineFromZero: sparklineFromZero,
                    reservedRows: max(1, rows.count),
                    emptyMessage: result?.query == normalized ? "No matching processes" : "Searching…"
                )
                if let result, result.totalMatches > rows.count {
                    Text(LF("Showing %d of %d. Refine the search.", rows.count, result.totalMatches))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            } else {
                ProcessList(rows: topRows, tint: tint, sparklineFromZero: sparklineFromZero)
            }
        }
        .onChange(of: query) { _ in schedule() }
        .onDisappear { close() }
    }

    private var field: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            TextField(L("Name or PID"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .focused($fieldFocused)
                .onExitCommand { isSearching = false; close() }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(L("Clear search"))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
        .onAppear { fieldFocused = true }
    }

    /// Sends the query after typing pauses, so each keystroke does not start a process pass.
    private func schedule() {
        pending?.cancel()
        let value = normalized
        guard isSearching, !value.isEmpty else {
            pending = nil
            setQuery("")
            return
        }
        pending = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            setQuery(value)
        }
    }

    private func close() {
        pending?.cancel()
        pending = nil
        query = ""
        setQuery("")
    }
}

// MARK: - Testable logic

/// Chart window rules shared by the popovers.
enum ChartRules {
    /// With history off the stored windows are not offered; a remembered one reads as 1h.
    static func effectiveRange(stored: HistoryRange, keepHistory: Bool) -> HistoryRange {
        stored.isPersistent && !keepHistory ? .hour : stored
    }
}

enum CPULogic {
    /// "5 performance · 6 efficiency cores"; a middle or unknown tier is listed only when present.
    static func coreSummary(performance: Int, middle: Int, efficiency: Int, other: Int) -> String {
        let total = performance + middle + efficiency + other
        if middle == 0 && other == 0 {
            return efficiency > 0 ? LF("%d performance · %d efficiency cores", performance, efficiency) : LF("%d cores", total)
        }
        var parts = [LF("%d performance cores", performance)]
        if middle > 0 { parts.append(LF("%d middle cores", middle)) }
        if efficiency > 0 { parts.append(LF("%d efficiency cores", efficiency)) }
        if other > 0 { parts.append(LF("%d other cores", other)) }
        return parts.joined(separator: " · ")
    }
}

enum NetworkLogic {
    static func connectionName(_ network: NetworkSample) -> String {
        if !network.wifiSSID.isEmpty { return network.wifiSSID }
        if !network.wifiInterfaceName.isEmpty, network.wifiInterfaceName == network.primaryInterface { return "Wi-Fi" }
        return network.primaryInterface.isEmpty ? "Not connected" : network.primaryInterface
    }

    /// The header's second line; an English key when there is no internet.
    static func subtitle(_ network: NetworkSample) -> String {
        network.isInternetReachable
            ? connectionName(network) + (network.isVPNConnected ? " · VPN" : "")
            : "No internet connection"
    }

    /// Interfaces that are up and have an address.
    static func listedInterfaces(_ interfaces: [NetworkInterfaceStat]) -> [NetworkInterfaceStat] {
        interfaces.filter { $0.isUp && !($0.ipv4Addresses.isEmpty && $0.ipv6Addresses.isEmpty) }
    }

    /// The card shows once ports were scanned and there is a listener or a pinned port to list.
    static func showsPortsCard(ports: [ListeningPort]?, pinned: [UInt16]) -> Bool {
        guard let ports else { return false }
        return !ports.isEmpty || !pinned.isEmpty
    }
}

enum SensorsLogic {
    static func temperatures(_ sensors: SensorsSample, mode: SensorDetailMode) -> [SensorReading] {
        let temps = sensors.sensors.filter { $0.kind == .temperature && $0.id != SensorsSample.hottestSensorID }
        return mode == .simple ? temps.filter(\.isSimple) : temps
    }

    static func powerReadings(_ sensors: SensorsSample, mode: SensorDetailMode) -> [SensorReading] {
        sensors.sensors.filter { $0.kind != .temperature && (mode == .detailed || $0.isSimple) }
    }

    /// Mean fan speed; nil with no fans.
    static func fanAverage(_ fans: [FanReading]) -> Double? {
        fans.isEmpty ? nil : fans.map(\.currentRPM).reduce(0, +) / Double(fans.count)
    }

    /// An English key ("Off") or the rounded speed.
    static func fanAverageText(_ average: Double) -> String {
        average < 1 ? "Off" : "\(Int(average)) rpm"
    }

    /// At least 1000 rpm, so idle fans read "1000, 500, 0" rather than "1, 0, 0".
    static func fanChartMax(_ values: [Double?]) -> Double {
        max(1000, (values.compactMap { $0 }.max() ?? 0) * 1.15)
    }

    static func temperatureChartMax(_ values: [Double?]) -> Double {
        max(100, (values.compactMap { $0 }.max() ?? 0) + 5)
    }

    /// A stored window shows its card while the first read is pending, so the range picker stays reachable.
    static func showsHistoryCard(values: [Double?], range: HistoryRange) -> Bool {
        !values.isEmpty || range.isPersistent
    }

    static func format(_ reading: SensorReading, temperatureUnit: TemperatureUnit) -> String {
        switch reading.kind {
        case .temperature: return StatUnitFormatter.formatTemperature(reading.value, unit: temperatureUnit)
        case .voltage: return String(format: "%.2f V", reading.value)
        case .amperage: return String(format: "%.2f A", reading.value)
        case .power: return String(format: "%.1f W", reading.value)
        case .frequency: return String(format: "%.0f MHz", reading.value)
        }
    }
}

enum PowerLogic {
    /// What the battery chart's "Export CSV…" writes: the charge, whether it was on AC, and the limit.
    static let batteryChartMetrics: [HistoryMetric] = [.batteryPercent, .onAC, .chargeLimit]

    static func stateText(_ battery: BatterySample) -> String {
        // The Mac runs on the battery on purpose; "On battery" would read as an unplugged cable.
        if battery.adapterPausedByAtoBar { return "Discharging" }
        switch battery.state {
        case .charging: return "Charging"
        case .charged: return "Fully charged"
        case .paused: return "Plugged in, not charging"
        case .draining: return "On battery"
        case .unknown: return battery.isPluggedIn ? "Plugged in" : "On battery"
        }
    }

    /// "20.1 V · 0.55 A · 11.2 W in" from the SMC adapter readings.
    /// While AtoBar holds the adapter cut (`adapterPaused`), the adapter's watts, volts and amps are
    /// left out: they can still be the last values from before the cut.
    static func electricalStrip(_ sensors: SensorsSample, adapterPaused: Bool = false) -> [String] {
        let watts = { (v: Double) in String(format: "%.1f W", v) }
        var parts: [String] = []
        if !adapterPaused {
            if let w = sensors.reading(id: "PDTR")?.value, w > 0.1 { parts.append(LF("%@ in", watts(w))) }
            if let v = sensors.reading(id: "VD0R")?.value, v > 0.1 { parts.append(String(format: "%.1f V", v)) }
            if let a = sensors.reading(id: "ID0R")?.value, a > 0.01 { parts.append(String(format: "%.2f A", a)) }
        }
        if let b = sensors.reading(id: "PPBR")?.value, abs(b) > 0.1 { parts.append(LF("battery %@", watts(b))) }
        return parts
    }

    /// Red when the battery is nearly empty and nothing charges it.
    static func isLow(_ battery: BatterySample) -> Bool {
        battery.chargePercent <= 20 && !battery.hasExternalPower
    }

    /// The caption over the time readout (an English key).
    static func remainingCaption(_ battery: BatterySample) -> String {
        // The state may still be the charge before the cut: never "Full" or "Until full" then.
        if battery.adapterPausedByAtoBar { return "Remaining" }
        if battery.state == .charged { return "Full" }
        if battery.showsChargingSigns { return "Until full" }
        // Held at a limit: there is no time to show, only the charge.
        return battery.isOnCharger ? "Plugged in, not charging" : "Remaining"
    }

    /// Both exist on macOS 13.
    static func headerSymbol(_ battery: BatterySample) -> String {
        battery.isOnCharger ? "powerplug" : "battery.75"
    }

    /// Where the power comes from (an English key).
    static func sourceText(_ battery: BatterySample) -> String {
        if battery.adapterPausedByAtoBar { return "Adapter paused" }
        return battery.isPluggedIn ? "Adapter" : "Battery"
    }

    static func remainingValue(_ battery: BatterySample) -> String {
        // Time to empty only, and only when the state says the battery is draining.
        if battery.adapterPausedByAtoBar {
            return StatUnitFormatter.formatMinutes(battery.state == .draining ? battery.timeRemainingMinutes : nil)
        }
        // macOS can call the battery charged a little below 100.
        if battery.state == .charged { return String(format: "%.0f%%", battery.chargePercent) }
        if battery.isOnCharger && !battery.showsChargingSigns { return String(format: "%.0f%%", battery.chargePercent) }
        return StatUnitFormatter.formatMinutes(battery.timeRemainingMinutes)
    }
}

enum DiskLogic {
    /// The volume the header describes: the one mounted at "/", else the first.
    static func bootVolume(_ volumes: [DiskVolumeStat]) -> DiskVolumeStat? {
        volumes.first { $0.mountPath == "/" } ?? volumes.first
    }

    /// Used bytes without the purgeable part, which the bar draws hatched.
    static func solidUsedBytes(used: UInt64, purgeable: UInt64) -> UInt64 {
        used > purgeable ? used - purgeable : used
    }

    /// The accent until a volume is 85% full, then yellow or red.
    static func volumeColor(usedPercent: Double, tint: Color) -> Color {
        usedPercent >= 85 ? Severity.fill(usedPercent, warn: 85, critical: 95) : tint
    }
}

enum MemoryLogic {
    /// Cached memory counts inside free; the bar draws it apart from the truly free rest.
    static func freeSplit(free: UInt64, cached: UInt64) -> (cached: UInt64, trulyFree: UInt64) {
        let cached = min(cached, free)
        return (cached, free - cached)
    }
}

private let percent: (Double) -> String = { String(format: "%.0f%%", $0) }

// MARK: - CPU

private struct CPUPopoverSection: View {
    let cpu: CPUSample
    let history: HistoryStore
    let chart: ChartContext
    let search: ProcessSearchResult?
    let setSearchQuery: (String) -> Void
    @State private var selectedSeries = "total"

    private var tint: Color { ModuleStyle.tint(for: .cpu) }

    private var tiles: [MetricTile] {
        [
            MetricTile(id: "total", label: "TOTAL", value: percent(cpu.totalPercent),
                       values: history.cpu.values(.minute), color: tint, maxValue: 100),
            MetricTile(id: "performance", label: "PERFORMANCE", value: percent(cpu.performancePercent),
                       values: history.cpuPerformance.values(.minute), color: .indigo, maxValue: 100),
            MetricTile(id: "efficiency", label: "EFFICIENCY", value: percent(cpu.efficiencyPercent),
                       values: history.cpuEfficiency.values(.minute), color: .teal, maxValue: 100)
        ]
    }

    private var selected: (values: [Double?], color: Color) {
        switch selectedSeries {
        case "performance": return (chart.values(.cpuPerf, live: history.cpuPerformance), .indigo)
        case "efficiency": return (chart.values(.cpuEff, live: history.cpuEfficiency), .teal)
        default: return (chart.values(.cpu, live: history.cpu), tint)
        }
    }

    var body: some View {
        let pCores = cpu.cores.filter { $0.kind == .performance }.count
        let mCores = cpu.cores.filter { $0.kind == .middle }.count
        let oCores = cpu.cores.filter { $0.kind == .other }.count
        let eCores = cpu.cores.filter { $0.kind == .efficiency }.count
        let load = Verdict.load(cpu.loadAverage1m / Double(max(1, cpu.cores.count)))
        let selected = self.selected

        MetricHeader(
            symbol: ModuleStyle.symbol(for: .cpu),
            title: "CPU",
            subtitle: CPULogic.coreSummary(performance: pCores, middle: mCores, efficiency: eCores, other: oCores),
            value: percent(cpu.totalPercent),
            valueColor: Severity.color(cpu.totalPercent, warn: 80, critical: 95),
            tint: tint
        )

        PopoverCard(title: "Usage", trailing: trendSummary(selected.values, format: percent)) {
            if eCores > 0 {
                MetricTileRow(tiles: tiles, selection: $selectedSeries)
            }
            HistoryChart(
                series: [ChartSeries(id: selectedSeries, values: selected.values, color: selected.color)],
                maxValue: 100,
                timing: chart.timing,
                axisLabel: percent,
                valueLabel: { String(format: "%.1f%%", $0) },
                export: { chart.export([.cpu, .cpuPerf, .cpuEff], history: history) },
                // The P and E series are not on the whole-Mac scale the shares add up to.
                apps: chart.apps(.cpu, showsRest: selectedSeries == "total", format: cpuShareLabel)
            )
            .equatable()
            ChartFooter(chart: chart)
            StatGrid(items: [
                StatItem(label: "User", value: String(format: "%.1f%%", cpu.userPercent), dot: tint),
                StatItem(label: "System", value: String(format: "%.1f%%", cpu.systemPercent), dot: .red),
                StatItem(label: "Idle", value: String(format: "%.1f%%", cpu.idlePercent))
            ])
        }

        if cpu.eClusterMHz != nil || cpu.pClusterMHz != nil {
            PopoverCard(title: "Frequency") {
                if let mhz = cpu.eClusterMHz {
                    FactRow(label: "E-cluster", value: String(format: "%.0f MHz", mhz))
                }
                if let mhz = cpu.pClusterMHz {
                    FactRow(label: "P-cluster", value: String(format: "%.0f MHz", mhz))
                }
            }
        }

        if !cpu.cores.isEmpty {
            PopoverCard(title: "Cores", trailing: LF("%d cores", cpu.cores.count)) {
                CoreBars(cores: cpu.cores, tint: tint)
            }
        }

        PopoverCard(title: "Load Average", trailing: load.title, trailingColor: load.color) {
            StatGrid(items: [
                StatItem(label: "1 min", value: String(format: "%.2f", cpu.loadAverage1m)),
                StatItem(label: "5 min", value: String(format: "%.2f", cpu.loadAverage5m)),
                StatItem(label: "15 min", value: String(format: "%.2f", cpu.loadAverage15m))
            ])
        }

        let cpuRows = { (groups: [ProcessGroup], limit: Int) in
            processRows(groups, limit: limit, series: history.processCPU, value: \.cpuPercent, childValue: \.cpuPercent) { String(format: "%.1f%%", $0) }
        }
        SearchableProcessCard(
            trailing: "CPU", tint: tint,
            topRows: cpuRows(cpu.topProcesses, 6),
            search: search,
            searchRows: { cpuRows($0.cpu, ProcessSearch.maxResults) },
            setQuery: setSearchQuery
        )
    }
}

/// One bar per core, colored and lettered by cluster tier.
private struct CoreBars: View {
    let cores: [CoreLoadSample]
    let tint: Color

    private static func color(_ kind: CoreKind) -> Color {
        switch kind {
        case .performance: return .indigo
        case .efficiency: return .teal
        case .middle: return .purple
        case .other: return .gray
        }
    }

    private static func letter(_ kind: CoreKind) -> String {
        switch kind {
        case .performance: return "P"
        case .efficiency: return "E"
        case .middle: return "M"
        case .other: return "?"
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(cores) { core in
                    GeometryReader { geo in
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Self.color(core.kind))
                                .frame(height: max(2, geo.size.height * CGFloat(core.total / 100)))
                        }
                    }
                    .help(LF("Core %d: %.0f%%", core.id, core.total))
                }
            }
            .frame(height: 38)
            HStack(spacing: 3) {
                ForEach(cores) { core in
                    Text(Self.letter(core.kind))
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

// MARK: - GPU

private struct GPUPopoverSection: View {
    let gpu: GPUSample
    let history: HistoryStore
    let chart: ChartContext
    let units: UnitPreferences

    var body: some View {
        let tint = ModuleStyle.tint(for: .gpu)
        let values = chart.values(.gpu, live: history.gpu)
        MetricHeader(
            symbol: ModuleStyle.symbol(for: .gpu),
            title: "GPU",
            subtitle: gpu.deviceName,
            value: percent(gpu.utilizationPercent),
            tint: tint
        )
        PopoverCard(title: "Utilization", trailing: trendSummary(values, format: percent)) {
            HistoryChart(
                series: [ChartSeries(id: "gpu", values: values, color: tint)],
                maxValue: 100,
                timing: chart.timing,
                axisLabel: percent,
                export: { chart.export([.gpu], history: history) }
            )
            .equatable()
            ChartFooter(chart: chart)
            StatGrid(items: [
                StatItem(label: "Device", value: percent(gpu.utilizationPercent), dot: tint),
                StatItem(label: "Renderer", value: percent(gpu.rendererPercent)),
                StatItem(label: "Tiler", value: percent(gpu.tilerPercent))
            ])
        }
        if gpu.frequencyMHz != nil || gpu.powerWatts != nil || gpu.framesPerSecond > 0 {
            PopoverCard(title: "Clock and power") {
                if let mhz = gpu.frequencyMHz {
                    FactRow(label: "Frequency", value: String(format: "%.0f MHz", mhz))
                }
                if let watts = gpu.powerWatts {
                    FactRow(label: "Power draw", value: String(format: "%.2f W", watts))
                }
                // Apple GPUs report no frame rate; shown only when a driver does.
                if gpu.framesPerSecond > 0 {
                    FactRow(label: "Frame rate", value: String(format: "%.0f FPS", gpu.framesPerSecond))
                }
            }
        }
        if gpu.memoryTotalBytes > 0 {
            PopoverCard(title: "Memory") {
                CapacityBar(fraction: Double(gpu.memoryUsedBytes) / Double(max(1, gpu.memoryTotalBytes)), color: tint)
                FactRow(
                    label: "In use",
                    value: LF("%@ of %@", StatUnitFormatter.formatBytes(gpu.memoryUsedBytes, base: units.capacity), StatUnitFormatter.formatBytes(gpu.memoryTotalBytes, base: units.capacity))
                )
            }
        }
    }
}

// MARK: - Memory

private struct MemoryPopoverSection: View {
    let memory: MemorySample
    let history: HistoryStore
    let chart: ChartContext
    let units: UnitPreferences
    let search: ProcessSearchResult?
    let setSearchQuery: (String) -> Void

    var body: some View {
        let tint = ModuleStyle.tint(for: .memory)
        let pressure = Verdict.memoryPressure(level: memory.pressureLevel)
        let total = Double(max(1, memory.totalBytes))
        let fmt = { (b: UInt64) in StatUnitFormatter.formatBytes(b, base: units.capacity) }
        let (cached, trulyFree) = MemoryLogic.freeSplit(free: memory.freeBytes, cached: memory.cachedBytes)
        let values = chart.values(.memory, live: history.memory)

        MetricHeader(
            symbol: ModuleStyle.symbol(for: .memory),
            title: "Memory",
            subtitle: LF("%@ of %@ used", fmt(memory.usedBytes), fmt(memory.totalBytes)),
            value: percent(memory.pressurePercent),
            valueColor: memory.pressureLevel >= 2 ? pressure.color : .primary,
            tint: tint
        )

        PopoverCard(title: "Composition") {
            SegmentedUsageBar(
                segments: [
                    UsageSegment(label: "App", fraction: Double(memory.appBytes) / total, color: tint, detail: fmt(memory.appBytes)),
                    UsageSegment(label: "Wired", fraction: Double(memory.wiredBytes) / total, color: tint.opacity(0.65), detail: fmt(memory.wiredBytes)),
                    UsageSegment(label: "Compressed", fraction: Double(memory.compressedBytes) / total, color: tint.opacity(0.4), detail: fmt(memory.compressedBytes)),
                    UsageSegment(label: "Cached", fraction: Double(cached) / total, color: tint, detail: fmt(cached), hatched: true),
                    UsageSegment(label: "Free", fraction: Double(trulyFree) / total, color: Color.primary.opacity(0.2), detail: fmt(trulyFree))
                ],
                legendColumns: 3
            )
            Text("Cached memory is reclaimed automatically when apps need it.")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
        }

        PopoverCard(title: "Pressure", trailing: pressure.title, trailingColor: pressure.color) {
            HistoryChart(
                series: [ChartSeries(id: "mem", values: values, color: memory.pressureLevel >= 2 ? pressure.color : tint)],
                maxValue: 100,
                timing: chart.timing,
                axisLabel: percent,
                export: { chart.export([.memory], history: history) },
                apps: chart.apps(.memory) { fmt(UInt64($0)) }
            )
            .equatable()
            ChartFooter(chart: chart)
            StatGrid(items: [
                StatItem(label: "Swap", value: fmt(memory.swapUsedBytes)),
                StatItem(label: "Page ins/s", value: String(format: "%.0f", memory.pageInsPerSec)),
                StatItem(label: "Page outs/s", value: String(format: "%.0f", memory.pageOutsPerSec))
            ])
        }

        let memoryRows = { (groups: [ProcessGroup], limit: Int) in
            processRows(groups, limit: limit, series: history.processMemory, value: { Double($0.memoryBytes) }, childValue: { Double($0.memoryBytes) }) { fmt(UInt64($0)) }
        }
        SearchableProcessCard(
            trailing: "Memory", tint: tint, sparklineFromZero: false,
            topRows: memoryRows(memory.topProcesses, 6),
            search: search,
            searchRows: { memoryRows($0.memory, ProcessSearch.maxResults) },
            setQuery: setSearchQuery
        )
    }
}

// MARK: - Disks

private struct DiskPopoverSection: View {
    let disk: DiskSample
    let history: HistoryStore
    let chart: ChartContext
    let units: UnitPreferences
    let config: ModuleConfig
    @StateObject private var ejectState = VolumeEjectState()

    var body: some View {
        let tint = ModuleStyle.tint(for: .disks)
        let boot = DiskLogic.bootVolume(disk.volumes)
        let rate = { (v: Double) in StatUnitFormatter.formatBandwidth(v, unit: .bytes) }
        let compact = { (v: Double) in StatUnitFormatter.formatCompactRate(v, unit: .bytes) }
        let fmt = { (b: UInt64) in StatUnitFormatter.formatBytes(b, base: units.capacity) }

        MetricHeader(
            symbol: ModuleStyle.symbol(for: .disks),
            title: "Disks",
            subtitle: boot.map { LF("%@ · %@ available", $0.name, fmt($0.freeBytes + $0.purgeableBytes)) } ?? "No volumes",
            value: boot.map { percent($0.usedPercent) } ?? "--",
            tint: tint
        )

        let export: @MainActor () -> ChartExport = { chart.export([.diskRead, .diskWrite], history: history) }
        PopoverCard(title: "Activity") {
            SeriesPanel(label: "Read", current: rate(disk.readBytesPerSec), values: chart.values(.diskRead, live: history.diskRead),
                        color: tint, floor: 1_048_576, timing: chart.timing,
                        export: export, format: compact)
            SeriesPanel(label: "Write", current: rate(disk.writeBytesPerSec), values: chart.values(.diskWrite, live: history.diskWrite),
                        color: .orange, floor: 1_048_576, timing: chart.timing,
                        export: export, format: compact)
            ChartFooter(chart: chart)
        }

        if !disk.topProcesses.isEmpty {
            PopoverCard(title: "Top apps by disk activity") {
                ProcessList(
                    rows: processRows(disk.topProcesses, series: history.processDisk,
                                      value: { $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec },
                                      childValue: { $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec }) { rate($0) },
                    tint: tint
                )
            }
        }

        PopoverCard(title: "Volumes") {
            ForEach(disk.volumes) { vol in
                let total = Double(max(1, vol.totalBytes))
                let solidUsed = DiskLogic.solidUsedBytes(used: vol.usedBytes, purgeable: vol.purgeableBytes)
                let color = DiskLogic.volumeColor(usedPercent: vol.usedPercent, tint: tint)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(vol.name).font(.system(size: 11, weight: .medium))
                        Spacer()
                        Text("\(fmt(vol.freeBytes)) free of \(fmt(vol.totalBytes))")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.secondary)
                        VolumeActionButtons(volume: vol, state: ejectState)
                    }
                    CapacityBar(
                        fraction: Double(solidUsed) / total,
                        color: color,
                        hatchedFraction: Double(vol.purgeableBytes) / total,
                        height: 6
                    )
                    if vol.purgeableBytes > 0 {
                        HStack(spacing: 4) {
                            HatchPattern(spacing: 2.5)
                                .stroke(color.opacity(0.8), lineWidth: 0.8)
                                .frame(width: 10, height: 6)
                                .clipShape(RoundedRectangle(cornerRadius: 1.5))
                            Text("\(fmt(vol.purgeableBytes)) purgeable")
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if ejectState.phase(for: vol.id) == .failed {
                        Text("Disk is in use")
                            .font(.system(size: 10))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
        .onAppear { ejectState.prune(volumes: disk.volumes) }
        .onChange(of: disk.volumes) { ejectState.prune(volumes: $0) }

        if config.monitorSMARTDisks, !disk.smartDisks.isEmpty {
            PopoverCard(title: "Drive health") {
                ForEach(disk.smartDisks) { drive in
                    DriveHealthRows(drive: drive, formatBytes: fmt, temperatureUnit: units.temperature)
                }
            }
        }
    }
}

/// One drive in the Drive health card: name and verdict badge, then each reading the drive reports.
struct DriveHealthRows: View {
    let drive: SMARTDiskStatus
    let formatBytes: (UInt64) -> String
    let temperatureUnit: TemperatureUnit

    static func badge(for health: DriveHealth) -> (title: String, color: Color) {
        switch health {
        case .healthy: return ("Healthy", .green)
        case .worn: return ("Worn", .orange)
        case .warning: return ("Warning", .red)
        case .unknown: return ("No health data", .secondary)
        }
    }

    private var badge: (title: String, color: Color) { Self.badge(for: drive.health) }

    var body: some View {
        FactRow(label: drive.deviceName, value: badge.title, valueColor: badge.color)
        if let temp = drive.temperatureCelsius {
            FactRow(label: "Temperature", value: StatUnitFormatter.formatTemperature(temp, unit: temperatureUnit))
        }
        if let life = drive.lifeUsedPercent {
            FactRow(label: "Life used", value: "\(life)%")
        }
        if let written = drive.dataWrittenBytes {
            FactRow(label: "Data written", value: formatBytes(written))
        }
        if let hours = drive.powerOnHours {
            FactRow(label: "Power-on hours", value: "\(hours)")
        }
        if let unsafe = drive.unsafeShutdowns {
            FactRow(label: "Unsafe shutdowns", value: "\(unsafe)")
        }
        if let errors = drive.mediaErrors {
            FactRow(label: "Media errors", value: "\(errors)")
        }
    }
}

// MARK: - Network

private struct NetworkPopoverSection: View {
    let network: NetworkSample
    let history: HistoryStore
    let chart: ChartContext
    let units: UnitPreferences
    let docker: DockerClient
    /// `AppSettings.fetchPublicIP`: while false the app never asks an IP service for the address.
    @Binding var fetchPublicIP: Bool
    /// `AppSettings.pinnedPorts`.
    @Binding var pinnedPorts: [UInt16]
    /// `AppSettings.portsView`.
    @Binding var portsView: PortsView
    @ObservedObject private var wifiAccess = WiFiNameAccess.shared

    var body: some View {
        let tint = ModuleStyle.tint(for: .network)
        let rate = { (v: Double) in StatUnitFormatter.formatBandwidth(v, unit: units.bandwidth) }
        let compact = { (v: Double) in StatUnitFormatter.formatCompactRate(v, unit: units.bandwidth) }
        let ms = { (v: Double) in String(format: "%.0f ms", v) }
        let onWiFi = !network.wifiInterfaceName.isEmpty

        MetricHeader(
            symbol: onWiFi ? "wifi" : ModuleStyle.symbol(for: .network),
            title: "Network",
            subtitle: NetworkLogic.subtitle(network),
            value: rate(network.downloadBytesPerSec),
            tint: tint
        )

        let export: @MainActor () -> ChartExport = { chart.export([.netDown, .netUp, .ping], history: history) }
        PopoverCard(title: "Throughput") {
            SeriesPanel(label: "Download", current: rate(network.downloadBytesPerSec), values: chart.values(.netDown, live: history.netDown),
                        color: tint, timing: chart.timing,
                        export: export, format: compact)
            SeriesPanel(label: "Upload", current: rate(network.uploadBytesPerSec), values: chart.values(.netUp, live: history.netUp),
                        color: .orange, timing: chart.timing,
                        export: export, format: compact)
            ChartFooter(chart: chart)
        }

        // High up, so it shows without scrolling: the ports and projects are what people open this for.
        if NetworkLogic.showsPortsCard(ports: network.listeningPorts, pinned: pinnedPorts), let ports = network.listeningPorts {
            ListeningPortsCard(
                ports: ports,
                projects: network.projects,
                pinned: pinnedPorts,
                capacity: units.capacity,
                view: $portsView,
                togglePin: { pinnedPorts = PinnedPorts.toggled(pinnedPorts, port: $0) },
                docker: docker
            )
        }

        if let ping = network.pingLatencyMs {
            let verdict = Verdict.latency(ping)
            let pings = chart.values(.ping, live: history.ping)
            PopoverCard(title: "Latency", trailing: verdict.title, trailingColor: verdict.color) {
                PairStats(items: [
                    StatItem(label: "Now", value: ms(ping)),
                    StatItem(label: "Average", value: average(pings).map(ms) ?? "--"),
                    StatItem(label: "Peak", value: pings.compactMap { $0 }.max().map(ms) ?? "--")
                ])
                HistoryChart(
                    series: [ChartSeries(id: "ping", values: pings, color: verdict.color)],
                    height: 34,
                    showAxis: false,
                    timing: chart.timing,
                    axisLabel: ms,
                    export: export
                )
                .equatable()
            }
        }

        if onWiFi {
            PopoverCard(title: "Wi-Fi") {
                if network.wifiSSID.isEmpty {
                    HStack {
                        Text("Network")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            wifiAccess.request()
                        } label: {
                            Label(L(wifiAccess.isDenied ? "Allow in Settings…" : "Show Name"), systemImage: "location")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 11, weight: .medium))
                            .help("macOS shows the Wi-Fi name only to apps with Location access.")
                    }
                } else {
                    FactRow(label: "Network", value: network.wifiSSID, copyValue: network.wifiSSID)
                }
                if let rssi = network.wifiRSSI {
                    VerdictRow(label: "Signal", verdict: .wifiSignal(rssi: rssi), value: "\(rssi) dBm")
                }
                if let mbps = network.wifiTransmitRateMbps, mbps > 0 {
                    FactRow(label: "Link rate", value: String(format: "%.0f Mbps", mbps))
                }
                FactRow(label: "Interface", value: network.wifiInterfaceName)
            }
        }

        PopoverCard(title: "Connection") {
            FactRow(label: "Status", value: network.isInternetReachable ? "Connected" : "Offline", valueColor: network.isInternetReachable ? .green : .red)
            if fetchPublicIP {
                FactRow(
                    label: "Public IP",
                    value: network.publicIPAddress.isEmpty ? "--" : network.publicIPAddress,
                    copyValue: network.publicIPAddress.isEmpty ? nil : network.publicIPAddress
                )
            } else {
                HStack {
                    FactRow(label: "Public IP", value: "Off")
                    Button("Turn On") { fetchPublicIP = true }
                        .controlSize(.small)
                        .help("Asks api.ipify.org for your public address every few minutes. Also in Settings > Menu Bar > Network.")
                }
            }
            ForEach(NetworkLogic.listedInterfaces(network.interfaces)) { iface in
                let addresses = iface.ipv4Addresses + iface.ipv6Addresses
                ForEach(Array(addresses.enumerated()), id: \.offset) { index, address in
                    FactRow(
                        label: index == 0 ? iface.name + (iface.isVPN ? " (VPN)" : "") : "",
                        value: address,
                        copyValue: address
                    )
                }
            }
        }

        if !network.topProcesses.isEmpty {
            PopoverCard(title: "Top Processes", trailing: "Traffic") {
                ProcessList(
                    rows: processRows(network.topProcesses, series: history.processNetwork, value: \.netBytesPerSec) { rate($0) },
                    tint: tint
                )
            }
        }
    }
}

// MARK: - Sensors

private struct SensorsPopoverSection: View {
    let sensors: SensorsSample
    let history: HistoryStore
    let chart: ChartContext
    let config: ModuleConfig
    let units: UnitPreferences
    let fanMode: FanModeController?
    let onCheckFanControl: () -> Void
    let onInstallFanControl: (() -> Void)?
    @ObservedObject private var helperInstaller = FanHelperInstallController.shared

    private var temperatures: [SensorReading] { SensorsLogic.temperatures(sensors, mode: config.sensorMode) }

    private var powerReadings: [SensorReading] { SensorsLogic.powerReadings(sensors, mode: config.sensorMode) }

    private func fmtTemp(_ v: Double) -> String {
        StatUnitFormatter.formatTemperature(v, unit: units.temperature)
    }

    private func rpm(_ v: Double) -> String { "\(Int(v)) rpm" }

    var body: some View {
        let tint = ModuleStyle.tint(for: .sensors)
        let cpuTemp = sensors.cpuTemperatureCelsius
        let fanAverage = SensorsLogic.fanAverage(sensors.fans)

        MetricHeader(
            symbol: ModuleStyle.symbol(for: .sensors),
            title: "Sensors",
            subtitle: LF("%d temperatures · %d fans", temperatures.count, sensors.fans.count),
            value: "",
            tint: tint
        )

        if let cpuTemp {
            let verdict = Verdict.temperature(cpuTemp)
            PopoverCard {
                HStack(spacing: 14) {
                    ArcGauge(
                        value: cpuTemp,
                        range: 20...110,
                        label: fmtTemp(cpuTemp),
                        caption: verdict.title,
                        captionColor: verdict.color,
                        warn: 75,
                        critical: 90,
                        size: 84
                    )
                    VStack(alignment: .leading, spacing: 5) {
                        Text("CPU TEMPERATURE")
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.5)
                            .foregroundStyle(.secondary)
                        if let hottest = sensors.maxTemperatureCelsius {
                            FactRow(label: "Hottest", value: fmtTemp(hottest), valueColor: Severity.color(hottest, warn: 75, critical: 90))
                        }
                        if let gpu = sensors.reading(id: "group.gpu")?.value {
                            FactRow(label: "GPU", value: fmtTemp(gpu))
                        }
                        if let fanAverage {
                            FactRow(label: "Fans", value: SensorsLogic.fanAverageText(fanAverage))
                        }
                        if let watts = sensors.reading(id: "PSTR")?.value {
                            FactRow(label: "Power", value: String(format: "%.1f W", watts))
                        }
                    }
                }
            }
        }

        if !sensors.fans.isEmpty {
            FansCard(
                sensors: sensors,
                tint: tint,
                fanMode: fanMode,
                onCheckFanControl: onCheckFanControl,
                onInstallFanControl: onInstallFanControl,
                installTitle: FanHelperInstallController.buttonTitle(for: helperInstaller.helper, isShort: true),
                offersUpdate: helperInstaller.helper == .outdated,
                isInstallingFanControl: helperInstaller.isBusy,
                installError: helperInstaller.errorMessage
            )
            .onAppear { helperInstaller.askHelper() }
            let fanHistory = chart.values(.fanRPM, live: history.fanRPM)
            PopoverCard(title: "Fan speed", trailing: trendSummary(fanHistory, format: rpm)) {
                HistoryChart(
                    series: [ChartSeries(id: "fan", values: fanHistory, color: tint)],
                    maxValue: SensorsLogic.fanChartMax(fanHistory),
                    height: 56,
                    timing: chart.timing,
                    axisLabel: { "\(Int($0))" },
                    valueLabel: rpm,
                    export: { chart.export([.fanRPM], history: history) }
                )
                .equatable()
                ChartFooter(chart: chart)
            }
        }

        let tempHistory = chart.values(.temperature, live: history.temperature)
        if SensorsLogic.showsHistoryCard(values: tempHistory, range: chart.range) {
            PopoverCard(title: "History", trailing: trendSummary(tempHistory, format: fmtTemp)) {
                HistoryChart(
                    series: [ChartSeries(id: "temp", values: tempHistory, color: tint)],
                    maxValue: SensorsLogic.temperatureChartMax(tempHistory),
                    height: 60,
                    timing: chart.timing,
                    axisLabel: { "\(Int(units.temperature.fromCelsius($0).rounded()))\(units.temperature.symbol)" },
                    valueLabel: fmtTemp,
                    export: { chart.export([.temperature], history: history) },
                    // Heat follows load: the apps using the most CPU then.
                    apps: chart.apps(.cpu, format: cpuShareLabel)
                )
                .equatable()
                ChartFooter(chart: chart)
            }
        }

        if !temperatures.isEmpty {
            PopoverCard(title: "Temperatures", trailing: config.sensorMode == .simple ? "Simple" : "Detailed") {
                ForEach(temperatures) { s in
                    HStack(spacing: 8) {
                        Text(L(s.label))
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        CapacityBar(fraction: s.value / 110, color: Severity.fill(s.value, warn: 75, critical: 90))
                            .frame(width: 70)
                        Text(fmtTemp(s.value))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(Severity.color(s.value, warn: 75, critical: 90))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
        }

        if !powerReadings.isEmpty {
            PopoverCard(title: "Power") {
                ForEach(powerReadings) { s in
                    FactRow(label: s.label, value: format(s))
                }
            }
        }
    }

    private func format(_ s: SensorReading) -> String {
        SensorsLogic.format(s, temperatureUnit: units.temperature)
    }
}

// MARK: - Power

private struct PowerPopoverSection: View {
    let battery: BatterySample
    let sensors: SensorsSample
    let history: HistoryStore
    let chart: ChartContext
    let gpuWatts: Double?
    let energy: EnergyRails
    /// nil in live previews.
    let charging: ChargingCard?

    private var stateText: String { PowerLogic.stateText(battery) }

    private func watts(_ v: Double) -> String { String(format: "%.1f W", v) }

    private var electricalStrip: [String] { PowerLogic.electricalStrip(sensors, adapterPaused: battery.adapterPausedByAtoBar) }

    var body: some View {
        let tint = ModuleStyle.tint(for: .power)
        let chargeColor: Color = PowerLogic.isLow(battery) ? .red : tint

        if battery.hasBattery {
            MetricHeader(
                symbol: PowerLogic.headerSymbol(battery),
                title: "Battery",
                subtitle: stateText,
                value: percent(battery.chargePercent),
                tint: chargeColor
            )

            PopoverCard {
                HStack(spacing: 14) {
                    BatteryGlyph(fraction: battery.chargePercent / 100, charging: battery.showsChargingSigns, color: chargeColor, width: 72)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L(PowerLogic.remainingCaption(battery)))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        ValueWithUnit(
                            value: PowerLogic.remainingValue(battery),
                            size: 18
                        )
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Source")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(L(PowerLogic.sourceText(battery)))
                            .font(.system(size: 13, weight: .semibold))
                            .multilineTextAlignment(.trailing)
                        if battery.isOnCharger, let charger = battery.charger?.summary {
                            Text(charger)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !electricalStrip.isEmpty {
                    StatStrip(parts: electricalStrip)
                }
            }

            charging

            if let flow = PowerFlow.make(battery: battery, sensors: sensors, gpuWatts: gpuWatts, energy: energy) {
                PowerFlowCard(flow: flow)
            }

            let charge = chart.values(.batteryPercent, live: history.batteryPercent)
            let limit = ChartGuide.limitLine(
                persistent: chart.range.isPersistent,
                recorded: chart.range.isPersistent ? chart.values(.chargeLimit, live: history.chargeLimit) : [],
                current: battery.chargeLimit,
                length: charge.count
            )
            PopoverCard(title: "Battery", trailing: trendSummary(charge, format: percent)) {
                HistoryChart(
                    series: [ChartSeries(id: "battery", values: charge, color: chargeColor)],
                    maxValue: 100,
                    height: 56,
                    timing: chart.timing,
                    axisLabel: percent,
                    valueLabel: { String(format: "%.0f%%", $0) },
                    export: { chart.export(PowerLogic.batteryChartMetrics, history: history) },
                    guide: ChartGuide.series(id: "limit", limit)
                )
                .equatable()
                ChartFooter(chart: chart)
            }

            let health = Verdict.batteryHealth(battery.healthPercent)
            PopoverCard(title: "Health", trailing: health.title, trailingColor: health.color) {
                StatGrid(items: [
                    StatItem(label: "Capacity", value: percent(battery.healthPercent), valueColor: battery.healthPercent < 80 ? .orange : .primary),
                    StatItem(label: "Cycles", value: "\(battery.cycleCount)")
                ], columns: 2)
            }
        } else {
            MetricHeader(symbol: "powerplug", title: "Power", subtitle: "No internal battery", value: "AC", tint: tint)
            if !electricalStrip.isEmpty {
                PopoverCard { StatStrip(parts: electricalStrip) }
            }
        }

        let power = chart.values(.systemPower, live: history.systemPower)
        if let now = sensors.reading(id: "PSTR")?.value {
            PopoverCard(title: "System Power") {
                PairStats(items: [
                    StatItem(label: "Now", value: watts(now)),
                    StatItem(label: "Average", value: average(power).map(watts) ?? "--"),
                    StatItem(label: "Peak", value: power.compactMap { $0 }.max().map(watts) ?? "--")
                ])
                HistoryChart(
                    series: [ChartSeries(id: "power", values: power, color: .yellow)],
                    height: 56,
                    timing: chart.timing,
                    axisLabel: { "\(Int($0)) W" },
                    valueLabel: watts,
                    export: { chart.export([.systemPower], history: history) }
                )
                .equatable()
                ChartFooter(chart: chart)
                if let cpu = sensors.reading(id: "PCPC")?.value {
                    FactRow(label: "CPU package", value: watts(cpu))
                }
            }
        }

        if !battery.bluetoothDevices.isEmpty {
            PopoverCard(title: "Devices") {
                ForEach(battery.bluetoothDevices) { dev in
                    HStack(spacing: 8) {
                        Text(dev.name).font(.system(size: 11)).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        CapacityBar(fraction: Double(dev.percent) / 100, color: dev.percent <= 20 ? .red : tint)
                            .frame(width: 70)
                        if dev.leftPercent != nil || dev.rightPercent != nil || dev.casePercent != nil {
                            HStack(spacing: 4) {
                                if let left = dev.leftPercent { AccessoryPartPill(label: "L", percent: left) }
                                if let right = dev.rightPercent { AccessoryPartPill(label: "R", percent: right) }
                                if let box = dev.casePercent { AccessoryPartPill(label: "Case", percent: box) }
                            }
                        }
                        if dev.isCharging == true {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.green)
                        }
                        Text("\(dev.percent)%")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }
        }
    }
}

private struct AccessoryPartPill: View {
    let label: LocalizedStringKey
    let percent: Int

    var body: some View {
        HStack(spacing: 2) {
            Text(label)
            Text("\(percent)%").monospacedDigit()
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }
}

// MARK: - Time

private struct TimePopoverSection: View {
    let settings: AppSettings
    let timeConfig: ModuleConfig
    @ObservedObject var timeCalendar: TimeCalendarService
    @State private var selectedDate: Date = AppClock.now

    var body: some View {
        let astro = AstronomyCalculator.calculate(
            date: selectedDate,
            latitude: settings.weatherLocation.latitude,
            longitude: settings.weatherLocation.longitude
        )

        PopoverCard {
            MonthCalendarView(
                firstDayOfWeek: timeConfig.firstDayOfWeek,
                showWeekNumbers: timeConfig.showWeekNumbers,
                events: timeCalendar.events,
                selectedDate: $selectedDate
            )
        }

        PopoverCard(title: "Sun & Moon") {
            StatGrid(items: [
                StatItem(label: "Sunrise", value: astro.sunrise.map(formatShortTime) ?? "--"),
                StatItem(label: "Sunset", value: astro.sunset.map(formatShortTime) ?? "--"),
                StatItem(label: astro.moonPhaseName, value: String(format: "%.0f%%", astro.moonIlluminationPercent))
            ])
        }

        PopoverCard(title: "World Clocks") {
            ForEach(TimeCalendarService.worldClocks(cities: settings.worldClocks, timeFormat: settings.units.timeFormat)) { wc in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(wc.cityName).font(.system(size: 11, weight: .medium))
                        Text(wc.offsetLabel).font(.system(size: 10)).foregroundStyle(.secondary)
                        if let sun = worldClockSunLine(wc) {
                            Text(sun).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Text(wc.formattedTime).font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                }
            }
        }

        PopoverCard(title: "Events") {
            if !timeCalendar.calendarAuthorized {
                Button("Allow Calendar Access") {
                    timeCalendar.requestCalendarAccess(lookaheadDays: timeConfig.eventLookaheadDays)
                }
                .font(.system(size: 11))
            } else {
                let dayEvents = timeCalendar.events.filter { Calendar.current.isDate($0.startDate, inSameDayAs: selectedDate) }
                let shown = dayEvents.isEmpty ? Array(timeCalendar.events.prefix(5)) : dayEvents
                if shown.isEmpty {
                    Text("No upcoming events").font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    ForEach(shown) { ev in
                        FactRow(label: ev.title, value: ev.isAllDay ? "All day" : formatShortTime(ev.startDate))
                    }
                }
            }
        }
        // Events are only fetched on request, so read them each time the popover opens and when
        // the look-ahead setting changes; otherwise the list stays empty after a relaunch.
        .task(id: timeConfig.eventLookaheadDays) {
            timeCalendar.refreshEvents(lookaheadDays: timeConfig.eventLookaheadDays)
        }
    }

    /// "↑ 04:25  ↓ 19:00" in the city's own zone and the clock's 12/24-hour format, or nil when
    /// it has no coordinate or no sunrise/sunset that day.
    private func worldClockSunLine(_ wc: WorldClockReading) -> String? {
        guard let rise = wc.sunriseText, let set = wc.sunsetText else { return nil }
        return "↑ \(rise)  ↓ \(set)"
    }

    private func formatShortTime(_ d: Date) -> String {
        DateFormatCache.shortTime(from: d)
    }
}

// MARK: - Weather

private struct WeatherPopoverSection: View {
    let weather: WeatherSnapshot
    let locationStatus: WeatherLocationStatus
    let units: UnitPreferences
    let onRefresh: () -> Void

    var body: some View {
        // No data yet for the device location: say why, never show placeholder weather.
        if locationStatus != .ready, weather.updatedAt == nil {
            unavailable
        } else {
            content
        }
    }

    private var unavailable: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                MetricHeader(
                    symbol: locationStatus == .off ? "location.slash.fill" : "location.fill",
                    title: "Current location",
                    subtitle: locationStatus == .off ? "Location off" : "Finding your location…",
                    value: "–",
                    tint: ModuleStyle.tint(for: .weather)
                )
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh")
            }
            if locationStatus == .off {
                Text("Location access is off. Turn it on in System Settings > Privacy & Security > Location Services, or pick a city in Settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        let fmtTemp = { (v: Double) in StatUnitFormatter.formatTemperature(v, unit: units.temperature) }

        HStack {
            MetricHeader(
                symbol: weather.symbolName,
                title: weather.locationName,
                subtitle: LF("%@ · feels like %@", L(weather.conditionText), fmtTemp(weather.feelsLikeCelsius)),
                value: fmtTemp(weather.temperatureCelsius),
                tint: ModuleStyle.tint(for: .weather)
            )
            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh")
        }

        PopoverCard(title: "Conditions") {
            StatGrid(items: [
                StatItem(label: "High / Low", value: "\(fmtTemp(weather.highCelsius)) / \(fmtTemp(weather.lowCelsius))"),
                StatItem(label: "Wind", value: StatUnitFormatter.formatWindSpeed(weather.windSpeedKmh, unit: units.wind)),
                StatItem(label: "Humidity", value: String(format: "%.0f%%", weather.humidityPercent)),
                StatItem(label: "Dew Point", value: fmtTemp(weather.dewPointCelsius)),
                StatItem(label: "Pressure", value: StatUnitFormatter.formatPressure(weather.pressureHpa, unit: units.pressure)),
                StatItem(label: "Visibility", value: StatUnitFormatter.formatDistance(weather.visibilityKm, unit: units.distance))
            ])
        }

        if !weather.hourly.isEmpty {
            PopoverCard(title: "Next Hours") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(weather.hourly) { hr in
                            VStack(spacing: 3) {
                                Text(hr.timeLabel).font(.system(size: 10)).foregroundStyle(.secondary)
                                Image(systemName: WeatherService.mapWMO(hr.weatherCode).symbol)
                                    .symbolRenderingMode(.multicolor)
                                Text(fmtTemp(hr.temperatureCelsius)).font(.system(size: 11, weight: .semibold))
                                Text("\(hr.precipChancePercent)%").font(.system(size: 9)).foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
        }

        if !weather.daily.isEmpty {
            PopoverCard(title: "Next Days") {
                ForEach(weather.daily.prefix(5)) { d in
                    HStack {
                        Text(d.localizedDayLabel()).font(.system(size: 11)).frame(width: 44, alignment: .leading)
                        Image(systemName: WeatherService.mapWMO(d.weatherCode).symbol)
                            .symbolRenderingMode(.multicolor)
                            .frame(width: 20)
                        Text("\(d.precipChancePercent)%").font(.system(size: 10)).foregroundStyle(.blue)
                        Spacer()
                        Text("\(fmtTemp(d.lowCelsius)) – \(fmtTemp(d.highCelsius))")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                    }
                }
            }
        }
    }
}
#endif
