import Darwin
import Foundation
import XCTest
import AtoCore
import AtoDemo
import RulesKit
import SettingsKit

final class DemoDataTests: XCTestCase {
    private func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(DemoTelemetry.snapshot())
    }

    func testSnapshotIsDeterministic() throws {
        XCTAssertEqual(try encoded(), try encoded())
    }

    func testFixtureHasNoMachineData() throws {
        let text = String(decoding: try encoded(), as: UTF8.self)
        for secret in [ProcessInfo.processInfo.hostName, NSUserName()]
        where secret.count >= 4 && secret.lowercased() != "localhost" {
            XCTAssertFalse(text.contains(secret), "snapshot contains \(secret)")
        }
        let home = NSHomeDirectory()
        if home != "/" {
            XCTAssertFalse(text.contains(home.hasSuffix("/") ? home : home + "/"), "snapshot contains the home path")
        }
    }

    func testFixtureCoversShowcase() {
        let s = DemoTelemetry.snapshot()
        let ports = s.network.listeningPorts ?? []
        XCTAssertGreaterThanOrEqual(ports.count, 2)
        XCTAssertTrue(ports.contains { $0.container != nil })
        XCTAssertFalse(s.cpu.topProcesses.isEmpty)
        XCTAssertFalse(s.memory.topProcesses.isEmpty)
        XCTAssertEqual(s.sensors.fans.count, 2)
        XCTAssertGreaterThanOrEqual(s.battery.bluetoothDevices.count, 2)
        XCTAssertEqual(s.timestamp, DemoClock.now)
        XCTAssertEqual(s.cpu.cores.count, 12)
        XCTAssertEqual(s.network.publicIPAddress, "")
    }

    func testHistoriesAreFull() {
        let h = DemoTelemetry.histories()
        let percent: [(String, [Double])] = [
            ("cpu", h.cpu), ("gpu", h.gpu), ("memory", h.memory), ("memoryUsed", h.memoryUsed)
        ]
        for (name, values) in percent {
            XCTAssertEqual(values.count, 120, name)
            XCTAssertTrue(values.allSatisfy { $0 >= 0 && $0 <= 100 }, name)
        }
        let rates: [(String, [Double])] = [
            ("diskRead", h.diskRead), ("diskWrite", h.diskWrite), ("netDown", h.netDown), ("netUp", h.netUp)
        ]
        for (name, values) in rates {
            XCTAssertEqual(values.count, 120, name)
            XCTAssertTrue(values.allSatisfy { $0 >= 0 && $0.isFinite }, name)
        }
        XCTAssertEqual(DemoTelemetry.histories().cpu, h.cpu)
    }

    func testHistoriesEndAtSnapshotValues() {
        let s = DemoTelemetry.snapshot()
        let h = DemoTelemetry.histories()
        XCTAssertEqual(h.cpu.last, s.cpu.totalPercent)
        XCTAssertEqual(h.gpu.last, s.gpu.utilizationPercent)
        XCTAssertEqual(h.memory.last, s.memory.pressurePercent)
        XCTAssertEqual(h.memoryUsed.last, s.memory.usedPercent)
        XCTAssertEqual(h.diskRead.last, s.disk.readBytesPerSec)
        XCTAssertEqual(h.diskWrite.last, s.disk.writeBytesPerSec)
        XCTAssertEqual(h.netDown.last, s.network.downloadBytesPerSec)
        XCTAssertEqual(h.netUp.last, s.network.uploadBytesPerSec)
    }

    func testMemoryIsARealConfiguration() {
        let m = DemoTelemetry.snapshot().memory
        XCTAssertEqual(m.totalBytes, 36 << 30)
        XCTAssertEqual(m.usedPercent, 61, accuracy: 1)
    }

    func testDemoHistoryStoreSpansThirtyDays() async {
        let store = DemoHistoryStore()
        let through = Int(DemoClock.now.timeIntervalSince1970)
        let from = through - 30 * 86_400
        for tier in HistoryTier.allCases {
            let rows = await store.rows(tier: tier, from: from, through: through)
            XCTAssertFalse(rows.isEmpty, "\(tier)")
            XCTAssertTrue(rows.allSatisfy { $0.ts >= from && $0.ts <= through }, "\(tier)")
            XCTAssertEqual(rows.map(\.ts), rows.map(\.ts).sorted(), "\(tier)")
            XCTAssertTrue(rows.contains { $0.values[.cpu] != nil }, "\(tier)")
        }
        let hours = await store.rows(tier: .hour, from: from, through: through)
        XCTAssertGreaterThanOrEqual((hours.last?.ts ?? 0) - (hours.first?.ts ?? 0), 29 * 86_400)
    }

    func testDemoHistoryStoreIsDeterministic() async {
        let a = await DemoHistoryStore().rows(tier: .hour, from: 0, through: Int.max)
        let b = await DemoHistoryStore().rows(tier: .hour, from: 0, through: Int.max)
        XCTAssertEqual(a, b)
    }

    @MainActor
    func testServicesAreLoaded() {
        let weather = DemoServices.weather()
        XCTAssertEqual(weather.current.locationName, "Hanoi")
        XCTAssertEqual(weather.locationStatus, .ready)
        let calendar = DemoServices.calendar()
        XCTAssertEqual(calendar.events.count, 3)
        XCTAssertTrue(calendar.calendarAuthorized)
    }

    func testDemoFanControl() {
        let fans = DemoFanControl()
        XCTAssertTrue(fans.isAvailable)
        XCTAssertNil(fans.lastError)
        fans.setFanTargetRPM(fanIndex: 0, rpm: 3000)
        fans.restoreAutomaticFans(wait: true)
        XCTAssertNil(fans.lastError)
        XCTAssertFalse(DemoFanControl(isAvailable: false).isAvailable)
    }

    func testLiveHistoryFillsEveryPopoverWindow() {
        let live = DemoTelemetry.liveHistory()
        let series: [TieredHistory] = [
            live.cpu, live.cpuPerformance, live.cpuEfficiency, live.gpu, live.memory, live.diskRead, live.diskWrite,
            live.netDown, live.netUp, live.ping, live.temperature, live.systemPower, live.batteryPercent, live.fanRPM
        ]
        for tiers in series {
            for range in HistoryRange.liveRanges {
                XCTAssertEqual(tiers.values(range).count, TieredHistory.pointsPerRange, "\(range)")
            }
        }
    }

    func testLiveHistoryEndsAtSnapshotValues() throws {
        let s = DemoTelemetry.snapshot()
        let live = DemoTelemetry.liveHistory()
        XCTAssertEqual(live.cpu.latest, s.cpu.totalPercent)
        XCTAssertEqual(live.cpuPerformance.latest, s.cpu.performancePercent)
        XCTAssertEqual(live.cpuEfficiency.latest, s.cpu.efficiencyPercent)
        XCTAssertEqual(live.gpu.latest, s.gpu.utilizationPercent)
        XCTAssertEqual(live.memory.latest, s.memory.pressurePercent)
        XCTAssertEqual(live.diskRead.latest, s.disk.readBytesPerSec)
        XCTAssertEqual(live.netUp.latest, s.network.uploadBytesPerSec)
        XCTAssertEqual(live.ping.latest, s.network.pingLatencyMs)
        XCTAssertEqual(live.temperature.latest, s.sensors.cpuTemperatureCelsius)
        XCTAssertEqual(live.systemPower.latest, s.sensors.reading(id: "PSTR")?.value)
        XCTAssertEqual(live.fanRPM.latest, s.sensors.fans.map(\.currentRPM).max())
        XCTAssertEqual(live.batteryPercent.latest, s.battery.chargePercent)
        // The last two minutes are the menu bar's own history, so the 1m chart matches the menu bar.
        XCTAssertEqual(live.cpu.values(.minute), Array(DemoTelemetry.histories().cpu.suffix(60)))
    }

    func testLiveHistoryIsDeterministicAndHasProcessSparklines() throws {
        let a = DemoTelemetry.liveHistory()
        let b = DemoTelemetry.liveHistory()
        for range in HistoryRange.liveRanges {
            XCTAssertEqual(a.cpu.values(range), b.cpu.values(range))
            XCTAssertEqual(a.netDown.values(range), b.netDown.values(range))
        }
        let top = try XCTUnwrap(DemoTelemetry.snapshot().cpu.topProcesses.first)
        XCTAssertFalse(a.processCPU.values(for: top.id).isEmpty)
        XCTAssertEqual(a.processCPU.values(for: top.id), b.processCPU.values(for: top.id))
        XCTAssertEqual(a.processCPU.values(for: top.id).last, top.cpuPercent)
    }
}

/// Every scene is what its name says, as the real controller sees it.
@MainActor
final class DemoBatteryControlTests: XCTestCase {
    private var url: URL!

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("demo-battery-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
    }

    private func state(_ scene: DemoBatteryScene) async -> BatteryControlState {
        let store = SettingsStore(fileURL: url, saveDelay: 60)
        return await DemoBatteryControl.controller(for: scene, settingsStore: store).state
    }

    func testScenesWithoutControl() async {
        let off = await state(.off)
        XCTAssertEqual(off.availability, .off)
        XCTAssertEqual(off.helper, .current, "the pane asks, and must not wait for an answer")
        let unsupported = await state(.unsupported)
        XCTAssertEqual(unsupported.availability, .unsupported)
    }

    func testScenesShowTheirStatus() async {
        let expected: [(DemoBatteryScene, BatteryStatus, BatteryActivity)] = [
            (.holding, .holding(at: 85), .none),
            (.charging, .charging(to: 80), .none),
            (.sailing, .sailing(from: 90, to: 80), .none),
            (.topUp, .topUp, .topUp),
            (.discharging, .discharging(to: 80), .discharge),
            (.calibrating, .calibrating(.dischargeLow, paused: nil),
             .calibration(phase: .dischargeLow, startedAt: DemoClock.now, holdUntil: nil)),
            (.hotPaused, .hotChargingStopped, .none),
            (.hotCannotPause, .hotCannotPause, .none),
            (.needsHelper, .holding(at: 81), .none)
        ]
        XCTAssertEqual(expected.count + 2, DemoBatteryScene.allCases.count)
        for (scene, status, activity) in expected {
            let state = await state(scene)
            XCTAssertEqual(state.availability, .on, "\(scene)")
            XCTAssertEqual(state.status, status, "\(scene)")
            XCTAssertEqual(state.activity, activity, "\(scene)")
            XCTAssertNil(state.failure, "\(scene)")
            XCTAssertEqual(state.isAdapterPaused, scene == .discharging || scene == .calibrating, "\(scene)")
            XCTAssertEqual(state.helper, scene == .needsHelper ? .notInstalled : .current, "\(scene)")
        }
    }

    func testTheSampleAgreesWithTheController() async {
        for scene in DemoBatteryScene.allCases where scene != .off && scene != .unsupported {
            let sample = DemoBatteryControl.sample(for: scene, from: DemoTelemetry.snapshot().battery)
            let state = await state(scene)
            XCTAssertEqual(Int(sample.chargePercent), state.percent, "\(scene)")
            XCTAssertEqual(sample.adapterPausedByAtoBar, state.isAdapterPaused, "\(scene)")
        }
    }

    /// The sample carries the limit the app would record, so the menu bar's limit follows the scene. The Apple limit
    /// needs no helper, so the scene without one keeps it.
    func testTheSampleCarriesTheLimitTheControllerRecords() async {
        for scene in DemoBatteryScene.allCases {
            let sample = DemoBatteryControl.sample(for: scene, from: DemoTelemetry.snapshot().battery)
            let state = await state(scene)
            XCTAssertEqual(sample.chargeLimit, state.recordedChargeLimit, "\(scene)")
        }
        let plain = DemoTelemetry.snapshot().battery
        for scene in [DemoBatteryScene.off, .unsupported] {
            XCTAssertNil(DemoBatteryControl.sample(for: scene, from: plain).chargeLimit, "\(scene)")
        }
        XCTAssertEqual(DemoBatteryControl.sample(for: .needsHelper, from: plain).chargeLimit, 80)
        XCTAssertEqual(DemoBatteryControl.sample(for: .holding, from: plain).chargeLimit, 85)
        XCTAssertEqual(DemoBatteryControl.sample(for: .sailing, from: plain).chargeLimit, 80, "the bound it waits at")
        for scene in [DemoBatteryScene.topUp, .calibrating] {
            XCTAssertNil(DemoBatteryControl.sample(for: scene, from: plain).chargeLimit, "\(scene): charging to full")
        }
    }

    /// The demo battery at the same rate, from the scene's percentage to where the scene goes.
    func testTheTimeRemainingFitsThePercentage() {
        let plain = DemoTelemetry.snapshot().battery
        func minutes(_ scene: DemoBatteryScene) -> Int? {
            DemoBatteryControl.sample(for: scene, from: plain).timeRemainingMinutes
        }
        XCTAssertEqual(minutes(.charging), 42)
        XCTAssertEqual(minutes(.hotCannotPause), 47)
        XCTAssertEqual(minutes(.topUp), 21)
        for scene in [DemoBatteryScene.holding, .sailing, .hotPaused, .needsHelper] { XCTAssertNil(minutes(scene), "\(scene)") }
        XCTAssertGreaterThan(minutes(.discharging) ?? 0, minutes(.calibrating) ?? 0)
    }

    func testNothingIsLeftBehind() async throws {
        func markers() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
                .filter { $0.hasPrefix("atobar-demo-battery-") })
        }
        let before = try markers()
        for scene in DemoBatteryScene.allCases { _ = await state(scene) }
        let deadline = Date().addingTimeInterval(5)
        while try !markers().subtracting(before).isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(try markers().subtracting(before), [])
    }

    // MARK: What a scene must not touch

    /// Everything outside this process is reached through a child process (the helper, `pmset`) or PowerUI (the
    /// charge limit macOS offers), so neither may appear while a scene is built.
    func testBuildingASceneStartsNoProcessAndLeavesMacOSAlone() async throws {
        // Another test's child that ends now would be counted here.
        let deadline = Date().addingTimeInterval(5)
        while !Self.children().isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let children = Self.children()
        let ended = Self.endedChildren()
        let hadPowerUI = Self.isPowerUILoaded

        for scene in DemoBatteryScene.allCases {
            let dependencies = DemoBatteryControl.dependencies(for: scene)
            XCTAssertFalse(dependencies.limiter is AppleChargeLimit, "\(scene)")
            XCTAssertFalse(dependencies.session is BatterySessionClient, "\(scene)")
            _ = await dependencies.restoreHardware()
            _ = dependencies.isSleepDisabled()
            _ = await state(scene)
            XCTAssertEqual(Self.children(), children, "\(scene)")
            XCTAssertEqual(Self.endedChildren(), ended, "\(scene)")
            XCTAssertEqual(Self.isPowerUILoaded, hadPowerUI, "\(scene)")
        }

        // The count would notice one, however short.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        XCTAssertNotEqual(Self.endedChildren(), ended)
    }

    /// The running child processes of the tests.
    private static func children() -> Set<pid_t> {
        var pids = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return Set(pids.prefix(max(0, Int(count))).filter { $0 > 0 })
    }

    /// The page faults of all children that have ended. No process runs without any.
    private static func endedChildren() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_CHILDREN, &usage)
        return usage.ru_minflt + usage.ru_majflt
    }

    private static var isPowerUILoaded: Bool {
        dlopen("/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI", RTLD_NOLOAD) != nil
    }
}

/// The battery chart tells the same story as the scene.
@MainActor
final class DemoBatteryHistoryTests: XCTestCase {
    private let now = Int(DemoClock.now.timeIntervalSince1970)

    private func percent(_ scene: DemoBatteryScene) -> Double {
        DemoBatteryControl.sample(for: scene, from: DemoTelemetry.snapshot().battery).chargePercent
    }

    func testEveryRangeEndsAtTheScenesPercentage() async {
        for scene in DemoBatteryScene.allCases {
            let live = DemoTelemetry.liveHistory(battery: scene).batteryPercent
            XCTAssertEqual(live.latest, percent(scene), "\(scene)")
            for range in HistoryRange.liveRanges {
                XCTAssertEqual(live.values(range).last ?? 0, percent(scene), accuracy: 0.5, "\(scene) \(range)")
            }
            for tier in HistoryTier.allCases {
                let rows = await DemoHistoryStore(battery: scene).rows(tier: tier, from: now - 2 * 86_400, through: now)
                XCTAssertEqual(rows.last?.values[.batteryPercent], percent(scene), "\(scene) \(tier)")
                XCTAssertTrue(rows.allSatisfy { (0...100).contains($0.values[.batteryPercent] ?? -1) }, "\(scene) \(tier)")
            }
        }
    }

    /// The last hour goes the way the card says.
    func testTheLastHourFitsTheScene() {
        for scene in DemoBatteryScene.allCases {
            let hour = DemoTelemetry.liveHistory(battery: scene).batteryPercent.values(.hour)
            let recent = Array(hour.suffix(20))
            let change = (recent.last ?? 0) - (recent.first ?? 0)
            switch scene {
            case .off, .unsupported, .charging, .topUp, .hotCannotPause:
                XCTAssertGreaterThan(change, 4, "\(scene)")
            case .discharging, .calibrating, .sailing:
                XCTAssertLessThan(change, 0, "\(scene)")
            case .holding, .needsHelper:
                XCTAssertEqual(change, 0, accuracy: 0.01, "\(scene)")
            case .hotPaused:
                XCTAssertGreaterThan(change, 0, "it charged until it was hot")
                XCTAssertEqual(hour.suffix(5).min(), hour.last, "\(scene)")
            }
        }
    }

    /// The limit line exists only where the scene holds a ceiling below 100, which the controller records for every
    /// other scene: not while a Top Up or a calibration charges to full, and Sailing waits at the lowest limit.
    func testTheChargeLimitFollowsTheScene() async {
        for scene in DemoBatteryScene.allCases {
            let expected: Double? = [.off, .unsupported, .topUp, .calibrating].contains(scene) ? nil : scene == .holding ? 85 : 80
            XCTAssertEqual(DemoBatteryControl.sample(for: scene, from: DemoTelemetry.snapshot().battery).chargeLimit.map(Double.init), expected, "\(scene)")
            let live = DemoTelemetry.liveHistory(battery: scene).chargeLimit
            XCTAssertEqual(live.latest, expected, "\(scene)")
            XCTAssertEqual(live.values(.hour).isEmpty, expected == nil, "\(scene)")
            let rows = await DemoHistoryStore(battery: scene).rows(tier: .minute, from: now - 86_400, through: now)
            XCTAssertFalse(rows.isEmpty)
            XCTAssertEqual(rows.last?.values[.chargeLimit], expected, "\(scene)")
            XCTAssertNil(rows.first?.values[.chargeLimit], "the day before is nobody's scene")
        }
        XCTAssertNil(DemoTelemetry.liveHistory().chargeLimit.latest)
        let plain = await DemoHistoryStore().rows(tier: .minute, from: now - 86_400, through: now)
        XCTAssertTrue(plain.allSatisfy { $0.values[.chargeLimit] == nil })
    }

    func testOnlyTheBatteryIsDifferent() async {
        let plain = DemoTelemetry.liveHistory()
        let holding = DemoTelemetry.liveHistory(battery: .charging)
        XCTAssertEqual(plain.systemPower.values(.hour), holding.systemPower.values(.hour))
        XCTAssertEqual(plain.batteryPercent.latest, DemoTelemetry.snapshot().battery.chargePercent)

        let rows = await DemoHistoryStore().rows(tier: .minute, from: now - 86_400, through: now)
        let changed = await DemoHistoryStore(battery: .charging).rows(tier: .minute, from: now - 86_400, through: now)
        XCTAssertEqual(rows.map { $0.values[.systemPower] }, changed.map { $0.values[.systemPower] })
        XCTAssertEqual(rows.first, changed.first, "the day before is nobody's scene")
        XCTAssertNotEqual(rows.last, changed.last)
    }
}
