import Foundation
import AtoCore
import RulesKit
import SettingsKit
import SMCKit

/// A moment of battery control to show.
public enum DemoBatteryScene: String, CaseIterable, Sendable {
    case off, holding, charging, sailing, topUp, discharging, calibrating, hotPaused, hotCannotPause
    /// Control is on, but the helper is not installed.
    case needsHelper
    case unsupported
}

extension DemoBatteryScene {
    /// The ceiling the scene holds, as the app would record it. nil where control is off or unsupported and while the
    /// charger may go to 100, in a Top Up and in a calibration's charge to full. Sailing waits at the lowest limit
    /// macOS offers. Without the helper macOS's own limit still holds, so that scene keeps its limit.
    var chargeLimit: Int? {
        switch self {
        case .off, .unsupported, .topUp, .calibrating: return nil
        case .sailing: return 80
        default: return limit
        }
    }
}

/// Battery control on a Mac that does not exist: the real controller on top of a fake battery, so the scenes
/// cannot show anything the app would not. Nothing here reaches the SMC, macOS's charge limit or the helper.
public enum DemoBatteryControl {
    /// Without a `markerURL` the marker is a temporary file, removed with the last closure that uses it.
    public static func dependencies(for scene: DemoBatteryScene, markerURL: URL? = nil) -> BatteryControlDependencies {
        let battery = DemoBattery(scene, markerURL: markerURL ?? temporaryMarkerURL())
        return BatteryControlDependencies(
            read: { battery.reading },
            capabilities: { scene.capabilities },
            helperState: { scene == .needsHelper ? .notInstalled : .current },
            limiter: battery,
            session: battery,
            restoreHardware: { true },
            isSleepDisabled: { false },
            marker: BatteryMarkerStore(url: battery.markerURL),
            now: { DemoClock.now }
        )
    }

    /// For a caller that removes the file itself, as a process must that ends without releasing anything.
    public static func temporaryMarkerURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("atobar-demo-battery-\(UUID().uuidString).json")
    }

    /// A controller that has arrived in the scene. It is never started, so nothing changes by itself.
    /// Writes the scene's choices to `settingsStore`, which must not be the user's own.
    @MainActor
    public static func controller(
        for scene: DemoBatteryScene, settingsStore: SettingsStore, markerURL: URL? = nil
    ) async -> BatteryController {
        var settings = BatteryPreferences()
        settings.enabled = scene != .off && scene != .unsupported
        settings.limit = scene.limit
        settings.sailing = scene == .sailing
        if settings.enabled {
            settings.schedules = [BatterySchedule(weekdays: [2, 4, 6], hour: 7, minute: 0, action: .topUp)]
        }
        settingsStore.settings.battery = settings

        let controller = BatteryController(
            dependencies: dependencies(for: scene, markerURL: markerURL), settingsStore: settingsStore
        )
        // The surfaces ask when they appear, which a controller that was never started does not answer.
        controller.askHelper()
        await controller.check()
        switch scene {
        case .topUp: controller.startTopUp()
        case .discharging: controller.startDischarge()
        case .calibrating: controller.startCalibration()
        default: return controller
        }
        // The first check asks for the change, the second sees it.
        await controller.check()
        await controller.check()
        return controller
    }

    /// `sample` as the scene's battery, for the cards around the Charging card.
    public static func sample(for scene: DemoBatteryScene, from sample: BatterySample) -> BatterySample {
        let isAdapterCut = scene == .discharging || scene == .calibrating
        let reading = scene.reading(isAdapterCut: isAdapterCut)
        var result = sample
        result.chargePercent = Double(reading.percent ?? 0)
        result.isPluggedIn = !isAdapterCut
        result.adapterPausedByAtoBar = isAdapterCut
        result.state = isAdapterCut ? .draining : reading.isCharging ? .charging : .paused
        result.batteryWatts = scene.power.battery
        result.chargeLimit = scene.chargeLimit
        if isAdapterCut {
            let minutes = Double(sample.timeRemainingMinutes ?? 0)
            result.timeRemainingMinutes = Int(minutes * result.chargePercent / sample.chargePercent)
        } else {
            // 16% in 42 minutes.
            let missing = Double(scene.chargesTo) - result.chargePercent
            result.timeRemainingMinutes = reading.isCharging ? Int(missing * 42 / 16) : nil
        }
        return result
    }
}

extension DemoBatteryControl {
    /// `sensors` with the adapter and battery power of the scene, for the Power Flow card.
    public static func sensors(for scene: DemoBatteryScene, from sensors: SensorsSample) -> SensorsSample {
        var result = sensors
        let power = scene.power
        for (id, label, watts) in [("PDTR", "DC In Power", power.adapter), ("PPBR", "Battery Power", power.battery)] {
            let reading = SensorReading(id: id, label: label, kind: .power, value: watts, isSimple: false)
            if let index = result.sensors.firstIndex(where: { $0.id == id }) {
                result.sensors[index] = reading
            } else {
                result.sensors.append(reading)
            }
        }
        return result
    }
}

private extension DemoBatteryScene {
    /// Watts from the adapter, and into the battery (negative out of it). 30.2 W in with 11.6 W used leaves 18.4 W
    /// for the battery, less what the conversion loses.
    var power: (adapter: Double, battery: Double) {
        if [.discharging, .calibrating].contains(self) { return (0, -9.4) }
        if reading(isAdapterCut: false).isCharging { return (30.2, 18.4) }
        // Plugged in and held: the adapter carries the Mac and the battery rests.
        return (11.8, 0)
    }

    var capabilities: BatteryCapabilities {
        BatteryCapabilities.resolve(
            hasBattery: true,
            appleLimits: self == .unsupported ? [] : [80, 85, 90, 95, 100],
            hardware: self == .unsupported ? BatteryHardware() : BatteryHardware(canDischarge: true, hasLED: true)
        )
    }

    /// Holding stands at 85, the lowest limit that offers Sailing, so that the pane shows all three choices.
    var limit: Int {
        switch self {
        case .sailing: return 90
        case .holding: return 85
        default: return 80
        }
    }

    var chargesTo: Int { [.off, .unsupported, .topUp].contains(self) ? 100 : limit }

    func reading(isAdapterCut: Bool) -> BatteryReading {
        let percent: Int
        switch self {
        case .off, .unsupported: percent = 84
        case .holding: percent = 85
        case .charging: percent = 64
        case .sailing: percent = 86
        case .topUp: percent = 92
        case .discharging: percent = 88
        // One point over the limit: macOS would run a battery that is further over down by itself, and the
        // Discharge button, which this scene shows waiting for the helper, would have nothing to do.
        case .needsHelper: percent = 81
        // Full at first, so that the calibration is in its second step by the time the adapter is cut.
        case .calibrating: percent = isAdapterCut ? 62 : 100
        case .hotPaused: percent = 83
        case .hotCannotPause: percent = 62
        }
        let isCharging = [.off, .charging, .topUp, .hotCannotPause, .unsupported].contains(self)
        return BatteryReading(
            percent: percent,
            isCharging: isCharging && !isAdapterCut,
            externalConnected: true,
            cableConnected: true,
            temperatureCelsius: [.hotPaused, .hotCannotPause].contains(self) ? 39 : 31,
            isAdapterCut: isAdapterCut
        )
    }
}

/// Answers like macOS and like the helper, and remembers only what was asked of it.
private final class DemoBattery: ChargeLimiting, BatterySessionControlling, @unchecked Sendable {
    let markerURL: URL
    let events = AsyncStream<BatterySessionReport> { $0.finish() }

    private let scene: DemoBatteryScene
    private let lock = NSLock()
    private var limit: Int
    private var isAdapterCut = false

    init(_ scene: DemoBatteryScene, markerURL: URL) {
        self.scene = scene
        self.markerURL = markerURL
        limit = scene.limit
    }

    deinit { try? FileManager.default.removeItem(at: markerURL) }

    var reading: BatteryReading { scene.reading(isAdapterCut: lock.withLock { isAdapterCut }) }

    func availableLimits() async -> [Int] {
        guard case .apple(let limits) = scene.capabilities.backend else { return [] }
        return limits
    }

    func currentLimit() async throws -> Int { lock.withLock { limit } }
    func setLimit(_ percent: Int) async throws { lock.withLock { limit = percent } }

    func open() async throws -> BatterySessionID { BatterySessionID(1) }

    func send(_ command: BatteryCommand, in session: BatterySessionID) async throws {
        switch command {
        case .dischargeOn: lock.withLock { isAdapterCut = true }
        case .dischargeOff: lock.withLock { isAdapterCut = false }
        default: break
        }
    }

    func stop() async -> Bool { stopForQuit() }

    func stopForQuit() -> Bool {
        lock.withLock { isAdapterCut = false }
        return true
    }

    func keepAlive() {}
}
