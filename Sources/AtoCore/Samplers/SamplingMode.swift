import Foundation
import SettingsKit

/// How much the telemetry loop does.
/// - normal: every enabled module at the user's interval, details for the open popover.
/// - reduced: screen locked or asleep; only what rules read, every 5 s, no probes.
/// - stopped: system asleep; no timer.
public enum SamplingMode: Sendable, Equatable {
    case normal, reduced, stopped
}

public enum SamplingCondition: Sendable, Hashable {
    case screensAsleep
    case sessionLocked
    case systemSleeping
}

/// The set of active conditions and the mode they give. System sleep wins over the rest.
public struct SamplingConditions: Sendable, Equatable {
    public private(set) var active: Set<SamplingCondition> = []

    public init() {}

    public var mode: SamplingMode {
        if active.contains(.systemSleeping) { return .stopped }
        return active.isEmpty ? .normal : .reduced
    }

    @discardableResult
    public mutating func set(_ c: SamplingCondition, _ on: Bool) -> (from: SamplingMode, to: SamplingMode) {
        let from = mode
        if on {
            active.insert(c)
        } else {
            active.remove(c)
        }
        return (from, mode)
    }
}

/// Extra collection a rule can ask for beyond the modules it reads.
public enum CollectExtra: Hashable, Sendable {
    /// Energy and utilisation counters from IOReport.
    case ioReport
    /// SMART reads every 60 s instead of every 10 minutes.
    case fastSMART
}

/// What one telemetry tick collects.
public struct CollectPlan: Equatable, Sendable {
    /// Modules whose sampler runs (only modules with a sampler appear).
    public var modules: Set<ModuleID>
    /// The module whose popover is open, sampled in detail.
    public var detailedFor: ModuleID?
    /// Run the per-process pass.
    public var processes: Bool
    /// Network ping and public IP refresh.
    public var probes: Bool
    /// Read the IOReport counters.
    public var ioReport: Bool
    /// Read SMART at the fast interval.
    public var fastSMART: Bool
    /// Scan the user's listening TCP ports.
    public var ports: Bool
    /// Modules added only for history on this tick (a subset of `modules`).
    public var historyOnly: Set<ModuleID>
    /// Measure what each app uses, for the history.
    public var appUsage: Bool

    /// Network probes run only when Network is sampled for the user, not for history alone.
    public var networkProbes: Bool { probes && !historyOnly.contains(.network) }

    public init(
        modules: Set<ModuleID>,
        detailedFor: ModuleID?,
        processes: Bool,
        probes: Bool,
        ioReport: Bool = false,
        fastSMART: Bool = false,
        ports: Bool = false,
        historyOnly: Set<ModuleID> = [],
        appUsage: Bool = false
    ) {
        self.modules = modules
        self.detailedFor = detailedFor
        self.processes = processes
        self.probes = probes
        self.ioReport = ioReport
        self.fastSMART = fastSMART
        self.ports = ports
        self.historyOnly = historyOnly
        self.appUsage = appUsage
    }

    /// Popovers that show a per-process list.
    public static let processModules: Set<ModuleID> = [.cpu, .memory, .network, .disks]

    /// Modules whose samples feed the history database.
    public static let historyModules: Set<ModuleID> = [.cpu, .gpu, .memory, .disks, .network, .sensors, .power]

    public static func make(
        mode: SamplingMode,
        focused: ModuleID?,
        enabled: Set<ModuleID>,
        combined: Bool,
        cpuGPUCombined: Bool,
        ruleModules: Set<ModuleID>,
        ruleExtras: Set<CollectExtra> = [],
        historyTick: Bool = false,
        hudModules: Set<ModuleID> = []
    ) -> CollectPlan {
        switch mode {
        case .stopped:
            return CollectPlan(modules: [], detailedFor: nil, processes: false, probes: false)
        case .reduced:
            return CollectPlan(
                modules: ruleModules.intersection(sampledModules),
                detailedFor: nil,
                processes: false,
                probes: false,
                ioReport: ruleExtras.contains(.ioReport),
                fastSMART: ruleExtras.contains(.fastSMART)
            )
        case .normal:
            var modules: Set<ModuleID> = []
            func add(_ id: ModuleID, _ condition: Bool) {
                if condition { modules.insert(id) }
            }
            add(.cpu, enabled.contains(.cpu) || combined)
            add(.gpu, enabled.contains(.gpu) || cpuGPUCombined)
            add(.memory, enabled.contains(.memory) || combined)
            add(.disks, enabled.contains(.disks) || combined)
            add(.network, enabled.contains(.network) || combined)
            // The Power Flow card reads its keys from the sensors, so the Power popover needs them with the module off.
            add(.sensors, enabled.contains(.sensors) || focused == .power)
            add(.power, enabled.contains(.power) || combined)
            modules.formUnion(ruleModules.intersection(sampledModules))
            modules.formUnion(hudModules.intersection(sampledModules))
            let historyOnly = historyTick ? historyModules.subtracting(modules) : []
            modules.formUnion(historyOnly)
            return CollectPlan(
                modules: modules,
                detailedFor: focused,
                processes: focused.map { processModules.contains($0) } ?? false,
                probes: true,
                ioReport: ruleExtras.contains(.ioReport) || focused.map { ioReportFocus.contains($0) } ?? false,
                fastSMART: ruleExtras.contains(.fastSMART) || focused == .disks,
                ports: focused == .network,
                historyOnly: historyOnly,
                appUsage: historyTick
            )
        }
    }

    /// Popovers that show IOReport data. Power shows the GPU and rail watts of its Power Flow card.
    static let ioReportFocus: Set<ModuleID> = [.cpu, .gpu, .sensors, .power]

    /// Modules that have a sampler in the telemetry loop.
    static let sampledModules: Set<ModuleID> = [.cpu, .gpu, .memory, .disks, .network, .sensors, .power]
}
