import Foundation
import SettingsKit
import AtoCore
import TimeWeatherKit
#if os(macOS)
import AppKit

/// Draws one module in the menubar.
///
/// Visual language: a small uppercase label above a monospaced value, compact
/// graphs on a faint rounded track, and color only where it carries meaning
/// (load, pressure, temperature, direction of traffic).
public final class MetricRenderView: NSView {
    public let moduleID: ModuleID
    private var config: ModuleConfig
    private var theme: ThemePreferences
    private var units: UnitPreferences
    private var snapshot: TelemetrySnapshot = TelemetrySnapshot()
    private var primaryHistory: [Double] = []
    private var secondaryHistory: [Double] = []
    private var weather: WeatherSnapshot = WeatherSnapshot()
    private var weatherStatus: WeatherLocationStatus = .ready
    private var onClick: ((ModuleID, NSView) -> Void)?

    /// Built from the theme in `init` and `update`, not on every draw or measure.
    private var valueFont: NSFont
    /// Kept up to date by `update` and the clock timer; `intrinsicContentSize` returns it.
    private var desiredWidth: CGFloat = 0
    /// What the last requested draw shows; `update` skips the redraw when it has not changed.
    private(set) var renderKey: RenderKey?
    private var clockTimer: Timer?
    private var clockTimerPeriod: TimeInterval = 0
    /// Clock, time zone and locale observers, held while a time view is in a window.
    private var clockObservers: [NSObjectProtocol] = []

    /// Whether the time module may redraw on its own clock timer. The menu bar turns it off
    /// outside normal sampling (locked, screens off, asleep), when nobody sees it.
    public var isClockActive = true {
        didSet {
            guard isClockActive != oldValue else { return }
            updateClockTimer()
            // The fuzzy text, and so its width, may have changed while the clock was off.
            if isClockActive && moduleID == .time { refreshClock() }
        }
    }

    // MARK: Layout constants

    private static let height: CGFloat = 22
    static let padding: CGFloat = 3
    private static let gap: CGFloat = 4
    private static let graphHeight: CGFloat = 16
    private static let graphWidth: CGFloat = 26
    private static let ringSize: CGFloat = 16
    /// The battery outline, with the charge number drawn inside it, and its cap.
    private static let batteryBodyWidth: CGFloat = 25
    private static let batteryBodyHeight: CGFloat = 12
    private static let batteryWidth: CGFloat = batteryBodyWidth + 2
    private static let batteryNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)
    private static let labelFont = NSFont.systemFont(ofSize: 7, weight: .bold)
    private static let dualFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)
    /// Width of the charge fill inside the battery outline.
    private static let batteryInnerWidth: CGFloat = batteryBodyWidth - 3
    private static let ringRadius: CGFloat = 6.25

    public init(
        moduleID: ModuleID,
        config: ModuleConfig,
        theme: ThemePreferences,
        units: UnitPreferences,
        onClick: ((ModuleID, NSView) -> Void)? = nil
    ) {
        self.moduleID = moduleID
        self.config = config
        self.theme = theme
        self.units = units
        self.onClick = onClick
        self.valueFont = ThemeResolver.font(for: theme)
        super.init(frame: NSRect(x: 0, y: 0, width: 48, height: Self.height))
        desiredWidth = computeDesiredWidth()
        setFrameSize(NSSize(width: desiredWidth, height: Self.height))
        // An accent color change does not always come as an appearance change.
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemColorsDidChange), name: NSColor.systemColorsDidChangeNotification, object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    public func update(
        config: ModuleConfig,
        theme: ThemePreferences,
        units: UnitPreferences,
        snapshot: TelemetrySnapshot,
        primaryHistory: [Double],
        secondaryHistory: [Double] = [],
        weather: WeatherSnapshot = WeatherSnapshot(),
        weatherStatus: WeatherLocationStatus = .ready
    ) {
        if theme != self.theme { valueFont = ThemeResolver.font(for: theme) }
        self.config = config
        self.theme = theme
        self.units = units
        self.snapshot = snapshot
        self.primaryHistory = primaryHistory
        self.secondaryHistory = secondaryHistory
        self.weather = weather
        self.weatherStatus = weatherStatus

        // The width only depends on what the key holds, so it is measured again only with it.
        let key = makeRenderKey()
        guard key != renderKey else { return }
        renderKey = key
        refreshDesiredWidth()
        needsDisplay = true
        updateClockTimer()
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: desiredWidth, height: Self.height)
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        // Values are aligned to the bounds, so a new size must not show the old drawing.
        if changed { needsDisplay = true }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Label and system colors are dynamic and resolve at draw time.
        needsDisplay = true
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateClockObservers()
        updateClockTimer()
    }

    @objc private func systemColorsDidChange(_ notification: Notification) {
        needsDisplay = true
    }

    public override func mouseDown(with event: NSEvent) {
        onClick?(moduleID, self)
    }

    public override func rightMouseDown(with event: NSEvent) {
        onClick?(moduleID, self)
    }

    // MARK: - Content model

    private var hasGraph: Bool { config.displayMode != .text && config.displayMode != .percentage }
    private var showLabel: Bool { config.showLabels }

    private func label(for id: ModuleID) -> String {
        switch id {
        case .cpu: return config.showCPUAndGPUCombined ? "CPU·GPU" : "CPU"
        case .gpu: return "GPU"
        case .memory: return "MEM"
        case .disks: return "DISK"
        case .network: return "NET"
        case .sensors: return MenubarReadout.temperatureLabel(config.menubarTemperature)
        case .power: return "BAT"
        case .time: return "TIME"
        case .weather: return "WTHR"
        }
    }

    private func dualTexts() -> (top: String, bottom: String) {
        if moduleID == .disks {
            return (
                StatUnitFormatter.formatCompactRate(snapshot.disk.readBytesPerSec, unit: .bytes),
                StatUnitFormatter.formatCompactRate(snapshot.disk.writeBytesPerSec, unit: .bytes)
            )
        }
        return (
            StatUnitFormatter.formatCompactRate(snapshot.network.downloadBytesPerSec, unit: units.bandwidth),
            StatUnitFormatter.formatCompactRate(snapshot.network.uploadBytesPerSec, unit: units.bandwidth)
        )
    }

    /// No weather to show yet: waiting for the device location, or location access is off.
    private var weatherUnavailable: Bool {
        weatherStatus != .ready && weather.updatedAt == nil
    }

    private func weatherLabel() -> String {
        if weatherUnavailable { return "–" }
        let tempText = StatUnitFormatter.formatTemperature(weather.temperatureCelsius, unit: units.temperature)
        return config.weatherStyle == .long ? "\(tempText) \(L(weather.conditionText))" : tempText
    }

    private func timeTemplate() -> String {
        var text = config.showSeconds ? "00:00:00" : "00:00"
        if units.timeFormat == .twelveHour { text += " AM" }
        return text
    }

    /// Battery text: the chosen value, plus time to empty or full when that option is on.
    private func batteryText() -> String {
        let value = MenubarReadout.batteryValueText(snapshot.battery, value: config.powerValue)
        guard config.showBatteryTime, let time = MenubarReadout.batteryTimeText(snapshot.battery) else { return value }
        return "\(value) \(time)"
    }

    /// The number drawn inside the battery icon: the rounded charge, without a percent sign.
    static func batteryLevelText(_ percent: Double) -> String {
        String(format: "%.0f", min(100, max(0, percent)))
    }

    /// Time to empty or full, shown beside the battery icon when that option is on.
    private var batteryTimeBesideIcon: String? {
        config.showBatteryTime ? MenubarReadout.batteryTimeText(snapshot.battery) : nil
    }

    /// What the chosen value adds beside the battery icon, which already holds the percentage: the battery
    /// power, or the limit while one is in force.
    private var batteryValueBesideIcon: String? {
        switch config.powerValue {
        case .percent: return nil
        case .watts: return MenubarReadout.batteryWattsText(snapshot.battery.batteryWatts)
        case .percentAndLimit: return MenubarReadout.batteryLimitSuffix(snapshot.battery)
        }
    }

    /// The widest text `batteryValueBesideIcon` can take.
    private var batteryValueBesideIconTemplate: String? {
        guard batteryValueBesideIcon != nil else { return nil }
        return config.powerValue == .watts ? "\u{2212}99.9 W" : "/100%"
    }

    /// Everything drawn beside the battery icon, in order.
    private var besideIcon: [String] {
        [batteryValueBesideIcon, batteryTimeBesideIcon].compactMap { $0 }
    }

    private var batteryTemplate: String {
        let value: String
        switch config.powerValue {
        case .percent: value = "100%"
        case .watts: value = "\u{2212}99.9 W"
        case .percentAndLimit: value = "100/100%"
        }
        return config.showBatteryTime && MenubarReadout.batteryTimeText(snapshot.battery) != nil ? "\(value) 99:59" : value
    }

    private func cpuGraphWidth() -> CGFloat {
        guard config.displayMode == .splitCoreBars, !snapshot.cpu.cores.isEmpty else { return Self.graphWidth }
        // About 2.5pt per core, kept within a sensible range.
        return min(36, max(20, (CGFloat(snapshot.cpu.cores.count) * 2.5).rounded()))
    }

    /// Memory color follows the kernel's pressure level, not the used percentage:
    /// macOS keeps RAM full of cache, so 85% used is normal.
    private func memoryFill() -> NSColor {
        switch snapshot.memory.pressureLevel {
        case 4: return .systemRed
        case 2: return .systemOrange
        case 1: return .systemGreen
        default: return severityFill(snapshot.memory.pressurePercent, warn: 90, critical: 97)
        }
    }

    private func memoryText() -> NSColor {
        switch snapshot.memory.pressureLevel {
        case 4: return .systemRed
        case 2: return .systemOrange
        default: return .labelColor
        }
    }

    private func cpuText() -> String {
        config.showCPUAndGPUCombined
            ? String(format: "%.0f%% %.0f%%", snapshot.cpu.totalPercent, snapshot.gpu.utilizationPercent)
            : String(format: "%.0f%%", snapshot.cpu.totalPercent)
    }

    private func gpuText() -> String {
        String(format: "%.0f%%", snapshot.gpu.utilizationPercent)
    }

    /// Startup volume used percentage and its text ("--" when there is no startup volume).
    private func diskUsage() -> (used: Double, text: String) {
        let boot = MenubarReadout.startupVolume(snapshot.disk)
        let used = boot?.usedPercent ?? 0
        return (used, boot == nil ? "--" : String(format: "%.0f%%", used))
    }

    private func sensorsReading() -> (temp: Double, text: String) {
        let temp = MenubarReadout.temperature(snapshot.sensors, source: config.menubarTemperature) ?? 0
        return (temp, temp > 0 ? StatUnitFormatter.formatTemperature(temp, unit: units.temperature) : "--°")
    }

    private var weatherSymbolName: String {
        weatherUnavailable ? "location.slash" : weather.symbolName
    }

    private var batteryCharge: CGFloat {
        CGFloat(min(100, max(0, snapshot.battery.chargePercent)))
    }

    private var batteryFillColor: NSColor {
        if snapshot.battery.showsChargingSigns { return .systemGreen }
        // Held by AtoBar on purpose, so a low level is not an alarm.
        return !snapshot.battery.hasExternalPower && batteryCharge <= 20 ? .systemRed : .labelColor
    }

    private var batteryPercentColor: NSColor {
        !snapshot.battery.hasExternalPower && snapshot.battery.chargePercent <= 20 ? .systemRed : .labelColor
    }

    // MARK: - Render key

    /// Everything `draw` shows, with geometry rounded to 1/8 pt, so equal keys draw the same.
    /// The time module's text is left out: its clock timer redraws it.
    struct RenderKey: Equatable {
        var config: ModuleConfig
        var theme: ThemePreferences
        var units: UnitPreferences
        var texts: [String] = []
        var colors: [NSColor] = []
        var marks: [Int] = []
    }

    private static func mark(_ value: CGFloat) -> Int {
        Int((value * 8).rounded())
    }

    private func appendAreaGraphMarks(_ key: inout RenderKey, values: [Double], width: CGFloat) {
        let points = Self.areaGraphPoints(values: values, rect: graphRect(x: 0, width: width), maxValue: 100)
        key.marks.append(points.count)
        key.marks += points.map { Self.mark($0.y) }
    }

    private func makeRenderKey() -> RenderKey {
        var key = RenderKey(config: config, theme: theme, units: units)
        switch moduleID {
        case .cpu:
            let cpu = snapshot.cpu
            if hasGraph {
                let width = cpuGraphWidth()
                switch config.displayMode {
                case .splitCoreBars where !cpu.cores.isEmpty:
                    key.marks.append(cpu.cores.count)
                    for core in cpu.cores {
                        key.marks.append(Self.coreShadeMark(core.kind))
                        key.marks.append(Self.mark(Self.coreBarHeight(core.total)))
                    }
                case .bars:
                    key.marks.append(Self.mark(Self.fillHeight(cpu.userPercent)))
                    key.marks.append(Self.mark(Self.fillHeight(cpu.systemPercent)))
                default:
                    appendAreaGraphMarks(&key, values: primaryHistory, width: width)
                }
            }
            key.texts.append(cpuText())
            key.colors.append(severityText(cpu.totalPercent, warn: 80, critical: 95))
        case .gpu:
            if hasGraph { appendAreaGraphMarks(&key, values: primaryHistory, width: Self.graphWidth) }
            key.texts.append(gpuText())
        case .memory:
            switch config.displayMode {
            case .text:
                break
            case .pie:
                key.marks.append(Self.mark(Self.ringFraction(MenubarReadout.memoryFraction(snapshot.memory, value: config.memoryValue)) * 100))
                key.colors.append(memoryFill())
            default:
                appendAreaGraphMarks(&key, values: primaryHistory, width: Self.graphWidth)
            }
            key.texts.append(MenubarReadout.memoryText(snapshot.memory, value: config.memoryValue, base: units.capacity))
            key.colors.append(memoryText())
        case .disks where config.displayMode == .pie || config.displayMode == .percentage:
            let usage = diskUsage()
            if config.displayMode == .pie {
                key.marks.append(Self.mark(Self.ringFraction(usage.used / 100) * 100))
                key.colors.append(severityFill(usage.used, warn: 85, critical: 95))
            }
            key.texts.append(usage.text)
            key.colors.append(severityText(usage.used, warn: 90, critical: 97))
        case .disks, .network:
            if hasGraph {
                let bars = mirroredBarHeights(rect: graphRect(x: 0, width: Self.graphWidth))
                key.marks.append(bars.count)
                for bar in bars {
                    key.marks.append(Self.mark(bar.top))
                    key.marks.append(Self.mark(bar.bottom))
                }
            }
            let texts = dualTexts()
            key.texts += [texts.top, texts.bottom]
        case .sensors:
            let reading = sensorsReading()
            key.texts.append(reading.text)
            key.colors.append(severityText(reading.temp, warn: 75, critical: 90))
        case .power:
            let battery = snapshot.battery
            key.marks.append(battery.hasBattery ? 1 : 0)
            guard battery.hasBattery else { break }
            if config.displayMode == .percentage {
                key.texts.append(batteryText())
                key.colors.append(batteryPercentColor)
            } else {
                key.texts.append(Self.batteryLevelText(battery.chargePercent))
                key.texts += besideIcon
                key.marks.append(battery.showsChargingSigns ? 1 : 0)
                key.marks.append(Self.mark(Self.batteryFillWidth(batteryCharge)))
                key.colors += [batteryFillColor, batteryPercentColor]
            }
        case .weather:
            key.texts += [weatherSymbolName, weatherLabel()]
        case .time:
            break
        }
        return key
    }

    // MARK: - Clock

    /// The time view redraws on its own timer, aligned to the second or minute it shows,
    /// while it is in a window and the clock is active.
    private func updateClockTimer() {
        guard moduleID == .time, isClockActive, window != nil else {
            clockTimer?.invalidate()
            clockTimer = nil
            return
        }
        let period = MenubarClock.period(
            displayMode: config.displayMode,
            showSeconds: config.showSeconds,
            flashSeparators: config.flashTimeSeparators
        )
        if clockTimer != nil && period == clockTimerPeriod { return }
        scheduleClockTick(period: period)
    }

    private func scheduleClockTick(period: TimeInterval) {
        clockTimer?.invalidate()
        clockTimerPeriod = period
        let fireDate = MenubarClock.nextBoundary(after: Date(), period: period)
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.clockTick() }
        }
        timer.tolerance = period * 0.1
        // Common modes keep the clock running while a menu is open or a window is dragged.
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    /// A time view in a window follows changes of the system clock, time zone and locale at once,
    /// rather than at its next tick. The observers go when the view leaves its window.
    private func updateClockObservers() {
        let wanted = moduleID == .time && window != nil
        let registered = !clockObservers.isEmpty
        guard wanted != registered else { return }
        let center = NotificationCenter.default
        guard wanted else {
            clockObservers.forEach { center.removeObserver($0) }
            clockObservers.removeAll()
            return
        }
        let names: [Notification.Name] = [.NSSystemClockDidChange, .NSSystemTimeZoneDidChange, NSLocale.currentLocaleDidChangeNotification]
        clockObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Re-align the timer to the new clock, then show the new time.
                    self.clockTimer?.invalidate()
                    self.clockTimer = nil
                    self.updateClockTimer()
                    self.refreshClock()
                }
            }
        }
    }

    /// Redraws the time now, with its width measured again for the current text.
    private func refreshClock() {
        refreshDesiredWidth()
        needsDisplay = true
    }

    private func clockTick() {
        // The fuzzy text, and so its width, changes with the time.
        if config.displayMode == .fuzzy { refreshDesiredWidth() }
        needsDisplay = true
        scheduleClockTick(period: clockTimerPeriod)
    }

    // MARK: - Width

    private func refreshDesiredWidth() {
        let width = computeDesiredWidth()
        let changed = abs(desiredWidth - width) > 0.5
        desiredWidth = width
        if changed || abs(frame.width - width) > 0.5 {
            setFrameSize(NSSize(width: width, height: Self.height))
            invalidateIntrinsicContentSize()
        }
    }

    static func measure(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// Width of a label-over-value stack sized for a worst-case value template.
    private func stackWidth(template: String, label: String) -> CGFloat {
        let value = Self.measure(template, valueFont)
        let title = showLabel ? Self.measure(label, Self.labelFont) + 1 : 0
        return max(value, title)
    }

    /// Widths come from worst-case templates ("100%", "999MB"), so values never
    /// truncate and items do not jitter as numbers change.
    private func computeDesiredWidth() -> CGFloat {
        let pad = Self.padding
        switch moduleID {
        case .cpu:
            let template = config.showCPUAndGPUCombined ? "100% 100%" : "100%"
            let graph = hasGraph ? cpuGraphWidth() + Self.gap : 0
            return pad + graph + stackWidth(template: template, label: label(for: .cpu)) + pad
        case .gpu:
            let graph = hasGraph ? Self.graphWidth + Self.gap : 0
            return pad + graph + stackWidth(template: "100%", label: "GPU") + pad
        case .memory:
            let leading: CGFloat
            switch config.displayMode {
            case .text: leading = 0
            case .pie: leading = Self.ringSize + Self.gap
            default: leading = Self.graphWidth + Self.gap
            }
            let template = MenubarReadout.memoryTemplate(value: config.memoryValue, base: units.capacity)
            return pad + leading + stackWidth(template: template, label: "MEM") + pad
        case .disks where config.displayMode == .pie || config.displayMode == .percentage:
            let ring = config.displayMode == .pie ? Self.ringSize + Self.gap : 0
            return pad + ring + stackWidth(template: "100%", label: label(for: .disks)) + pad
        case .disks, .network:
            let texts = dualTexts()
            let arrow: CGFloat = 8
            let textWidth = max(
                Self.measure("999MB", Self.dualFont),
                Self.measure(texts.top, Self.dualFont),
                Self.measure(texts.bottom, Self.dualFont)
            )
            let graph = hasGraph ? Self.graphWidth + Self.gap : 0
            return pad + graph + arrow + textWidth + pad
        case .sensors:
            let template = StatUnitFormatter.formatTemperature(100, unit: units.temperature)
            return pad + stackWidth(template: template, label: label(for: .sensors)) + pad
        case .power:
            guard snapshot.battery.hasBattery else { return pad + Self.measure("AC", valueFont) + pad }
            if config.displayMode == .percentage {
                return pad + stackWidth(template: batteryTemplate, label: "BAT") + pad
            }
            let templates = [batteryValueBesideIconTemplate, batteryTimeBesideIcon == nil ? nil : "99:59"].compactMap { $0 }
            let beside = templates.isEmpty ? 0 : Self.gap + Self.measure(templates.joined(separator: " "), valueFont)
            return pad + Self.batteryWidth + beside + pad
        case .weather:
            return pad + 16 + Self.gap + Self.measure(weatherLabel(), valueFont) + pad
        case .time:
            if config.displayMode == .analog { return 24 }
            if config.displayMode == .fuzzy {
                return pad + Self.measure(FuzzyClockFormatter.format(AppClock.now), valueFont) + pad
            }
            return pad + Self.measure(timeTemplate(), valueFont) + pad
        }
    }

    // MARK: - Colors

    private var primary: NSColor { ThemeResolver.primaryColor(for: theme) }
    private var secondary: NSColor { ThemeResolver.secondaryColor(for: theme) }

    /// Text color that turns orange/red as a value crosses warning thresholds.
    private func severityText(_ value: Double, warn: Double, critical: Double) -> NSColor {
        if value >= critical { return .systemRed }
        if value >= warn { return .systemOrange }
        return .labelColor
    }

    /// Fill color for gauges: green, then yellow, then red.
    private func severityFill(_ value: Double, warn: Double, critical: Double) -> NSColor {
        if value >= critical { return .systemRed }
        if value >= warn { return .systemYellow }
        return .systemGreen
    }

    // MARK: - Drawing

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        switch moduleID {
        case .cpu:
            drawCPU(ctx)
        case .gpu:
            var x = Self.padding
            if hasGraph {
                drawAreaGraph(ctx, rect: graphRect(x: x, width: Self.graphWidth), values: primaryHistory, maxValue: 100, color: primary)
                x += Self.graphWidth + Self.gap
            }
            drawStack(label: "GPU", value: gpuText(), color: .labelColor, from: x)
        case .memory:
            drawMemory(ctx)
        case .disks where config.displayMode == .pie || config.displayMode == .percentage:
            drawDiskUsage(ctx, ring: config.displayMode == .pie)
        case .disks, .network:
            drawDual(ctx)
        case .sensors:
            let reading = sensorsReading()
            drawStack(label: label(for: .sensors), value: reading.text, color: severityText(reading.temp, warn: 75, critical: 90), from: Self.padding, centered: true)
        case .power:
            drawPower(ctx)
        case .weather:
            drawWeather()
        case .time:
            drawTime(ctx)
        }
    }

    private func graphRect(x: CGFloat, width: CGFloat) -> NSRect {
        NSRect(x: x, y: (Self.height - Self.graphHeight) / 2, width: width, height: Self.graphHeight)
    }

    /// Opacity of a core's bar by cluster tier (performance cores are drawn solid).
    private static func coreShade(_ kind: CoreKind) -> CGFloat {
        switch kind {
        case .performance: return 1
        case .middle: return 0.78
        case .efficiency: return 0.55
        case .other: return 0.35
        }
    }

    /// Small integer identifying a core's tier, so a tier change invalidates the cached render.
    private static func coreShadeMark(_ kind: CoreKind) -> Int {
        switch kind {
        case .efficiency: return 0
        case .performance: return 1
        case .middle: return 2
        case .other: return 3
        }
    }

    /// Height of one core's bar in the split-core graph.
    private static func coreBarHeight(_ total: Double) -> CGFloat {
        max(1.5, CGFloat(total) / 100 * graphHeight)
    }

    /// Height of a 0–100 percentage bar in the graph.
    private static func fillHeight(_ percent: Double) -> CGFloat {
        CGFloat(min(100, max(0, percent)) / 100) * graphHeight
    }

    private static func ringFraction(_ raw: Double) -> CGFloat {
        CGFloat(min(1, max(0, raw)))
    }

    private static func batteryFillWidth(_ charge: CGFloat) -> CGFloat {
        max(1.5, batteryInnerWidth * charge / 100)
    }

    /// A configured SF Symbol, made once per name and configuration.
    private static var symbolCache: [String: NSImage] = [:]

    private static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let cacheKey = "\(name)|\(pointSize)|\(weight.rawValue)"
        if let cached = symbolCache[cacheKey] { return cached }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let image = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) ?? base
        image.isTemplate = true
        symbolCache[cacheKey] = image
        return image
    }

    /// Label above value, right-aligned in the space after `x` (or centered).
    private func drawStack(label: String, value: String, color: NSColor, from x: CGFloat, centered: Bool = false) {
        let width = bounds.width - x - Self.padding
        let align: NSTextAlignment = centered ? .center : .right
        if showLabel {
            drawText(label, in: NSRect(x: x, y: 13, width: width, height: 9), color: .secondaryLabelColor, font: Self.labelFont, align: align, kern: 0.4)
            drawText(value, in: NSRect(x: x, y: 0, width: width, height: 14), color: color, font: valueFont, align: align)
        } else {
            drawText(value, in: NSRect(x: x, y: 3.5, width: width, height: 15), color: color, font: valueFont, align: align)
        }
    }

    private func drawCPU(_ ctx: CGContext) {
        var x = Self.padding
        let cpu = snapshot.cpu
        if hasGraph {
            let width = cpuGraphWidth()
            let rect = graphRect(x: x, width: width)
            switch config.displayMode {
            case .splitCoreBars where !cpu.cores.isEmpty:
                let slot = rect.width / CGFloat(cpu.cores.count)
                let barWidth = max(1, slot - 0.75)
                for (index, core) in cpu.cores.enumerated() {
                    let barX = rect.minX + CGFloat(index) * slot
                    let track = NSRect(x: barX, y: rect.minY, width: barWidth, height: rect.height)
                    fillRounded(ctx, track, radius: 0.75, color: NSColor.labelColor.withAlphaComponent(0.1))
                    let h = Self.coreBarHeight(core.total)
                    let color = core.kind == .performance ? primary : primary.withAlphaComponent(Self.coreShade(core.kind))
                    fillRounded(ctx, NSRect(x: barX, y: rect.minY, width: barWidth, height: h), radius: 0.75, color: color)
                }
            case .bars:
                drawTrack(ctx, rect)
                let half = (rect.width - 2) / 2
                let userH = Self.fillHeight(cpu.userPercent)
                let sysH = Self.fillHeight(cpu.systemPercent)
                fillRounded(ctx, NSRect(x: rect.minX, y: rect.minY, width: half, height: userH), radius: 1, color: primary)
                fillRounded(ctx, NSRect(x: rect.minX + half + 2, y: rect.minY, width: half, height: sysH), radius: 1, color: secondary)
            default:
                drawAreaGraph(ctx, rect: rect, values: primaryHistory, maxValue: 100, color: primary)
            }
            x += width + Self.gap
        }
        drawStack(label: label(for: .cpu), value: cpuText(), color: severityText(cpu.totalPercent, warn: 80, critical: 95), from: x)
    }

    private func drawMemory(_ ctx: CGContext) {
        let memory = snapshot.memory
        var x = Self.padding
        switch config.displayMode {
        case .text:
            break
        case .pie:
            // Color always follows pressure: a full RAM is normal on macOS, pressure is the warning.
            drawRing(ctx, x: x, fraction: MenubarReadout.memoryFraction(memory, value: config.memoryValue), color: memoryFill())
            x += Self.ringSize + Self.gap
        default:
            drawAreaGraph(ctx, rect: graphRect(x: x, width: Self.graphWidth), values: primaryHistory, maxValue: 100, color: primary)
            x += Self.graphWidth + Self.gap
        }
        let text = MenubarReadout.memoryText(memory, value: config.memoryValue, base: units.capacity)
        drawStack(label: "MEM", value: text, color: memoryText(), from: x)
    }

    /// Usage ring: faint full track plus a clockwise arc from 12 o'clock.
    private func drawRing(_ ctx: CGContext, x: CGFloat, fraction rawFraction: Double, color: NSColor) {
        let center = CGPoint(x: x + Self.ringSize / 2, y: Self.height / 2)
        let radius = Self.ringRadius
        ctx.saveGState()
        ctx.setLineWidth(2.75)
        ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.15).cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()
        let fraction = Self.ringFraction(rawFraction)
        if fraction > 0 {
            ctx.setLineCap(.round)
            ctx.setStrokeColor(color.cgColor)
            ctx.addArc(center: center, radius: radius, startAngle: .pi / 2, endAngle: .pi / 2 - .pi * 2 * fraction, clockwise: true)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    /// Startup volume capacity used, as a percentage with an optional ring.
    private func drawDiskUsage(_ ctx: CGContext, ring: Bool) {
        let usage = diskUsage()
        var x = Self.padding
        if ring {
            drawRing(ctx, x: x, fraction: usage.used / 100, color: severityFill(usage.used, warn: 85, critical: 95))
            x += Self.ringSize + Self.gap
        }
        drawStack(
            label: label(for: .disks),
            value: usage.text,
            color: severityText(usage.used, warn: 90, critical: 97),
            from: x
        )
    }

    private func drawDual(_ ctx: CGContext) {
        var x = Self.padding
        let downColor = primary
        let upColor = moduleID == .network ? NSColor.systemOrange : secondary
        if hasGraph {
            drawMirroredGraph(ctx, rect: graphRect(x: x, width: Self.graphWidth), topColor: downColor, bottomColor: upColor)
            x += Self.graphWidth + Self.gap
        }
        let texts = dualTexts()
        // Direction markers: download/read points down, upload/write points up.
        drawTriangle(ctx, center: CGPoint(x: x + 3, y: 16), pointingUp: false, color: downColor)
        drawTriangle(ctx, center: CGPoint(x: x + 3, y: 5.5), pointingUp: true, color: upColor)
        let textX = x + 8
        let width = bounds.width - textX - Self.padding
        drawText(texts.top, in: NSRect(x: textX, y: 11, width: width, height: 11), color: .labelColor, font: Self.dualFont, align: .right)
        drawText(texts.bottom, in: NSRect(x: textX, y: 0.5, width: width, height: 11), color: .labelColor, font: Self.dualFont, align: .right)
    }

    private func drawPower(_ ctx: CGContext) {
        let battery = snapshot.battery
        guard battery.hasBattery else {
            drawText("AC", in: NSRect(x: Self.padding, y: 3.5, width: bounds.width - Self.padding * 2, height: 15), color: .labelColor, font: valueFont, align: .center)
            return
        }
        if config.displayMode == .percentage {
            drawStack(label: "BAT", value: batteryText(), color: batteryPercentColor, from: Self.padding)
            return
        }
        let x = Self.padding
        let body = NSRect(x: x, y: (Self.height - Self.batteryBodyHeight) / 2, width: Self.batteryBodyWidth, height: Self.batteryBodyHeight)
        let outlineColor = NSColor.labelColor.withAlphaComponent(0.5)

        ctx.saveGState()
        let outline = NSBezierPath(roundedRect: body.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        outline.lineWidth = 1
        outlineColor.setStroke()
        outline.stroke()
        fillRounded(ctx, NSRect(x: body.maxX + 0.5, y: body.midY - 2.25, width: 1.5, height: 4.5), radius: 0.75, color: outlineColor)

        // The charge fill and the number share one layer: where the number crosses the fill it is
        // cut out of it, so it reads against the menu bar behind; elsewhere it is drawn in color.
        let inner = body.insetBy(dx: 1.5, dy: 1.5)
        let fill = NSRect(x: inner.minX, y: inner.minY, width: Self.batteryFillWidth(batteryCharge), height: inner.height)
        let text = Self.batteryLevelText(battery.chargePercent)
        let color = batteryPercentColor
        // The bolt is drawn as an image, not a text attachment: an attachment ignores the cut-out.
        let bolt = battery.showsChargingSigns ? Self.symbol("bolt.fill", pointSize: 7, weight: .heavy) : nil
        let boltGap: CGFloat = 0.5
        let boltWidth = bolt.map { boltGap + $0.size.width } ?? 0
        // "100" with a bolt is the widest label; it steps down a size to keep clear of the outline.
        var font = Self.batteryNumberFont
        if Self.measure(text, font) + boltWidth > inner.width - 1.5 {
            font = NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .bold)
        }
        let textWidth = Self.measure(text, font)
        let startX = (inner.midX - (textWidth + boltWidth) / 2).rounded(.down)
        let lineHeight = (text as NSString).size(withAttributes: [.font: font]).height
        let textRect = NSRect(x: startX, y: inner.midY - lineHeight / 2, width: textWidth + 1, height: lineHeight)
        let boltRect = bolt.map {
            NSRect(x: startX + textWidth + boltGap, y: (inner.midY - $0.size.height / 2).rounded(), width: $0.size.width, height: $0.size.height)
        }
        let drawLabel = { (cutOut: Bool) in
            self.drawText(text, in: textRect, color: color, font: font, align: .left)
            guard let bolt, let boltRect else { return }
            let tinted = NSImage(size: bolt.size, flipped: false) { rect in
                bolt.draw(in: rect)
                color.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: boltRect, from: .zero, operation: cutOut ? .destinationOut : .sourceOver, fraction: 1)
        }

        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        fillRounded(ctx, fill, radius: 1.5, color: batteryFillColor)
        ctx.saveGState()
        ctx.clip(to: fill)
        ctx.setBlendMode(.destinationOut)
        drawLabel(true)
        ctx.restoreGState()
        ctx.saveGState()
        ctx.clip(to: NSRect(x: fill.maxX, y: body.minY, width: body.maxX - fill.maxX, height: body.height))
        drawLabel(false)
        ctx.restoreGState()
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        if !besideIcon.isEmpty {
            let textX = x + Self.batteryWidth + Self.gap
            drawText(besideIcon.joined(separator: " "), in: NSRect(x: textX, y: 3.5, width: bounds.width - textX - Self.padding, height: 15), color: .labelColor, font: valueFont, align: .right)
        }
    }

    private func drawWeather() {
        let iconRect = NSRect(x: Self.padding, y: 3, width: 16, height: 16)
        if let symbol = Self.symbol(weatherSymbolName, pointSize: 13, weight: .medium) {
            // A template image drawn directly comes out black, so fill it with the label
            // color first; the handler runs under the menu bar's appearance.
            let tinted = NSImage(size: symbol.size, flipped: false) { rect in
                symbol.draw(in: rect)
                NSColor.labelColor.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: iconRect)
        }
        let x = Self.padding + 16 + Self.gap
        drawText(weatherLabel(), in: NSRect(x: x, y: 3.5, width: bounds.width - x - Self.padding, height: 15), color: .labelColor, font: valueFont, align: .right)
    }

    private func drawTime(_ ctx: CGContext) {
        let now = AppClock.now
        if config.displayMode == .analog {
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            ctx.setStrokeColor(NSColor.labelColor.cgColor)
            ctx.setLineWidth(1.2)
            ctx.addArc(center: center, radius: 8, startAngle: 0, endAngle: .pi * 2, clockwise: false)
            ctx.strokePath()

            let comps = Calendar.current.dateComponents([.hour, .minute], from: now)
            let hourFraction = CGFloat((comps.hour ?? 0) % 12) + CGFloat(comps.minute ?? 0) / 60.0
            let hourAngle: CGFloat = (CGFloat.pi / 2) - hourFraction * (CGFloat.pi / 6)
            let minAngle: CGFloat = (CGFloat.pi / 2) - CGFloat(comps.minute ?? 0) * (CGFloat.pi / 30)
            ctx.setLineCap(.round)
            ctx.move(to: center)
            ctx.addLine(to: CGPoint(x: center.x + cos(hourAngle) * 4.5, y: center.y + sin(hourAngle) * 4.5))
            ctx.strokePath()
            ctx.setStrokeColor(primary.cgColor)
            ctx.move(to: center)
            ctx.addLine(to: CGPoint(x: center.x + cos(minAngle) * 6.5, y: center.y + sin(minAngle) * 6.5))
            ctx.strokePath()
            return
        }

        let text: String
        if config.displayMode == .fuzzy {
            text = FuzzyClockFormatter.format(now)
        } else {
            let is12h = units.timeFormat == .twelveHour
            var fmt = is12h ? "h:mm" : "HH:mm"
            if config.showSeconds { fmt += ":ss" }
            if is12h { fmt += " a" }
            var formatted = DateFormatCache.string(from: now, format: fmt)
            if config.flashTimeSeparators && Int(now.timeIntervalSince1970) % 2 == 1 {
                formatted = formatted.replacingOccurrences(of: ":", with: " ")
            }
            text = formatted
        }
        drawText(text, in: NSRect(x: Self.padding, y: 3.5, width: bounds.width - Self.padding * 2, height: 15), color: .labelColor, font: valueFont, align: .center)
    }

    // MARK: - Primitives

    private func drawTrack(_ ctx: CGContext, _ rect: NSRect) {
        fillRounded(ctx, rect, radius: 2.5, color: NSColor.labelColor.withAlphaComponent(0.08))
    }

    private func fillRounded(_ ctx: CGContext, _ rect: NSRect, radius: CGFloat, color: NSColor) {
        guard rect.width > 0, rect.height > 0 else { return }
        let r = min(radius, rect.width / 2, rect.height / 2)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }

    /// History as a filled area with a gradient and a crisp top line, newest at the right.
    private func drawAreaGraph(_ ctx: CGContext, rect: NSRect, values: [Double], maxValue: Double, color: NSColor) {
        drawTrack(ctx, rect)
        let points = Self.areaGraphPoints(values: values, rect: rect, maxValue: maxValue)
        guard let startX = points.first?.x else { return }
        let line = CGMutablePath()
        for (i, point) in points.enumerated() {
            i == 0 ? line.move(to: point) : line.addLine(to: point)
        }
        let area = line.mutableCopy()!
        area.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        area.addLine(to: CGPoint(x: startX, y: rect.minY))
        area.closeSubpath()

        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
        ctx.clip()
        ctx.addPath(area)
        ctx.clip()
        let colors = [color.withAlphaComponent(0.55).cgColor, color.withAlphaComponent(0.12).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: Self.sRGB, colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])
        }
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(line)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// The graph line's points for the newest values that fit, newest at the right edge.
    /// Empty when fewer than two values fit.
    private static func areaGraphPoints(values: [Double], rect: NSRect, maxValue: Double) -> [CGPoint] {
        let count = Int(rect.width)
        let pts = Array(values.suffix(count))
        guard pts.count > 1 else { return [] }
        let step = rect.width / CGFloat(count - 1)
        let startX = rect.maxX - CGFloat(pts.count - 1) * step
        return pts.enumerated().map { i, value in
            CGPoint(
                x: startX + CGFloat(i) * step,
                y: rect.minY + CGFloat(min(maxValue, max(0, value)) / maxValue) * (rect.height - 1) + 0.5
            )
        }
    }

    /// Bar heights of the mirrored graph, oldest first, one bar per 2 pt of `rect`. Each half
    /// scales to its own recent peak (never below a floor), so small upload traffic stays
    /// visible next to a large download.
    private func mirroredBarHeights(rect: NSRect) -> [(top: CGFloat, bottom: CGFloat)] {
        let floor: Double = moduleID == .disks ? 1_000_000 : 50_000
        let barCount = Int(rect.width / 2)
        let ptsT = Array(primaryHistory.suffix(barCount))
        let ptsB = Array(secondaryHistory.suffix(barCount))
        let peakT = max(floor, ptsT.max() ?? 0)
        let peakB = max(floor, ptsB.max() ?? 0)
        let half = rect.height / 2 - 0.5

        func height(_ value: Double, _ peak: Double) -> CGFloat {
            value > 0 ? max(1, CGFloat(value / peak) * half) : 0
        }

        return (0..<barCount).map { i in
            let iT = ptsT.count - (barCount - i)
            let iB = ptsB.count - (barCount - i)
            return (iT >= 0 ? height(ptsT[iT], peakT) : 0, iB >= 0 ? height(ptsB[iB], peakB) : 0)
        }
    }

    /// Download/read (primary history) grows up from the middle, upload/write
    /// (secondary history) grows down.
    private func drawMirroredGraph(_ ctx: CGContext, rect: NSRect, topColor: NSColor, bottomColor: NSColor) {
        drawTrack(ctx, rect)
        let bars = mirroredBarHeights(rect: rect)
        let midY = rect.midY

        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
        ctx.clip()
        for (i, bar) in bars.enumerated() {
            let x = rect.maxX - CGFloat(bars.count - i) * 2 + 0.25
            ctx.setFillColor(topColor.cgColor)
            ctx.fill(CGRect(x: x, y: midY, width: 1.5, height: bar.top))
            ctx.setFillColor(bottomColor.cgColor)
            ctx.fill(CGRect(x: x, y: midY - bar.bottom, width: 1.5, height: bar.bottom))
        }
        ctx.restoreGState()
        // Center line keeps the graph legible when there is no traffic.
        ctx.setFillColor(NSColor.labelColor.withAlphaComponent(0.18).cgColor)
        ctx.fill(CGRect(x: rect.minX + 1, y: midY - 0.25, width: rect.width - 2, height: 0.5))
    }

    private func drawTriangle(_ ctx: CGContext, center: CGPoint, pointingUp: Bool, color: NSColor) {
        let w: CGFloat = 5.5
        let h: CGFloat = 4.5
        let path = CGMutablePath()
        if pointingUp {
            path.move(to: CGPoint(x: center.x - w / 2, y: center.y - h / 2))
            path.addLine(to: CGPoint(x: center.x + w / 2, y: center.y - h / 2))
            path.addLine(to: CGPoint(x: center.x, y: center.y + h / 2))
        } else {
            path.move(to: CGPoint(x: center.x - w / 2, y: center.y + h / 2))
            path.addLine(to: CGPoint(x: center.x + w / 2, y: center.y + h / 2))
            path.addLine(to: CGPoint(x: center.x, y: center.y - h / 2))
        }
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }

    private func drawText(_ string: String, in rect: NSRect, color: NSColor, font: NSFont, align: NSTextAlignment, kern: CGFloat = 0) {
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = .byClipping
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        if kern != 0 { attrs[.kern] = kern }
        (string as NSString).draw(in: rect, withAttributes: attrs)
    }
}

/// When the menu bar clock next needs a redraw.
enum MenubarClock {
    /// Seconds between redraws: every second when seconds or flashing separators are shown,
    /// every minute otherwise (the analog and fuzzy clocks show neither).
    static func period(displayMode: GraphDisplayMode, showSeconds: Bool, flashSeparators: Bool) -> TimeInterval {
        switch displayMode {
        case .analog, .fuzzy: return 60
        default: return showSeconds || flashSeparators ? 1 : 60
        }
    }

    /// The first whole multiple of `period` after `date`. Time zone offsets are whole minutes,
    /// so a minute boundary here is also one on the local clock.
    static func nextBoundary(after date: Date, period: TimeInterval) -> Date {
        let t = date.timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: (floor(t / period) + 1) * period)
    }
}

/// Hairline divider between modules inside the combined menubar item.
public final class MenubarSeparatorView: NSView {
    public override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 1, height: 22))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: 1, height: 22)
    }

    public override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.18).setFill()
        NSRect(x: 0, y: 5, width: 1, height: 12).fill()
    }
}
#endif
