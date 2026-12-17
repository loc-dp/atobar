import XCTest
import SettingsKit
@testable import AtoCore

final class SamplingModeTests: XCTestCase {
    private let everyModule = Set(ModuleID.allCases)

    private func plan(
        _ mode: SamplingMode,
        focused: ModuleID? = nil,
        enabled: Set<ModuleID>? = nil,
        combined: Bool = false,
        cpuGPUCombined: Bool = false,
        ruleModules: Set<ModuleID> = [],
        ruleExtras: Set<CollectExtra> = [],
        historyTick: Bool = false,
        hudModules: Set<ModuleID> = []
    ) -> CollectPlan {
        CollectPlan.make(
            mode: mode,
            focused: focused,
            enabled: enabled ?? everyModule,
            combined: combined,
            cpuGPUCombined: cpuGPUCombined,
            ruleModules: ruleModules,
            ruleExtras: ruleExtras,
            historyTick: historyTick,
            hudModules: hudModules
        )
    }

    func testHistoryTickAddsOnlyMissingModules() {
        let p = plan(.normal, enabled: [.cpu, .memory], historyTick: true)
        XCTAssertEqual(p.historyOnly, [.gpu, .disks, .network, .sensors, .power])
        XCTAssertTrue(p.modules.isSuperset(of: CollectPlan.historyModules))
        XCTAssertFalse(p.processes)
        XCTAssertFalse(p.ports)
    }

    func testNoHistoryTickNoExtraModules() {
        let p = plan(.normal, enabled: [.cpu, .memory], historyTick: false)
        XCTAssertTrue(p.historyOnly.isEmpty)
        XCTAssertEqual(p.modules, [.cpu, .memory])
    }

    func testHistoryTickNetworkHasNoProbes() {
        let off = plan(.normal, enabled: [.cpu], historyTick: true)
        XCTAssertTrue(off.probes)
        XCTAssertFalse(off.networkProbes)
        XCTAssertTrue(off.modules.contains(.network))

        let on = plan(.normal, enabled: [.cpu, .network], historyTick: true)
        XCTAssertTrue(on.networkProbes)
        XCTAssertFalse(on.historyOnly.contains(.network))
    }

    func testHUDModulesSampledInNormalOnly() {
        let normal = plan(.normal, enabled: [.cpu], hudModules: [.gpu, .sensors])
        XCTAssertEqual(normal.modules, [.cpu, .gpu, .sensors])
        XCTAssertTrue(normal.historyOnly.isEmpty)

        let reduced = plan(.reduced, enabled: [.cpu], hudModules: [.gpu, .sensors])
        XCTAssertTrue(reduced.modules.isEmpty)
    }

    func testHUDModuleWithoutASamplerStaysOutOfModules() {
        let p = plan(.normal, enabled: [.cpu], hudModules: [.weather])
        XCTAssertEqual(p.modules, [.cpu])
    }

    func testHistoryOnlyExcludesHUDModules() {
        let p = plan(.normal, enabled: [.cpu], historyTick: true, hudModules: [.gpu, .network])
        XCTAssertFalse(p.historyOnly.contains(.gpu))
        XCTAssertFalse(p.historyOnly.contains(.network))
        XCTAssertEqual(p.historyOnly, [.memory, .disks, .sensors, .power])
        XCTAssertTrue(p.networkProbes)
    }

    func testReducedIgnoresHistoryTick() {
        let reduced = plan(.reduced, enabled: [.cpu], ruleModules: [.cpu], historyTick: true, hudModules: [.gpu])
        XCTAssertEqual(reduced.modules, [.cpu])
        XCTAssertTrue(reduced.historyOnly.isEmpty)
        let stopped = plan(.stopped, historyTick: true, hudModules: [.gpu])
        XCTAssertTrue(stopped.modules.isEmpty)
        XCTAssertTrue(stopped.historyOnly.isEmpty)
    }

    func testLockGivesReducedSleepGivesStopped() {
        var conditions = SamplingConditions()
        XCTAssertEqual(conditions.mode, .normal)

        let lock = conditions.set(.sessionLocked, true)
        XCTAssertEqual(lock.from, .normal)
        XCTAssertEqual(lock.to, .reduced)
        XCTAssertEqual(conditions.mode, .reduced)

        let screens = conditions.set(.screensAsleep, true)
        XCTAssertEqual(screens.from, .reduced)
        XCTAssertEqual(screens.to, .reduced)

        let sleep = conditions.set(.systemSleeping, true)
        XCTAssertEqual(sleep.from, .reduced)
        XCTAssertEqual(sleep.to, .stopped)
        XCTAssertEqual(conditions.active, [.sessionLocked, .screensAsleep, .systemSleeping])

        var fresh = SamplingConditions()
        let onlySleep = fresh.set(.systemSleeping, true)
        XCTAssertEqual(onlySleep.from, .normal)
        XCTAssertEqual(onlySleep.to, .stopped)
        let wake = fresh.set(.systemSleeping, false)
        XCTAssertEqual(wake.from, .stopped)
        XCTAssertEqual(wake.to, .normal)
        XCTAssertTrue(fresh.active.isEmpty)
    }

    func testWakeWhileLockedStaysReduced() {
        var conditions = SamplingConditions()
        _ = conditions.set(.sessionLocked, true)
        _ = conditions.set(.systemSleeping, true)
        let wake = conditions.set(.systemSleeping, false)
        XCTAssertEqual(wake.from, .stopped)
        XCTAssertEqual(wake.to, .reduced)

        let unlock = conditions.set(.sessionLocked, false)
        XCTAssertEqual(unlock.from, .reduced)
        XCTAssertEqual(unlock.to, .normal)
    }

    func testReducedPlanIgnoresFocus() {
        let p = plan(.reduced, focused: .cpu, ruleModules: [.cpu])
        XCTAssertFalse(p.processes)
        XCTAssertNil(p.detailedFor)
        XCTAssertFalse(p.probes)
    }

    func testReducedPlanSamplesOnlyRuleModules() {
        let p = plan(.reduced, enabled: everyModule, combined: true, cpuGPUCombined: true, ruleModules: [.cpu, .sensors])
        XCTAssertEqual(p.modules, [.cpu, .sensors])

        XCTAssertEqual(plan(.reduced, ruleModules: []).modules, [])
    }

    func testNormalPlanRunsProcessesForFocusedModule() {
        let disks = plan(.normal, focused: .disks)
        XCTAssertTrue(disks.processes)
        XCTAssertEqual(disks.detailedFor, .disks)
        XCTAssertTrue(disks.probes)

        for module in [ModuleID.cpu, .memory, .network] {
            XCTAssertTrue(plan(.normal, focused: module).processes, "\(module)")
        }

        let sensors = plan(.normal, focused: .sensors)
        XCTAssertFalse(sensors.processes)
        XCTAssertEqual(sensors.detailedFor, .sensors)

        XCTAssertFalse(plan(.normal, focused: nil).processes)
        XCTAssertNil(plan(.normal, focused: nil).detailedFor)
    }

    func testNormalPlanKeepsTodaysModuleSet() {
        // Every module enabled: everything with a sampler is collected.
        XCTAssertEqual(
            plan(.normal).modules,
            [.cpu, .gpu, .memory, .disks, .network, .sensors, .power]
        )
        // Combined mode pulls in the modules the combined item draws.
        XCTAssertEqual(
            plan(.normal, enabled: [], combined: true).modules,
            [.cpu, .memory, .disks, .network, .power]
        )
        // CPU+GPU combined pulls in the GPU.
        XCTAssertEqual(plan(.normal, enabled: [.cpu], cpuGPUCombined: true).modules, [.cpu, .gpu])
        // Rules add the modules their metrics read.
        XCTAssertEqual(plan(.normal, enabled: [.cpu], ruleModules: [.sensors]).modules, [.cpu, .sensors])
    }

    func testStoppedPlanIsEmpty() {
        let p = plan(.stopped, focused: .cpu, combined: true, cpuGPUCombined: true, ruleModules: [.cpu, .sensors])
        XCTAssertEqual(p.modules, [])
        XCTAssertNil(p.detailedFor)
        XCTAssertFalse(p.processes)
        XCTAssertFalse(p.probes)
    }

    func testSnapshotFreshModulesDefaultsToNilAndRoundTrips() throws {
        var s = TelemetrySnapshot()
        XCTAssertNil(s.freshModules)
        s.freshModules = [.cpu, .sensors]
        let decoded = try JSONDecoder().decode(TelemetrySnapshot.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(decoded.freshModules, [.cpu, .sensors])
    }

    func testHistoryRecordsProcessDiskAsReadPlusWrite() {
        var store = HistoryStore()
        var s = TelemetrySnapshot()
        s.disk.topProcesses = [
            ProcessGroup(
                id: "pid:42", displayName: "cp", bundlePath: nil, bundleIdentifier: nil, primaryPID: 42,
                uid: 501, memberCount: 1, diskReadBytesPerSec: 100, diskWriteBytesPerSec: 50
            )
        ]
        store.record(s)
        XCTAssertEqual(store.processDisk.values(for: "pid:42"), [150])
    }

    /// The Power Flow card shows the adapter and battery keys, whether or not the Sensors module is on.
    func testPowerFocusSamplesTheSensorsWithTheModuleOff() {
        let focused = plan(.normal, focused: .power, enabled: [.power])
        XCTAssertTrue(focused.modules.contains(.sensors))
        XCTAssertEqual(focused.detailedFor, .power)
        XCTAssertFalse(plan(.normal, focused: nil, enabled: [.power]).modules.contains(.sensors))
        XCTAssertFalse(plan(.normal, focused: .cpu, enabled: [.power]).modules.contains(.sensors))
        XCTAssertFalse(plan(.reduced, focused: .power, enabled: [.power]).modules.contains(.sensors))
        XCTAssertFalse(plan(.stopped, focused: .power, enabled: [.power]).modules.contains(.sensors))
    }

    func testExtraFlags() {
        // Normal: IOReport for CPU, GPU, Sensors and Power focus; fast SMART for Disks focus.
        for focus in [ModuleID.cpu, .gpu, .sensors, .power] {
            let p = plan(.normal, focused: focus)
            XCTAssertTrue(p.ioReport, "\(focus)")
            XCTAssertFalse(p.fastSMART, "\(focus)")
        }
        let disks = plan(.normal, focused: .disks)
        XCTAssertFalse(disks.ioReport)
        XCTAssertTrue(disks.fastSMART)

        let network = plan(.normal, focused: .network)
        XCTAssertFalse(network.ioReport)
        XCTAssertFalse(network.fastSMART)
        let unfocused = plan(.normal)
        XCTAssertFalse(unfocused.ioReport)
        XCTAssertFalse(unfocused.fastSMART)

        // Normal: rule extras add to the focus-driven flags.
        let ruleIO = plan(.normal, focused: .network, ruleExtras: [.ioReport])
        XCTAssertTrue(ruleIO.ioReport)
        XCTAssertFalse(ruleIO.fastSMART)
        let ruleSMART = plan(.normal, focused: .network, ruleExtras: [.fastSMART])
        XCTAssertFalse(ruleSMART.ioReport)
        XCTAssertTrue(ruleSMART.fastSMART)

        // Reduced: only what rules ask for, whatever is focused.
        let reduced = plan(.reduced, focused: .cpu)
        XCTAssertFalse(reduced.ioReport)
        XCTAssertFalse(reduced.fastSMART)
        let reducedExtras = plan(.reduced, ruleExtras: [.ioReport, .fastSMART])
        XCTAssertTrue(reducedExtras.ioReport)
        XCTAssertTrue(reducedExtras.fastSMART)
        let reducedIO = plan(.reduced, ruleExtras: [.ioReport])
        XCTAssertTrue(reducedIO.ioReport)
        XCTAssertFalse(reducedIO.fastSMART)

        // Stopped: nothing, even with extras.
        let stopped = plan(.stopped, focused: .cpu, ruleExtras: [.ioReport, .fastSMART])
        XCTAssertFalse(stopped.ioReport)
        XCTAssertFalse(stopped.fastSMART)
    }

    func testPortsOnlyWhenNetworkFocusedInNormalMode() {
        XCTAssertTrue(plan(.normal, focused: .network).ports)
        XCTAssertFalse(plan(.normal, focused: .cpu).ports)
        XCTAssertFalse(plan(.normal, focused: nil).ports)
        XCTAssertFalse(plan(.reduced, focused: .network).ports)
        XCTAssertFalse(plan(.stopped, focused: .network).ports)
    }
}
