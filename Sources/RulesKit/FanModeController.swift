import Foundation
import SettingsKit
import AtoCore

/// Preset fan curves, in percent of each fan's `minRPM…maxRPM` range.
public enum FanPresetCurves {
    static let silent = [
        FanCurvePoint(temperatureCelsius: 72, rpmPercent: 0),
        FanCurvePoint(temperatureCelsius: 92, rpmPercent: 80),
        FanCurvePoint(temperatureCelsius: 98, rpmPercent: 100)
    ]
    static let balanced = [
        FanCurvePoint(temperatureCelsius: 50, rpmPercent: 20),
        FanCurvePoint(temperatureCelsius: 70, rpmPercent: 50),
        FanCurvePoint(temperatureCelsius: 85, rpmPercent: 85),
        FanCurvePoint(temperatureCelsius: 93, rpmPercent: 100)
    ]
    static let cool = [
        FanCurvePoint(temperatureCelsius: 40, rpmPercent: 40),
        FanCurvePoint(temperatureCelsius: 65, rpmPercent: 70),
        FanCurvePoint(temperatureCelsius: 80, rpmPercent: 100)
    ]

    /// The preset's target at `temperature`, or nil for `.automatic` (the firmware decides).
    public static func percent(for preset: FanPreset, temperature: Double) -> Double? {
        switch preset {
        case .automatic: return nil
        case .silent: return FanCurveInterpolator.targetSpeedPercent(forTemperature: temperature, curve: silent)
        case .balanced: return FanCurveInterpolator.targetSpeedPercent(forTemperature: temperature, curve: balanced)
        case .cool: return FanCurveInterpolator.targetSpeedPercent(forTemperature: temperature, curve: cool)
        case .fullBlast: return 100
        }
    }
}

public enum FanControlMode: Equatable, Sendable {
    case preset(FanPreset)
    /// Per-fan RPM chosen by the user. Kept in memory only.
    case manual(targetsRPM: [Int: Double])
}

/// What is driving the fans right now, for the Fans card.
public enum FanControlStatus: Equatable, Sendable {
    case unavailable, automatic, preset(FanPreset), presetWithRule(FanPreset), rule, manual, thermalGuard
}

/// The single owner of the fans: the only code that calls `setFanTargetRPM` or
/// `restoreAutomaticFans` during normal operation. Each tick merges the user's mode, the rule
/// demand and the thermal guard into one target per fan.
@MainActor
public final class FanModeController: ObservableObject {
    /// The guard trips at this temperature once it has held for `guardHoldSeconds`.
    public static let guardTripCelsius = 100.0
    public static let guardHoldSeconds: TimeInterval = 5
    /// The guard clears below this temperature.
    public static let guardClearCelsius = 92.0
    /// A target closer than this to the last one sent is not written again.
    public static let writeStepRPM = 100.0

    @Published public private(set) var mode: FanControlMode
    @Published public private(set) var status: FanControlStatus
    public private(set) var ownsFans = false

    /// Sensors must be sampled whenever the mode is not automatic.
    public var needsSensors: Bool { mode != .preset(.automatic) }

    private let fanControl: FanControlling
    private let onPresetChosen: (FanPreset) -> Void
    private let now: () -> Date
    private var lastSentRPM: [Int: Double] = [:]
    private var guardTimerStart: Date?
    private var guardActive = false
    /// Whether the most recent tick had usable data. Manual writes wait for one.
    private var lastTickUsable = false

    public init(
        fanControl: FanControlling,
        initialPreset: FanPreset,
        onPresetChosen: @escaping (FanPreset) -> Void,
        now: @escaping () -> Date = Date.init
    ) {
        self.fanControl = fanControl
        self.onPresetChosen = onPresetChosen
        self.now = now
        self.mode = .preset(initialPreset)
        self.status = fanControl.isAvailable ? .automatic : .unavailable
    }

    // MARK: - User actions

    /// Applies and saves a preset. Automatic hands the fans back at once; the next tick takes
    /// them again if a rule demands a curve.
    public func selectPreset(_ preset: FanPreset) {
        setMode(.preset(preset))
        onPresetChosen(preset)
        lastSentRPM.removeAll()
        if preset == .automatic {
            handBack()
            if status != .unavailable { setStatus(.automatic) }
        }
    }

    /// Switches to manual, starting from the given speeds. Manual is never saved.
    public func enterManual(currentRPMs: [Int: Double]) {
        setMode(.manual(targetsRPM: currentRPMs))
    }

    /// Sets one fan's manual speed and writes it at once when the helper is available and the
    /// latest tick had usable data (not while the thermal guard holds the fans at full speed).
    /// Otherwise the target is stored and the next usable tick writes it.
    public func setManual(fanIndex: Int, rpm: Double) {
        var targets: [Int: Double] = [:]
        if case .manual(let current) = mode { targets = current }
        targets[fanIndex] = rpm
        setMode(.manual(targetsRPM: targets))
        guard fanControl.isAvailable, lastTickUsable, !guardActive else { return }
        fanControl.setFanTargetRPM(fanIndex: fanIndex, rpm: rpm)
        lastSentRPM[fanIndex] = rpm
        ownsFans = true
    }

    // MARK: - Tick

    public func tick(snapshot: TelemetrySnapshot, ruleDemandPercent: Double?) {
        let sensors = snapshot.sensors
        guard fanControl.isAvailable, sensors.fanControlAvailable, !sensors.fans.isEmpty,
              let temperature = sensors.maxTemperatureCelsius else {
            // The guard stays latched across missing data so it re-applies as soon as data
            // returns; only the trip timer restarts.
            handBack()
            guardTimerStart = nil
            lastTickUsable = false
            setStatus(fanControl.isAvailable ? .automatic : .unavailable)
            return
        }
        lastTickUsable = true

        let controlling = mode != .preset(.automatic) || ruleDemandPercent != nil
        updateGuard(controlling: controlling, temperature: temperature)

        if guardActive {
            setStatus(.thermalGuard)
            write(sensors.fans.map { ($0.id, rpm(percent: 100, fan: $0)) })
            return
        }

        switch mode {
        case .manual(let targets):
            setStatus(.manual)
            write(sensors.fans.map { ($0.id, targets[$0.id] ?? $0.currentRPM) })
        case .preset(let preset):
            let base = FanPresetCurves.percent(for: preset, temperature: temperature)
            guard let final = [base, ruleDemandPercent].compactMap({ $0 }).max() else {
                handBack()
                setStatus(.automatic)
                return
            }
            if preset == .automatic {
                setStatus(.rule)
            } else if let demand = ruleDemandPercent, let base, demand > base {
                setStatus(.presetWithRule(preset))
            } else {
                setStatus(.preset(preset))
            }
            let percent = min(100, max(0, final))
            write(sensors.fans.map { ($0.id, rpm(percent: percent, fan: $0)) })
        }
    }

    // MARK: - Lifecycle

    /// Hands the fans back before sleep and waits for it. The mode is kept for wake.
    public func releaseForSleep(anyFanManual: Bool) {
        release(anyFanManual: anyFanManual)
    }

    /// Hands the fans back on quit and waits for it.
    public func releaseForQuit(anyFanManual: Bool) {
        release(anyFanManual: anyFanManual)
    }

    /// At launch: fans left in manual by someone else (or a crashed run) go back to automatic.
    public func checkLeftover(snapshot: TelemetrySnapshot) {
        guard !ownsFans, snapshot.sensors.fans.contains(where: \.isManual) else { return }
        fanControl.restoreAutomaticFans(wait: false)
    }

    // MARK: - Private

    private func release(anyFanManual: Bool) {
        if ownsFans || anyFanManual {
            fanControl.restoreAutomaticFans(wait: true)
        }
        ownsFans = false
        lastSentRPM.removeAll()
        lastTickUsable = false
        resetGuard()
    }

    /// Published values are assigned only when they change, so the card does not redraw every tick.
    private func setStatus(_ value: FanControlStatus) {
        if status != value { status = value }
    }

    private func setMode(_ value: FanControlMode) {
        if mode != value { mode = value }
    }

    private func handBack() {
        if ownsFans {
            fanControl.restoreAutomaticFans(wait: false)
        }
        ownsFans = false
        lastSentRPM.removeAll()
    }

    private func resetGuard() {
        guardTimerStart = nil
        guardActive = false
    }

    private func updateGuard(controlling: Bool, temperature: Double) {
        guard controlling else {
            resetGuard()
            return
        }
        if temperature >= Self.guardTripCelsius {
            let start = guardTimerStart ?? now()
            guardTimerStart = start
            if now().timeIntervalSince(start) >= Self.guardHoldSeconds {
                guardActive = true
            }
        } else {
            guardTimerStart = nil
            if guardActive && temperature < Self.guardClearCelsius {
                guardActive = false
            }
        }
    }

    private func rpm(percent: Double, fan: FanReading) -> Double {
        fan.minRPM + percent / 100 * (fan.maxRPM - fan.minRPM)
    }

    private func write(_ targets: [(index: Int, rpm: Double)]) {
        for target in targets {
            if let last = lastSentRPM[target.index], abs(last - target.rpm) < Self.writeStepRPM {
                continue
            }
            fanControl.setFanTargetRPM(fanIndex: target.index, rpm: target.rpm)
            lastSentRPM[target.index] = target.rpm
        }
        ownsFans = true
    }
}
