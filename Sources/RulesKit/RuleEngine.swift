import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import UserNotifications
#endif

public enum FanCurveInterpolator {
    /// Linearly interpolates desired fan speed percentage [0, 100] from sorted temperature curve points.
    public static func targetSpeedPercent(forTemperature celsius: Double, curve: [FanCurvePoint]) -> Double {
        let sorted = curve.sorted { $0.temperatureCelsius < $1.temperatureCelsius }
        guard let first = sorted.first, let last = sorted.last else { return 0 }
        if celsius <= first.temperatureCelsius { return clamp(first.rpmPercent) }
        if celsius >= last.temperatureCelsius { return clamp(last.rpmPercent) }

        for i in 0..<(sorted.count - 1) {
            let p0 = sorted[i]
            let p1 = sorted[i + 1]
            if celsius >= p0.temperatureCelsius && celsius <= p1.temperatureCelsius {
                let span = max(0.001, p1.temperatureCelsius - p0.temperatureCelsius)
                let t = (celsius - p0.temperatureCelsius) / span
                return clamp(p0.rpmPercent + t * (p1.rpmPercent - p0.rpmPercent))
            }
        }
        return clamp(last.rpmPercent)
    }

    private static func clamp(_ val: Double) -> Double {
        min(100.0, max(0.0, val))
    }
}

public struct TriggeredRuleEvent: Equatable, Sendable {
    public let rule: RuleDefinition
    public let summary: String

    public init(rule: RuleDefinition, summary: String) {
        self.rule = rule
        self.summary = summary
    }
}

extension RuleMetric {
    /// Module whose sampler produces this metric; nil when no sampler is involved.
    public var sourceModule: ModuleID? {
        switch self {
        case .cpuUsage, .loadAverage1m: return .cpu
        case .gpuPowerWatts: return .gpu
        case .memoryPressure, .freeMemoryPercent: return .memory
        case .freeDiskSpacePercent, .ssdTemperatureCelsius, .ssdLifeUsedPercent: return .disks
        case .maxTemperatureCelsius: return .sensors
        case .batteryLevelPercent, .batteryTimeRemainingMinutes, .bluetoothBatteryPercent, .powerSourceChanged: return .power
        case .internetConnected, .publicIPChanged, .ipv4Changed, .ipv6Changed, .wifiSSIDChanged: return .network
        case .hotkeyPressed: return nil
        }
    }
}

/// Stateful hysteresis evaluator: tracks condition start times, cooldowns, and previous state strings.
public final class RuleEvaluator {
    private var conditionStartTimes: [UUID: Date] = [:]
    private var lastFiredTimes: [UUID: Date] = [:]
    private var previousStateValues: [RuleMetric: String] = [:]

    /// Rules whose condition has held for at least their duration as of the last evaluation.
    public private(set) var sustainedRuleIDs: Set<UUID> = []

    /// Rules skipped because their module was not freshly sampled, accumulated since the last reset.
    public private(set) var skippedRuleIDs: Set<UUID> = []

    /// How far below its threshold the temperature must fall before an active fan curve rule
    /// switches off, so the fans do not flap around the threshold.
    static let fanCurveHysteresisCelsius = 3.0

    public init() {}

    /// Clears condition start times and sustained membership for the given rules (nil = all).
    /// Previous state values (for "changed" metrics) are kept.
    public func reset(ruleIDs: Set<UUID>?) {
        if let ruleIDs {
            for id in ruleIDs { conditionStartTimes.removeValue(forKey: id) }
            sustainedRuleIDs.subtract(ruleIDs)
            skippedRuleIDs.subtract(ruleIDs)
        } else {
            conditionStartTimes.removeAll()
            sustainedRuleIDs.removeAll()
            skippedRuleIDs.removeAll()
        }
    }

    /// `temperatureUnit` only changes how a temperature rule's message reads; rules compare in Celsius.
    public func evaluate(
        rules: [RuleDefinition],
        snapshot: TelemetrySnapshot,
        now: Date = Date(),
        temperatureUnit: TemperatureUnit = .celsius
    ) -> [TriggeredRuleEvent] {
        var events: [TriggeredRuleEvent] = []
        var sustained: Set<UUID> = []
        defer { sustainedRuleIDs = sustained }

        // A disabled or deleted rule must not carry its timers over: re-enabled while its condition
        // holds, it would count as sustained at once and skip its duration (or its cooldown).
        let enabledIDs = Set(rules.lazy.filter(\.enabled).map(\.id))
        conditionStartTimes = conditionStartTimes.filter { enabledIDs.contains($0.key) }
        lastFiredTimes = lastFiredTimes.filter { enabledIDs.contains($0.key) }
        skippedRuleIDs.formIntersection(enabledIDs)
        sustainedRuleIDs.formIntersection(enabledIDs)

        for rule in rules where rule.enabled {
            // Not sampled on this tick: its value is stale, so leave its timer and sustained state alone.
            if let fresh = snapshot.freshModules, let module = rule.metric.sourceModule, !fresh.contains(module) {
                skippedRuleIDs.insert(rule.id)
                if sustainedRuleIDs.contains(rule.id) { sustained.insert(rule.id) }
                continue
            }
            // Evaluated with fresh data, so any earlier skip no longer applies (unlock must not reset its timer).
            skippedRuleIDs.remove(rule.id)
            // No value to compare (IOReport not primed, no SMART data): keep the timer and sustained
            // state as they are. Not a mode skip, so it is not recorded for the unlock reset.
            if !Self.hasValue(rule.metric, in: snapshot) {
                if sustainedRuleIDs.contains(rule.id) { sustained.insert(rule.id) }
                continue
            }
            let result = checkRule(rule, snapshot: snapshot, temperatureUnit: temperatureUnit)
            if !result.matched {
                conditionStartTimes.removeValue(forKey: rule.id)
                continue
            }

            let start = conditionStartTimes[rule.id] ?? now
            conditionStartTimes[rule.id] = start
            // A "changed" match lasts a single tick, so it can never hold for a duration.
            let duration = rule.op == .changed ? 0 : rule.durationSeconds
            guard now.timeIntervalSince(start) >= duration else { continue }
            sustained.insert(rule.id)

            // Fan curves feed RuleCoordinator.fanDemandPercent every tick; they are not fired once.
            if rule.action == .setFanCurve { continue }

            if let lastFired = lastFiredTimes[rule.id], now.timeIntervalSince(lastFired) < rule.cooldownSeconds {
                continue
            }

            lastFiredTimes[rule.id] = now
            events.append(TriggeredRuleEvent(rule: rule, summary: result.message))
        }

        updateStateSnapshots(snapshot)
        return events
    }

    /// False when the metric has no reading in this snapshot, as opposed to a reading that does not match.
    static func hasValue(_ metric: RuleMetric, in snapshot: TelemetrySnapshot) -> Bool {
        switch metric {
        case .gpuPowerWatts:
            return snapshot.gpu.powerWatts != nil
        case .maxTemperatureCelsius:
            return snapshot.sensors.maxTemperatureCelsius != nil
        case .ssdTemperatureCelsius:
            return snapshot.disk.smartDisks.contains { $0.hasHealthData && $0.temperatureCelsius != nil }
        case .ssdLifeUsedPercent:
            return snapshot.disk.smartDisks.contains { $0.hasHealthData && $0.lifeUsedPercent != nil }
        default:
            return true
        }
    }

    private func checkRule(_ rule: RuleDefinition, snapshot: TelemetrySnapshot, temperatureUnit: TemperatureUnit) -> (matched: Bool, message: String) {
        switch rule.metric {
        case .cpuUsage:
            return compareNumeric(snapshot.cpu.totalPercent, rule: rule, label: "CPU Usage", unit: "%")
        case .loadAverage1m:
            return compareNumeric(snapshot.cpu.loadAverage1m, rule: rule, label: "Load Avg (1m)", unit: "")
        case .memoryPressure:
            return compareNumeric(snapshot.memory.pressurePercent, rule: rule, label: "Memory Pressure", unit: "%")
        case .freeMemoryPercent:
            let freePct = snapshot.memory.totalBytes > 0
                ? (Double(snapshot.memory.freeBytes) / Double(snapshot.memory.totalBytes)) * 100.0
                : 0
            return compareNumeric(freePct, rule: rule, label: "Free Memory", unit: "%")
        case .freeDiskSpacePercent:
            let minFreePct = snapshot.disk.volumes.map { 100.0 - $0.usedPercent }.min() ?? 100.0
            return compareNumeric(minFreePct, rule: rule, label: "Free Disk Space", unit: "%")
        case .maxTemperatureCelsius:
            guard let temp = snapshot.sensors.maxTemperatureCelsius else { return (false, "") }
            return compareNumeric(temp, rule: rule, label: "Max Temperature", unit: "", temperatureUnit: temperatureUnit)
        case .ssdTemperatureCelsius:
            let temps = snapshot.disk.smartDisks.filter(\.hasHealthData).compactMap(\.temperatureCelsius)
            guard let hottest = temps.max() else { return (false, "") }
            return compareNumeric(hottest, rule: rule, label: "SSD Temperature", unit: "", temperatureUnit: temperatureUnit)
        case .ssdLifeUsedPercent:
            let used = snapshot.disk.smartDisks.filter(\.hasHealthData).compactMap(\.lifeUsedPercent)
            guard let worst = used.max() else { return (false, "") }
            return compareNumeric(Double(worst), rule: rule, label: "SSD Life Used", unit: "%")
        case .gpuPowerWatts:
            guard let watts = snapshot.gpu.powerWatts else { return (false, "") }
            return compareNumeric(watts, rule: rule, label: "GPU Power", unit: " W")
        case .batteryLevelPercent:
            guard snapshot.battery.hasBattery else { return (false, "") }
            return compareNumeric(snapshot.battery.chargePercent, rule: rule, label: "Battery Level", unit: "%")
        case .batteryTimeRemainingMinutes:
            guard let mins = snapshot.battery.currentRemainingMinutes else { return (false, "") }
            return compareNumeric(Double(mins), rule: rule, label: "Battery Time Remaining", unit: "m")
        case .bluetoothBatteryPercent:
            guard let lowest = snapshot.battery.bluetoothDevices.map(\.percent).min() else { return (false, "") }
            return compareNumeric(Double(lowest), rule: rule, label: "Bluetooth Battery", unit: "%")
        case .internetConnected:
            let cur = snapshot.network.isInternetReachable ? "1" : "0"
            return checkChanged(metric: .internetConnected, current: cur, label: "Internet Status")
        case .publicIPChanged:
            return checkChanged(metric: .publicIPChanged, current: snapshot.network.publicIPAddress, label: "Public IP")
        case .ipv4Changed:
            let cur = snapshot.network.interfaces.flatMap(\.ipv4Addresses).sorted().joined(separator: ",")
            return checkChanged(metric: .ipv4Changed, current: cur, label: "IPv4 Address")
        case .ipv6Changed:
            let cur = snapshot.network.interfaces.flatMap(\.ipv6Addresses).sorted().joined(separator: ",")
            return checkChanged(metric: .ipv6Changed, current: cur, label: "IPv6 Address")
        case .wifiSSIDChanged:
            return checkChanged(metric: .wifiSSIDChanged, current: snapshot.network.wifiSSID, label: "Wi-Fi SSID")
        case .powerSourceChanged:
            let cur = snapshot.battery.hasExternalPower ? "AC" : "Battery"
            return checkChanged(metric: .powerSourceChanged, current: cur, label: "Power Source")
        case .hotkeyPressed:
            return (false, "")
        }
    }

    /// `value` and `rule.threshold` are in the metric's own unit (Celsius for temperatures). Passing
    /// `temperatureUnit` marks a temperature: the comparison stays in Celsius, the message converts.
    private func compareNumeric(
        _ value: Double,
        rule: RuleDefinition,
        label: String,
        unit: String,
        temperatureUnit: TemperatureUnit? = nil
    ) -> (Bool, String) {
        // An active fan curve rule on a temperature holds until the value is well clear of the threshold.
        let margin = rule.action == .setFanCurve && temperatureUnit != nil && sustainedRuleIDs.contains(rule.id)
            ? Self.fanCurveHysteresisCelsius : 0
        let matched: Bool
        switch rule.op {
        case .above: matched = value > rule.threshold - margin
        case .below: matched = value < rule.threshold + margin
        case .changed, .pressed: matched = false
        }
        let msg = Self.numericMessage(label: label, value: value, threshold: rule.threshold, unit: unit, temperatureUnit: temperatureUnit)
        return (matched, msg)
    }

    /// The notification text. A temperature (in Celsius) is shown in `temperatureUnit`, threshold included.
    static func numericMessage(label: String, value: Double, threshold: Double, unit: String, temperatureUnit: TemperatureUnit?) -> String {
        if let temperatureUnit {
            return LF("%@ is %.1f%@ (threshold %.1f%@)", L(label),
                      temperatureUnit.fromCelsius(value), temperatureUnit.suffix,
                      temperatureUnit.fromCelsius(threshold), temperatureUnit.suffix)
        }
        return LF("%@ is %.1f%@ (threshold %.1f%@)", L(label), value, unit, threshold, unit)
    }

    private func checkChanged(metric: RuleMetric, current: String, label: String) -> (Bool, String) {
        guard !current.isEmpty, let prev = previousStateValues[metric] else { return (false, "") }
        return (prev != current, LF("%@ changed: %@ → %@", L(label), L(prev), L(current)))
    }

    private func updateStateSnapshots(_ snapshot: TelemetrySnapshot) {
        previousStateValues[.internetConnected] = snapshot.network.isInternetReachable ? "1" : "0"
        if !snapshot.network.publicIPAddress.isEmpty {
            previousStateValues[.publicIPChanged] = snapshot.network.publicIPAddress
        }
        previousStateValues[.ipv4Changed] = snapshot.network.interfaces.flatMap(\.ipv4Addresses).sorted().joined(separator: ",")
        previousStateValues[.ipv6Changed] = snapshot.network.interfaces.flatMap(\.ipv6Addresses).sorted().joined(separator: ",")
        previousStateValues[.wifiSSIDChanged] = snapshot.network.wifiSSID
        previousStateValues[.powerSourceChanged] = snapshot.battery.hasExternalPower ? "AC" : "Battery"
    }
}

@MainActor
public final class RuleCoordinator: ObservableObject {
    @Published public private(set) var recentEvents: [TriggeredRuleEvent] = []
    let evaluator = RuleEvaluator()
    private var warningTracker = SMARTWarningTracker()
    public var onOpenModuleMenu: ((ModuleID) -> Void)?

    /// The fan speed, in percent, the sustained fan curve rules ask for; recomputed every tick.
    /// nil when no curve rule is active, a sustained "fans automatic" rule blocks them, or the
    /// temperature cannot be read. `FanModeController` applies it.
    public private(set) var fanDemandPercent: Double?

    public init() {}

    /// Modules the rules need sampled while the screen is locked. Fan actions also need
    /// sensors, since fan control reads temperatures and fan state.
    public nonisolated static func modules(for rules: [RuleDefinition]) -> Set<ModuleID> {
        var modules: Set<ModuleID> = []
        for rule in rules where rule.enabled {
            if let module = rule.metric.sourceModule { modules.insert(module) }
            if rule.action == .setFanCurve || rule.action == .setFanAutomatic { modules.insert(.sensors) }
        }
        return modules
    }

    /// Extra sampling work the rules need beyond the modules themselves.
    public nonisolated static func extras(for rules: [RuleDefinition]) -> Set<CollectExtra> {
        var extras: Set<CollectExtra> = []
        for rule in rules where rule.enabled {
            switch rule.metric {
            case .ssdTemperatureCelsius, .ssdLifeUsedPercent: extras.insert(.fastSMART)
            case .gpuPowerWatts: extras.insert(.ioReport)
            default: break
            }
        }
        return extras
    }

    /// Timers must not count time the data was not being refreshed.
    public func samplingModeChanged(from: SamplingMode, to: SamplingMode) {
        if to == .stopped { return } // Fans are released by FanModeController.releaseForSleep.
        if from == .stopped {
            evaluator.reset(ruleIDs: nil)
        } else if from == .reduced && to == .normal {
            evaluator.reset(ruleIDs: evaluator.skippedRuleIDs)
        }
    }

    public func requestNotificationPermissions() {
        #if os(macOS)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }

    public func processTick(rules: [RuleDefinition], snapshot: TelemetrySnapshot, temperatureUnit: TemperatureUnit = .celsius) {
        let events = evaluator.evaluate(rules: rules, snapshot: snapshot, temperatureUnit: temperatureUnit)
        for ev in events {
            recentEvents.insert(ev, at: 0)
            if recentEvents.count > 25 {
                recentEvents.removeLast(recentEvents.count - 25)
            }
            executeAction(ev)
        }
        for disk in warningTracker.newlyWarning(snapshot.disk.smartDisks) {
            sendNotification(
                title: L("Drive health warning"),
                body: LF("%@: %@", disk.deviceName, SMARTWarningTracker.reason(for: disk))
            )
        }
        fanDemandPercent = Self.fanDemand(rules: rules, sustained: evaluator.sustainedRuleIDs, snapshot: snapshot)
    }

    /// The highest target of the sustained fan curve rules at the current temperature.
    static func fanDemand(rules: [RuleDefinition], sustained: Set<UUID>, snapshot: TelemetrySnapshot) -> Double? {
        let active = rules.filter { $0.enabled && sustained.contains($0.id) }
        if active.contains(where: { $0.action == .setFanAutomatic }) { return nil }
        return active
            .filter { $0.action == .setFanCurve && !$0.fanCurve.isEmpty }
            .compactMap { rule -> Double? in
                guard let temperature = MenubarReadout.temperature(snapshot.sensors, fanCurveSensor: rule.fanCurveSensor) else { return nil }
                return FanCurveInterpolator.targetSpeedPercent(forTemperature: temperature, curve: rule.fanCurve)
            }
            .max()
    }

    private func executeAction(_ event: TriggeredRuleEvent) {
        switch event.rule.action {
        case .banner, .alert:
            sendNotification(title: event.rule.displayName(), body: event.summary)
        case .openMenu:
            if let mod = event.rule.targetModule {
                onOpenModuleMenu?(mod)
            }
        case .setFanCurve, .setFanAutomatic:
            break // Folded into fanDemandPercent every tick.
        }
    }

    private func sendNotification(title: String, body: String) {
        #if os(macOS)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
        #endif
    }
}
