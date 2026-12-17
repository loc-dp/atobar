@testable import AtoCore
@testable import RulesKit
import SettingsKit
import SMCKit
import XCTest

/// The same walk on every run.
private struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
    mutating func rolls(_ chance: Double) -> Bool { Double.random(in: 0..<1, using: &self) < chance }
    mutating func pick<T>(_ items: [T]) -> T { items.randomElement(using: &self)! }
}

/// A Mac with a battery, a cable, a lid, an SMC and a charge limit. It checks at every change that the marker
/// file covers what is not normal.
private final class SimulatedMac: BatterySessionHardware, @unchecked Sendable {
    private struct Fault: Error {}
    enum Kind: CaseIterable { case apple, inhibit, cap }

    let lock = NSRecursiveLock()
    let store: BatteryMarkerStore
    /// Where the marker lives, when the walk locks it now and then.
    var markerFolder: URL?
    let kind: Kind
    var awake: TimeInterval = 0
    var percent = 70.0
    var isCableIn = true
    var isLidShut = false
    var temperature: Double? = 30
    var limit = 100
    /// The limits that may be in force without a marker: the user's, now and a moment ago.
    var ownLimits: Set<Int> = []
    var isCut = false
    /// Something other than AtoBar has turned the adapter on, and so many readings of the key have said so.
    var readingsSinceClear: Int?
    /// The one session that holds the helper, as its lock file allows no other.
    weak var holder: SimulatedApp?
    var isInhibited = false
    var cap = 100
    var isHeldAt80 = false
    /// The next launch releases the hold without a marker.
    var isHoldChosen = false
    /// Set in System Settings, and not touched by AtoBar since.
    var foreignLimit: Int?
    var led = MagSafeLED.system
    var isSleepOff = false
    /// The user turned sleep off, not AtoBar.
    var isSleepOffByUser = false
    /// The share of writes and restores that fail.
    var faults = 0.0
    /// How often the helper is killed during a call. Everything else may work well at the same time.
    var deaths = 0.0
    var dice: Dice
    var complaints: [String] = []
    var cuts = 0

    init(store: BatteryMarkerStore, kind: Kind, seed: UInt64) {
        self.store = store
        self.kind = kind
        dice = Dice(state: seed ^ 0xABCD)
    }

    func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var isMarkerFolderLocked: Bool {
        markerFolder.map { !FileManager.default.isWritableFile(atPath: $0.path) } ?? false
    }

    /// A hold nobody recorded because the marker's folder cannot be written. The recovery that would end it has
    /// no record to go by, so the card has to say so.
    var isHoldUnmarkedInLockedFolder: Bool {
        isHeldAt80 && !isHoldChosen && isMarkerFolderLocked && !(store.load() ?? BatteryMarker()).sessionOpen
    }

    /// What is not normal has to be in the file, before it happens and as long as it lasts.
    func verify(_ place: String) {
        let marker = store.load() ?? BatteryMarker()
        if isCut || isInhibited || cap != 100 || led != .system, !marker.sessionOpen {
            complaints.append("\(place): session not marked")
        }
        // The option is the user's, so the app can mark its change only afterwards, and only in a folder it can write.
        // Until then, `isHoldUnmarkedInLockedFolder` says what the card has to show.
        if isHeldAt80, !isHoldChosen, !marker.sessionOpen, !isMarkerFolderLocked { complaints.append("\(place): hold not marked") }
        if isSleepOff, !isSleepOffByUser, !marker.sleepDisabledByUs { complaints.append("\(place): sleep not marked") }
        if !ownLimits.contains(limit), marker.limitToRestore == nil, marker.originalLimit != nil {
            complaints.append("\(place): limit \(limit) not marked")
        }
    }

    /// A failed write may have worked all the same.
    private func write(_ name: String, _ change: () -> Void) throws {
        let fails = dice.rolls(faults)
        if !fails || dice.rolls(0.5) { change() }
        verify(name)
        if fails { throw Fault() }
    }

    func setAdapterCut(_ cut: Bool) throws {
        if cut { cuts += 1 }
        try write("cut \(cut)") {
            isCut = cut
            readingsSinceClear = nil
        }
    }

    /// Another copy of AtoBar, `battery-restore` in Terminal, or the firmware.
    func clearCut() {
        isCut = false
        readingsSinceClear = 0
    }
    func setChargeInhibited(_ on: Bool) throws {
        guard kind == .inhibit else { throw SMCBatteryError.unsupported }
        try write("inhibit \(on)") { isInhibited = on }
    }
    func setChargeCap(_ percent: Int) throws {
        guard kind == .cap else { throw SMCBatteryError.unsupported }
        try write("cap \(percent)") { cap = percent }
    }
    func setHardware80(_ on: Bool) throws {
        guard kind == .inhibit else { throw SMCBatteryError.unsupported }
        try write("hold \(on)") { isHeldAt80 = on }
    }
    func setLED(_ led: MagSafeLED) throws { try write("led \(led)") { self.led = led } }
    func setSleepDisabled(_ on: Bool) throws { try write("sleep off \(on)") { isSleepOff = on } }
    var isSleepDisabled: Bool? { isSleepOff }
    var batteryPercent: Int? { dice.rolls(faults / 4) ? nil : Int(percent) }
    var isLidClosed: Bool { isLidShut }

    func setLimit(_ percent: Int) throws {
        try write("limit \(percent)") {
            limit = percent
            foreignLimit = nil
        }
    }

    func restoreAll() -> Bool {
        var works = true
        var steps: [() throws -> Void] = [{ try self.setAdapterCut(false) }, { try self.setLED(.system) }]
        if kind == .inhibit { steps += [{ try self.setChargeInhibited(false) }, { try self.setHardware80(false) }] }
        if kind == .cap { steps.append { try self.setChargeCap(100) } }
        for step in steps where (try? step()) == nil { works = false }
        return works
    }

    func pass(_ seconds: TimeInterval, charging: Bool) {
        awake += seconds
        let isDraining = isCut || !isCableIn
        percent = min(max(percent + (isDraining ? -1 : charging ? 1 : 0) * seconds / 10, 5), 100)
    }

    func reading(charging: Bool) -> BatteryReading {
        let isKeyReadable = !dice.rolls(faults / 4)
        if isKeyReadable { readingsSinceClear = readingsSinceClear.map { $0 + 1 } }
        return BatteryReading(
            percent: dice.rolls(faults / 4) ? nil : Int(percent),
            isCharging: charging && isCableIn && !isCut,
            isFullyCharged: percent >= 100,
            externalConnected: isCableIn && !isCut,
            cableConnected: isCableIn,
            temperatureCelsius: temperature,
            isLidClosed: isLidShut,
            isAdapterCut: isKeyReadable ? isCut : nil
        )
    }
}

/// One run of the app as the Mac sees it: the limit, and a session with the helper's own rules. Once the app
/// is gone, nothing it still tries has any effect.
private final class SimulatedApp: ChargeLimiting, BatterySessionControlling, @unchecked Sendable {
    let mac: SimulatedMac
    let events: AsyncStream<BatterySessionReport>
    private let queue: EventQueue
    private var helper: BatterySession?
    private var number = 0
    private var said: [String] = []
    private var isUnrestored = false
    private var isQuitting = false
    private var isGone = false
    private var renewed: TimeInterval = 0
    /// News of a death that takes its time.
    private var late: [BatterySessionReport] = []
    private(set) var ends = 0

    init(_ mac: SimulatedMac) {
        self.mac = mac
        let queue = EventQueue()
        self.queue = queue
        events = AsyncStream { await queue.next() }
    }

    /// Every event has arrived, and the controller waits for the next.
    var areEventsRead: Bool { queue.isRead }
    var hasSession: Bool { mac.sync { helper != nil } }

    // MARK: Limit

    func availableLimits() async -> [Int] { [80, 85, 90, 95, 100] }
    func currentLimit() async throws -> Int {
        try mac.sync {
            if mac.dice.rolls(mac.deaths) { die() }
            if mac.dice.rolls(mac.faults / 2) { throw ChargeLimitError.unavailable }
            return mac.limit
        }
    }
    func setLimit(_ percent: Int) async throws {
        await Task.yield()
        try mac.sync {
            if isGone { throw ChargeLimitError.unavailable }
            // Sleep and quit write the limit with the main thread blocked.
            if mac.dice.rolls(mac.deaths) { die() }
            try mac.setLimit(percent)
        }
    }

    // MARK: Session

    func open() async throws -> BatterySessionID {
        await Task.yield()
        return try mac.sync {
            if isGone || isQuitting { throw BatterySessionError.ended }
            if helper == nil {
                if let holder = mac.holder, holder !== self, holder.hasSession { throw BatterySessionError.busy }
                mac.holder = self
                if mac.dice.rolls(mac.faults) { throw mac.dice.rolls(0.5) ? BatterySessionError.busy : .startFailed("no") }
                helper = BatterySession(
                    hardware: mac, awakeSeconds: { [mac] in mac.awake }, pause: {}, emit: { [weak self] in self?.said.append($0) }
                )
                isUnrestored = true
                number += 1
                renewed = mac.awake
            }
            return BatterySessionID(number)
        }
    }

    func send(_ command: BatteryCommand, in session: BatterySessionID) async throws {
        await Task.yield()
        try mac.sync {
            guard !isGone, !isQuitting, helper != nil, session == BatterySessionID(number) else {
                throw BatterySessionError.ended
            }
            renewed = mac.awake
            if mac.dice.rolls(mac.deaths) {
                // In the middle of the command, before or after the write.
                if mac.dice.rolls(0.5) { talk(command.line) }
                die()
                throw BatterySessionError.ended
            }
            let reply = talk(command.line)
            if mac.dice.rolls(mac.faults / 2) {
                // Carried out, but the answer never came.
                end()
                throw BatterySessionError.timedOut
            }
            guard reply != "ok" else { return }
            throw BatterySessionError.refused(BatteryRefusal(String(reply.dropFirst("error ".count))))
        }
    }

    /// The answer, after passing on what the helper said on its own.
    @discardableResult
    private func talk(_ line: String) -> String {
        helper?.receive(Array("\(line)\n".utf8))
        return report() ?? "ok"
    }

    private func tell(_ event: BatterySessionEvent) {
        queue.yield(BatterySessionReport(session: BatterySessionID(number), event: event))
    }

    private func report() -> String? {
        var reply: String?
        for line in said {
            switch line {
            case "event floor": tell(.floor)
            case "event lid": tell(.lid)
            case "event sleep": tell(.sleep)
            default: reply = line
            }
        }
        said = []
        return reply
    }

    private func close() -> Bool {
        if let helper {
            if helper.end() { isUnrestored = false }
            self.helper = nil
        }
        return !isUnrestored
    }

    func stop() async -> Bool { mac.sync { isGone ? false : close() } }

    func stopForQuit() -> Bool {
        mac.sync {
            isQuitting = true
            return close()
        }
    }

    func keepAlive() { mac.sync { renewed = mac.awake } }

    /// The helper ends on its own. `killed` gives it no chance to put anything back.
    func end(killed: Bool = false) {
        mac.sync {
            guard helper != nil else { return }
            ends += 1
            if killed { helper = nil } else { _ = close() }
            tell(.ended)
        }
    }

    /// Killed, and nobody may hear of it for a while.
    private func die() {
        guard helper != nil else { return }
        ends += 1
        helper = nil
        let news = BatterySessionReport(session: BatterySessionID(number), event: .ended)
        if mac.dice.rolls(0.5) { queue.yield(news) } else { late.append(news) }
    }

    /// The helper reaches the floor and is killed right after.
    func stopAtFloorAndDie() {
        mac.sync {
            guard helper != nil else { return }
            tell(.floor)
            end(killed: true)
        }
    }

    func restore() -> Bool { mac.sync { isGone ? false : mac.restoreAll() } }

    /// What the helper does every 5 s, and the client's ping while somebody renews the session.
    func tick() {
        mac.sync {
            late.forEach { queue.yield($0) }
            late = []
            guard let helper else { return }
            if mac.awake - renewed <= 25 { talk("ping") }
            let goesOn = helper.tick()
            _ = report()
            if !goesOn { end() }
        }
    }

    func willSleep() { mac.sync { helper?.willSleep(); _ = report() } }
    func didWake() { mac.sync { helper?.didWake() } }

    /// The app is gone, so the helper's input closes.
    func vanish() {
        mac.sync {
            isGone = true
            _ = close()
        }
    }
}

/// Like the client's stream, but it can tell when everything in it has been dealt with.
private final class EventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [BatterySessionReport] = []
    private var reader: CheckedContinuation<BatterySessionReport?, Never>?

    var isRead: Bool { lock.withLock { reader != nil && waiting.isEmpty } }

    func yield(_ event: BatterySessionReport) {
        let reader = lock.withLock {
            let reader = self.reader
            if reader == nil { waiting.append(event) }
            self.reader = nil
            return reader
        }
        reader?.resume(returning: event)
    }

    func next() async -> BatterySessionReport? {
        await withCheckedContinuation { continuation in
            let event: BatterySessionReport? = lock.withLock {
                if waiting.isEmpty {
                    reader = continuation
                    return nil
                }
                return waiting.removeFirst()
            }
            if let event { continuation.resume(returning: event) }
        }
    }
}

private final class Shared: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (now: Date, helper: HelperState, charging: Bool)
    init(_ now: Date) { stored = (now, .current, true) }
    var value: (now: Date, helper: HelperState, charging: Bool) {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Runs the controller against a whole Mac and lets everything go wrong.
@MainActor
final class BatteryControllerSimulationTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("battery-simulation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private struct Tally {
        var cuts = 0, ends = 0, sleeps = 0, quits = 0, crashes = 0, offs = 0, adoptions = 0, temporary = 0, clears = 0
    }

    private var tally = Tally()
    private var isPauseAnnounced = false

    func testWhateverHappensIsUndone() async throws {
        // More of them when something at the heart of it has changed.
        let seeds = ProcessInfo.processInfo.environment["ATOBAR_SIMULATION_SEEDS"].flatMap(UInt64.init) ?? 36
        for seed in 1...seeds { try await walk(seed) }
        // The walk went where the dangers are.
        XCTAssertGreaterThan(tally.cuts, 200)
        XCTAssertGreaterThan(tally.temporary, 200)
        for count in [tally.ends, tally.sleeps, tally.quits, tally.crashes, tally.offs, tally.clears] { XCTAssertGreaterThan(count, 30) }
        XCTAssertGreaterThan(tally.adoptions, 5)
    }

    /// A build from source beside the installed app, with the same settings and the same marker file. The second one
    /// ends the cut it finds, and the first one must not take that as a reason to cut again.
    func testTwoCopiesDoNotFight() async throws {
        for (isAutomatic, clears) in [(true, false), (false, false), (true, true)] {
            let store = BatteryMarkerStore(url: folder.appendingPathComponent("two-\(isAutomatic)-\(clears).json"))
            let mac = SimulatedMac(store: store, kind: .apple, seed: 1)
            mac.percent = 99
            let shared = Shared(Date(timeIntervalSince1970: 1_800_000_000))
            shared.value.charging = false
            var notices = [0, 0]
            func launch(_ index: Int) -> (SimulatedApp, BatteryController) {
                let settings = SettingsStore(
                    fileURL: folder.appendingPathComponent("two-\(index).json"), saveDelay: 3_600
                )
                settings.settings.battery.enabled = true
                settings.settings.battery.automaticDischarge = isAutomatic
                let app = SimulatedApp(mac)
                let controller = BatteryController(
                    dependencies: BatteryControlDependencies(
                        read: { mac.sync { mac.reading(charging: false) } },
                        capabilities: {
                            BatteryCapabilities.resolve(
                                hasBattery: true, appleLimits: [80, 85, 90, 95, 100],
                                hardware: BatteryHardware(canDischarge: true)
                            )
                        },
                        helperState: { .current },
                        limiter: app, session: app, restoreHardware: { app.restore() }, isSleepDisabled: { false },
                        marker: store, now: { shared.value.now }
                    ),
                    settingsStore: settings, timing: .init(checksByItself: false)
                )
                controller.onNotice = { if $0 == .cutEndedElsewhere { notices[index] += 1 } }
                return (app, controller)
            }
            func pass(_ copies: [(SimulatedApp, BatteryController)]) async {
                for _ in 0..<2 {
                    mac.sync { mac.pass(5, charging: false) }
                    copies.forEach { $0.0.tick() }
                }
                // The walk drains quickly. Here only the order of events matters.
                mac.sync { mac.percent = 95 }
                shared.value.now += 10
                for copy in copies { await copy.1.check() }
            }

            let first = launch(0)
            await pass([first])
            if !isAutomatic { first.1.startDischarge() }
            for _ in 0..<3 { await pass([first]) }
            XCTAssertTrue(first.1.state.isAdapterPaused)
            let before = mac.sync { mac.cuts }
            let second = launch(1)
            for _ in 0..<60 { await pass([first, second]) }
            XCTAssertEqual(notices, [1, 0])
            XCTAssertFalse(first.1.state.isAdapterPaused)
            // The second may begin a cut of its own, once.
            XCTAssertLessThanOrEqual(mac.sync { mac.cuts } - before, isAutomatic ? 1 : 0)
            XCTAssertEqual(second.1.state.isAdapterPaused, mac.sync { mac.isCut })
            if clears {
                // The first one wakes, ends what it does not know, and both are quiet from then on.
                first.1.willSleep()
                first.1.didWake()
                for _ in 0..<60 { await pass([first, second]) }
                XCTAssertEqual(notices, [1, 1])
                XCTAssertFalse(mac.sync { mac.isCut })
                XCTAssertLessThanOrEqual(mac.sync { mac.cuts } - before, 1)
            }
            first.1.stopForQuit()
            second.1.stopForQuit()
            XCTAssertFalse(mac.sync { mac.isCut })
        }
    }

    /// Nobody can write there until it is unlocked.
    private func lock(_ folder: URL, _ isLocked: Bool) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: folder.path)
    }

    private func walk(_ seed: UInt64) async throws {
        let markerFolder = folder.appendingPathComponent("\(seed)")
        let store = BatteryMarkerStore(url: markerFolder.appendingPathComponent("marker.json"))
        let settings = SettingsStore(fileURL: folder.appendingPathComponent("config-\(seed).json"), saveDelay: 3_600)
        let kind: SimulatedMac.Kind = seed % 6 == 0 ? .inhibit : seed % 6 == 3 ? .cap : .apple
        let mac = SimulatedMac(store: store, kind: kind, seed: seed)
        mac.markerFolder = markerFolder
        defer { try? lock(markerFolder, false) }
        let shared = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        var dice = Dice(state: seed)
        let isDirect = kind != .apple
        let capabilities = BatteryCapabilities.resolve(
            hasBattery: true,
            appleLimits: [80, 85, 90, 95, 100],
            hardware: BatteryHardware(
                canDischarge: true, canInhibitCharge: kind == .inhibit, canCapCharge: kind == .cap,
                hasHardware80: kind == .inhibit, hasLED: true
            )
        )
        settings.settings.battery.allowLidClosed = seed % 2 == 0

        func launch() async -> (SimulatedApp, BatteryController) {
            let app = SimulatedApp(mac)
            let recovery = SimulatedApp(mac)
            _ = await BatteryRecovery.run(
                store: store, helper: shared.value.helper, limiter: recovery, session: recovery,
                restoreHardware: { recovery.restore() }
            )
            let controller = BatteryController(
                dependencies: BatteryControlDependencies(
                    read: { mac.sync { mac.reading(charging: shared.value.charging) } },
                    capabilities: { capabilities },
                    helperState: { shared.value.helper },
                    limiter: app,
                    session: app,
                    restoreHardware: { app.restore() },
                    isSleepDisabled: { mac.sync { mac.isSleepOff } },
                    marker: store,
                    now: { shared.value.now }
                ),
                settingsStore: settings,
                timing: .init(checksByItself: false)
            )
            isPauseAnnounced = false
            controller.onAdapterPause = { [weak self] in self?.isPauseAnnounced = $0 }
            return (app, controller)
        }

        var (app, controller) = await launch()
        /// The app is on its way out and reads no more events.
        var isLeaving = false
        /// What must be in force once control is off: the limit found, or the one adopted since.
        var expected: Int?

        func noteHold() {
            let battery = settings.settings.battery
            mac.sync { mac.isHoldChosen = battery.enabled && battery.hold80AfterQuit }
        }
        func noteLimits() {
            noteHold()
            let own = capabilities.nearestLimit(to: settings.settings.battery.limit)!
            mac.sync {
                // A change is applied with the next check, so the one before is still all right.
                mac.ownLimits = mac.ownLimits.filter { $0 == mac.limit }.union([own])
                if let expected { mac.ownLimits.insert(expected) }
            }
        }
        func pass(_ seconds: TimeInterval) {
            for _ in 0..<Int(seconds / 5) {
                mac.sync { mac.pass(5, charging: shared.value.charging) }
                app.tick()
            }
            shared.value.now += seconds
        }
        func check() async {
            let before = settings.settings.battery.limit
            if settings.settings.battery.enabled, store.load()?.originalLimit == nil, expected == nil {
                expected = store.load()?.limitToRestore ?? mac.sync { mac.limit }
                noteLimits()
            }
            await controller.check()
            while !isLeaving, !app.areEventsRead { await Task.yield() }
            // The events go on to the main actor from there.
            await withCheckedContinuation { read in DispatchQueue.main.async { read.resume() } }
            if settings.settings.battery.limit != before {
                tally.adoptions += 1
                expected = settings.settings.battery.limit
                noteLimits()
            }
        }
        /// Nothing goes wrong any more, and there is time for what is tried again only now and then.
        func calmDown() async {
            mac.sync { (mac.faults, mac.deaths) = (0, 0) }
            try? lock(markerFolder, false)
            shared.value.helper = .current
            controller.helperChanged()
            for _ in 0..<3 {
                await check()
                pass(10)
            }
        }
        func assertNormal(_ place: String, isSleepLeft: Bool = false) {
            mac.sync {
                XCTAssertFalse(mac.isCut, place)
                XCTAssertFalse(mac.isInhibited, place)
                XCTAssertEqual(mac.cap, 100, place)
                if !mac.isHoldChosen { XCTAssertFalse(mac.isHeldAt80, place) }
                XCTAssertEqual(mac.led, .system, place)
                if !isSleepLeft { XCTAssertEqual(mac.isSleepOff, mac.isSleepOffByUser, place) }
            }
        }

        for step in 0..<220 {
            let place = "seed \(seed), step \(step)"
            pass(dice.pick([5, 10, 10, 10, 20]))

            // The world.
            mac.sync {
                if dice.rolls(mac.isCableIn ? 0.03 : 0.4) { mac.isCableIn.toggle() }
                if dice.rolls(mac.isLidShut ? 0.3 : 0.03) { mac.isLidShut.toggle() }
                if dice.rolls(0.1) { mac.temperature = dice.rolls(0.2) ? 41 : dice.rolls(0.05) ? nil : 30 }
                if dice.rolls(0.05) { mac.faults = dice.pick([0, 0, 0.05, 0.3]) }
                if dice.rolls(0.05) { mac.deaths = dice.pick([0, 0, 0.03, 0.15]) }
                let marker = store.load() ?? BatteryMarker()
                if dice.rolls(0.02), !isDirect {
                    mac.limit = dice.pick([80, 85, 90, 95, 100])
                    mac.ownLimits.insert(mac.limit)
                    mac.foreignLimit = mac.limit
                }
                if dice.rolls(0.02), !app.hasSession, !marker.sleepDisabledByUs {
                    mac.isSleepOffByUser.toggle()
                    mac.isSleepOff = mac.isSleepOffByUser
                }
            }
            try lock(markerFolder, mac.sync { mac.faults > 0 } && dice.rolls(0.2))
            if dice.rolls(0.1) { shared.value.charging.toggle() }
            if dice.rolls(0.03) {
                shared.value.helper = dice.pick([.current, .current, .outdated])
                controller.helperChanged()
            }
            if dice.rolls(0.04) { app.end(killed: dice.rolls(0.4)) }
            if dice.rolls(0.06), mac.sync({ mac.isCut }) {
                mac.sync { mac.clearCut() }
                tally.clears += 1
            }

            // The user.
            let isEnabled = settings.settings.battery.enabled
            if !isEnabled, dice.rolls(0.5) {
                if store.load()?.originalLimit == nil { expected = store.load()?.limitToRestore ?? mac.sync { mac.limit } }
                noteLimits()
                controller.setEnabled(true)
            }
            if dice.rolls(0.12) {
                dice.pick([controller.startTopUp, controller.startDischarge, controller.startCalibration, controller.stopActivity])()
            }
            if dice.rolls(0.05) { controller.setLimit(dice.pick([80, 85, 90, 95, 100, isDirect ? 60 : 80])) }
            if dice.rolls(0.04) { controller.setLED(dice.pick([.system, .green, .amber])) }
            if dice.rolls(0.04) { settings.settings.battery.sailing.toggle() }
            if dice.rolls(0.04) { settings.settings.battery.automaticDischarge.toggle() }
            if dice.rolls(0.04) { settings.settings.battery.disconnectWhenHot.toggle() }
            if dice.rolls(0.04) { settings.settings.battery.hold80AfterQuit.toggle() }
            noteLimits()

            let fate = Double.random(in: 0..<1, using: &dice)
            if fate < 0.04 {
                // Asleep, perhaps in the middle of a check.
                let running = Task { await check() }
                for _ in 0..<Int.random(in: 0...12, using: &dice) { await Task.yield() }
                // The main actor hears of this only after the Mac has slept.
                if dice.rolls(0.2) { app.stopAtFloorAndDie() }
                let canRestore = controller.helper == .current
                controller.willSleep()
                app.willSleep()
                await running.value
                tally.sleeps += 1
                mac.sync {
                    mac.verify("\(place), asleep")
                    guard mac.faults == 0 else { return }
                    if canRestore { XCTAssertFalse(mac.isCut, place) }
                    let own = capabilities.nearestLimit(to: settings.settings.battery.limit)!
                    guard settings.settings.battery.enabled else { return }
                    switch kind {
                    case .apple:
                        if mac.limit != mac.foreignLimit { XCTAssertEqual(mac.limit, own, place) }
                        XCTAssertNil(store.load()?.limitToRestore, place)
                    case .inhibit where own < 100 && app.hasSession:
                        XCTAssertTrue(mac.isInhibited || (mac.isHeldAt80 && own >= 80), place)
                    case .cap where own < 100 && app.hasSession:
                        XCTAssertEqual(mac.cap, own, place)
                    case .inhibit, .cap:
                        break
                    }
                }
                shared.value.now += 3_600
                app.didWake()
                controller.didWake()
                await check()
            } else if fate < 0.08 {
                // Gone, politely or not, and perhaps in the middle of a check.
                let isCrash = fate < 0.06
                let isCalm = dice.rolls(0.5)
                if isCalm {
                    let deaths = mac.sync { mac.deaths }
                    await calmDown()
                    // Quitting has to cope with a helper that dies now. After a crash the next launch does.
                    if !isCrash { mac.sync { mac.deaths = deaths } }
                }
                let running = Task { await check() }
                for _ in 0..<Int.random(in: 0...12, using: &dice) { await Task.yield() }
                isLeaving = true
                var left: BatteryMarker?
                var saved: (BatteryPreferences, Int?)?
                if isCrash {
                    app.vanish()
                    left = store.load()
                    saved = (settings.settings.battery, expected)
                    tally.crashes += 1
                } else {
                    if controller.needsTimeToQuit { await controller.prepareForQuit() }
                    controller.stopForQuit()
                    app.vanish()
                    left = store.load()
                    tally.quits += 1
                }
                await running.value
                try lock(markerFolder, false)
                try store.save(left ?? BatteryMarker())
                // What the dead one still decided never happened.
                if let saved {
                    (settings.settings.battery, expected) = saved
                    noteLimits()
                }
                // Recovery puts back the limit the marker knows, which the user may have changed just before.
                if let limit = left?.limitToRestore { mac.sync { _ = mac.ownLimits.insert(limit) } }
                noteHold()
                mac.sync { mac.verify("\(place), gone") }
                if isCalm {
                    // Only a session can turn sleep on again, and that one can die too.
                    let isSleepLeft = left?.sleepDisabledByUs == true && mac.sync { mac.deaths > 0 }
                    assertNormal("\(place), gone", isSleepLeft: isSleepLeft)
                    if !isCrash {
                        if !isSleepLeft {
                            XCTAssertEqual(left, left?.originalLimit.map { BatteryMarker(originalLimit: $0) }, place)
                        }
                        if !isDirect, settings.settings.battery.enabled {
                            let own = capabilities.nearestLimit(to: settings.settings.battery.limit)
                            mac.sync { if mac.limit != mac.foreignLimit { XCTAssertEqual(mac.limit, own, place) } }
                        }
                    }
                }
                // A limit adopted before is no longer known, so what is found now counts.
                if left?.originalLimit == nil { expected = nil }
                tally.ends += app.ends
                (app, controller) = await launch()
                isLeaving = false
                // Before the first check has looked at anything.
                if dice.rolls(0.1) { controller.setEnabled(false) }
                await check()
            } else if fate < 0.11, settings.settings.battery.enabled {
                // Off, in the card or through "Restore Defaults". Without an original, what is there now stays.
                if store.load()?.originalLimit == nil { expected = mac.sync { mac.limit } }
                if dice.rolls(0.5) {
                    controller.setEnabled(false)
                } else {
                    settings.settings.battery = BatteryPreferences()
                    settings.settings.battery.allowLidClosed = seed % 2 == 0
                }
                await check()
                mac.sync { mac.verify("\(place), off") }
                await calmDown()
                tally.offs += 1
                assertNormal("\(place), off")
                XCTAssertNil(store.load(), place)
                XCTAssertEqual(controller.state.availability, .off, place)
                XCTAssertNil(controller.state.failure, place)
                XCTAssertFalse(app.hasSession, place)
                if !isDirect { XCTAssertEqual(mac.sync { mac.limit }, expected, place) }
                expected = nil
            } else {
                await check()
            }

            if store.load()?.limitToRestore != nil { tally.temporary += 1 }
            mac.sync {
                mac.verify(place)
                // Two readings in a row show that something else ended the cut.
                if let readings = mac.readingsSinceClear, readings >= 2 {
                    if mac.faults == 0 { XCTAssertFalse(controller.state.isAdapterPaused, place) }
                    mac.readingsSinceClear = nil
                }
                // A hold that could not be written down is not hidden from the user.
                if mac.isHoldUnmarkedInLockedFolder {
                    XCTAssertEqual(controller.state.failure, .recoveryIncomplete, place)
                }
                // What the card says about the adapter is what the Mac does.
                if mac.faults == 0, mac.readingsSinceClear == nil, controller.state.failure == nil {
                    XCTAssertEqual(controller.state.isAdapterPaused, mac.isCut, place)
                    XCTAssertEqual(isPauseAnnounced, mac.isCut && controller.memory.isPluggedIn, place)
                    if shared.value.helper == .current { XCTAssertFalse(mac.isHeldAt80, place) }
                }
            }
            let complaints = mac.sync { mac.complaints }
            if !complaints.isEmpty {
                XCTFail("\(place): \(complaints.prefix(3))")
                return
            }
        }
        tally.cuts += mac.sync { mac.cuts }
        tally.ends += app.ends
        controller.stopForQuit()
    }
}
