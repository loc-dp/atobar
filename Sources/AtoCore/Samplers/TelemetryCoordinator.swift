import Combine
import Foundation
import SettingsKit

/// Which consecutive IOReport ticks call `sample()`. The first call only primes the counters, so
/// the tick after it reads as well; after that every second tick (about 3 to 4 ms a sample is over
/// the per-tick budget) and the ticks between carry the last reading.
enum IOReportCadence {
    static func samples(onTick tick: Int) -> Bool {
        tick <= 1 || tick % 2 == 0
    }
}

private final class SamplerRunner: @unchecked Sendable {
    let cpu = CPUSampler()
    let gpu = GPUSampler()
    let memory = MemorySampler()
    let disk = DiskSampler()
    let network = NetworkSampler()
    let sensors = SensorsClient()
    let battery = BatterySampler()
    /// Replaces the battery sampler; tests only.
    let batteryReader: ((_ detailed: Bool) -> BatterySample)?
    let processNetwork = ProcessNetworkMonitor()
    let processes = ProcessSampler()
    let smart: SMARTMonitor
    let ioReport: IOReportSampling
    let ports: ListeningPortsScanning
    let projects: ProjectScanning
    let docker: DockerClient
    /// Consecutive ticks that needed IOReport; see `IOReportCadence`. Sampler queue only.
    private var ioReportTicks = 0
    private var ioReportReading: IOReportReading?

    init(
        smart: SMARTMonitor,
        ioReport: IOReportSampling,
        ports: ListeningPortsScanning,
        projects: ProjectScanning,
        docker: DockerClient,
        batteryReader: ((_ detailed: Bool) -> BatterySample)? = nil
    ) {
        self.batteryReader = batteryReader
        self.smart = smart
        self.ioReport = ioReport
        self.ports = ports
        self.projects = projects
        self.docker = docker
    }

    /// The reading to show on this tick, or nil. Sampler queue only.
    private func ioReportForTick(_ plan: CollectPlan) -> IOReportReading? {
        guard plan.ioReport else {
            ioReport.reset()
            ioReportReading = nil
            ioReportTicks = 0
            return nil
        }
        if IOReportCadence.samples(onTick: ioReportTicks), let reading = ioReport.sample() {
            ioReportReading = reading
        }
        ioReportTicks += 1
        return ioReportReading
    }

    /// Runs the samplers `plan` names. With `previous` (reduced mode) the modules not in the
    /// plan keep the previous values; without it unsampled modules are empty. Either way
    /// `freshModules` says which modules were sampled, so a rule on an unsampled module is
    /// skipped instead of reading a default 0. Runs on the sampler queue only.
    func collect(
        plan: CollectPlan,
        previous: TelemetrySnapshot?,
        pingHost: String,
        fetchPublicIP: Bool,
        fanControlAvailable: Bool,
        fanControlError: String?,
        processSearchQuery: String,
        portsView: PortsView = .ports
    ) -> TelemetrySnapshot {
        var next = previous ?? TelemetrySnapshot()
        next.timestamp = Date()
        next.freshModules = plan.modules

        // Also when the network module is not sampled: the path monitor reads it.
        network.noteProbes(plan.networkProbes)
        network.noteFetchPublicIP(fetchPublicIP)

        // One pass serves the CPU, memory and disk lists and the network names.
        let pass = plan.processes ? processes.sample(searchQuery: processSearchQuery) : nil
        // nil on every path without a pass or a query, so a stale match list never survives
        // from `previous`.
        next.processSearch = pass?.search
        let ioReading = ioReportForTick(plan)

        if plan.modules.contains(.cpu) {
            next.cpu = cpu.sample()
            if let pass { next.cpu.topProcesses = pass.topCPU }
            next.cpu.eClusterMHz = ioReading?.eClusterMHz
            next.cpu.pClusterMHz = ioReading?.pClusterMHz
        }
        if plan.modules.contains(.gpu) {
            next.gpu = gpu.sample()
            next.gpu.frequencyMHz = ioReading?.gpuMHz
        }
        // The Power card shows both, so Power is enough without the GPU module. Together, so that its rows
        // are equally fresh: a tick that samples neither carries both from `previous`.
        if plan.modules.contains(.gpu) || plan.modules.contains(.power) {
            next.gpu.powerWatts = ioReading?.gpuWatts
            next.energy = ioReading?.energy ?? EnergyRails()
        }
        if plan.modules.contains(.memory) {
            next.memory = memory.sample()
            if let pass { next.memory.topProcesses = pass.topMemory }
        }
        if plan.modules.contains(.disks) {
            next.disk = disk.sample(detailed: plan.detailedFor == .disks)
            if let pass { next.disk.topProcesses = pass.topDisk }
        }
        if plan.modules.contains(.network) {
            // nettop is a separate process that takes ~90 ms: run it only while the
            // Network popover shows the per-app list.
            let perApp = plan.detailedFor == .network
            let perProcess = perApp ? processNetwork.sample() : processNetwork.idle()
            let processes = self.processes
            next.network = network.sample(
                pingHost: pingHost,
                processNetBytes: perProcess,
                processName: { pass?.names[$0] ?? processes.name(for: $0) },
                detailed: perApp,
                probes: plan.networkProbes
            )
            // The network rows come from nettop, which knows PIDs only: add start time,
            // owner and path from the pass so an action can verify the process it acts on.
            if let pass {
                next.network.topProcesses = next.network.topProcesses.map { stat in
                    guard let identity = pass.identities[stat.pid] else { return stat }
                    return stat.withIdentity(startTime: identity.startTime, uid: identity.uid, executablePath: identity.path)
                }
            }
        }
        // Only while the Network popover lists them; otherwise nil on every path (also when the
        // Network module is not sampled), so a stale list never survives from `previous`.
        // Container names come from the cache and never wait on Docker: the first scan shows
        // plain rows, a later tick adds the names.
        next.network.listeningPorts = plan.ports ? namedPorts() : nil
        next.network.projects = next.network.listeningPorts.map { ports in
            projectList(ports: ports, pass: portsView == .projects ? pass : nil)
        }
        if !plan.ports {
            portsScanDate = nil
            projectCandidates = []
        }
        if plan.modules.contains(.sensors) {
            let reading = sensors.sample(detailed: plan.detailedFor == .sensors || plan.detailedFor == .power)
            next.sensors = SensorsSample(
                sensors: reading.sensors,
                fans: reading.fans,
                fanControlAvailable: fanControlAvailable
            )
            next.sensors.fanControlError = fanControlError
            next.sensors.temperatureSensorCount = sensors.temperatureSensorCount
            if let ioReading {
                next.sensors.sensors += Self.ioReportSensors(ioReading)
            }
        }
        if plan.modules.contains(.power) {
            let detailed = plan.detailedFor == .power
            next.battery = batteryReader?(detailed) ?? battery.sample(detailed: detailed)
        }
        // Whether or not Disks is sampled: the 10-minute read keeps SSD rules and the
        // health warning working with the module off.
        next.disk.smartDisks = smart.current(now: next.timestamp, fast: plan.fastSMART)
        // Any mode: an address kept from `previous` must not outlive the setting.
        next.network = NetworkSampler.applyingPublicIPSetting(to: next.network, enabled: fetchPublicIP)
        return next
    }

    /// A listening-ports scan walks every process and descriptor: reuse one for this long.
    static let portsScanInterval: TimeInterval = 5
    private var portsScanDate: Date?
    private var portsScanRows: [ListeningPort] = []

    private func namedPorts() -> [ListeningPort] {
        let now = Date()
        if NetworkThrottle.isDue(now: now, last: portsScanDate, interval: Self.portsScanInterval) {
            portsScanRows = ports.scan()
            projectCandidates = projects.candidates(for: portsScanRows)
            portsScanDate = now
        }
        let rows = portsScanRows
        guard rows.contains(where: { DockerAPI.isRuntimeProcess($0.processName) }) else { return rows }
        return DockerAPI.match(rows, containers: docker.containers())
    }

    /// Candidates of the last ports scan. Sampler queue only.
    private var projectCandidates: [ProjectCandidate] = []

    /// `pass` nil leaves memory and CPU out: the card shows ports, so nobody reads them.
    private func projectList(ports: [ListeningPort], pass: ProcessPass?) -> ProjectList {
        // Docker is asked only when an engine is running, as for the port names.
        let hasEngine = ports.contains { $0.container != nil || DockerAPI.isRuntimeProcess($0.processName) }
        let list = ProjectGrouping.list(
            ports: ports, candidates: projectCandidates, containers: hasEngine ? docker.containers() : [],
            home: FileManager.default.homeDirectoryForCurrentUser.path, exists: { access($0, F_OK) == 0 }
        )
        guard let pass else { return list }
        return list.applying(rates: pass.rates, containerMemory: docker.memory(for: list.containerIDs))
    }

    private static func ioReportSensors(_ reading: IOReportReading) -> [SensorReading] {
        var out: [SensorReading] = []
        func add(_ id: String, _ label: String, _ kind: SensorKind, _ value: Double?) {
            if let value { out.append(SensorReading(id: id, label: L(label), kind: kind, value: value)) }
        }
        add("ioreport.freq.e", "E-cluster", .frequency, reading.eClusterMHz)
        add("ioreport.freq.p", "P-cluster", .frequency, reading.pClusterMHz)
        add("ioreport.freq.gpu", "GPU Frequency", .frequency, reading.gpuMHz)
        add("ioreport.power.gpu", "GPU Power", .power, reading.gpuWatts)
        return out
    }

    /// On every sampling-mode change: per-process baselines are stale, and probes are
    /// allowed only in normal mode (no tick runs while stopped to say so).
    func modeChanged(to mode: SamplingMode) {
        ioReport.reset()
        ioReportReading = nil
        ioReportTicks = 0
        processes.dropDeltas()
        processes.dropUsageBaseline()
        _ = processNetwork.idle()
        network.noteProbes(mode == .normal)
    }
}

@MainActor
public final class TelemetryCoordinator: ObservableObject {
    @Published public private(set) var snapshot: TelemetrySnapshot = TelemetrySnapshot()
    @Published public private(set) var cpuHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    @Published public private(set) var gpuHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    @Published public private(set) var memoryHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    @Published public private(set) var memoryUsedHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    @Published public private(set) var diskReadHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    @Published public private(set) var diskWriteHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    @Published public private(set) var netDownHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    @Published public private(set) var netUpHistory: RingBuffer<Double> = RingBuffer(capacity: 120)
    /// Multi-resolution histories for popover charts. Not `@Published`: its setter would copy the
    /// whole store on every append. `publish` mutates it in place and sends `objectWillChange`.
    public var history: HistoryStore { historyStore }
    private var historyStore = HistoryStore()
    @Published public private(set) var samplingMode: SamplingMode = .normal

    /// Called on the main actor after the mode changes, with (from, to).
    public var onSamplingModeChange: ((SamplingMode, SamplingMode) -> Void)?
    /// Modules that enabled rules read. Sampled in normal mode too; the only modules
    /// sampled in reduced mode. Set by the app.
    public var ruleModules: Set<ModuleID> = []
    /// Extra collection that enabled rules need (IOReport, fast SMART). Set by the app.
    public var ruleExtras: Set<CollectExtra> = []
    /// Modules the HUD shows. Sampled in normal mode too. Set by the app.
    public var hudModules: Set<ModuleID> = []
    /// The long history database's recorder.
    public let longHistory: HistoryRecorder
    private var lastHistoryExtraTick: Date = .distantPast
    /// Seconds between history-only ticks; tests shorten it.
    var historyExtraInterval: TimeInterval = HistoryRecorder.extraSampleInterval
    /// Set on start and when a priming sample is dropped: the next published sample's CPU, disk and
    /// network rates still have no baseline, so it stays out of the long history.
    private var skipNextHistoryRecord = false

    private let settingsStore: SettingsStore
    private let runner: SamplerRunner
    public let fanControl = FanControlClient()
    /// The one Docker client: the port scan names containers with it and the Stop action uses it.
    public let docker: DockerClient

    private let sampleQueue = DispatchQueue(label: "app.atolab.bar.telemetry.sampler", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var isRunning = false
    private var conditions = SamplingConditions()
    /// Bumped on every mode change; a result collected under an older one is dropped.
    private var modeGeneration = 0
    /// Bumped on every reschedule; a fire queued by a replaced timer is ignored.
    private var timerGeneration = 0
    /// Bumped on every focus change; a follow-up tick for an older focus is skipped.
    private var focusGeneration = 0
    /// Set when leaving reduced or stopped: the next collected sample only primes deltas.
    private var primeNext = false

    /// What the CPU or Memory popover's search field holds; empty when it is closed. While
    /// non-empty, each process pass also matches it against every process group. Cleared when
    /// the focused module changes. Set by the popover.
    public var processSearchQuery: String = "" {
        didSet {
            let query = ProcessSearch.normalize(processSearchQuery)
            guard query != ProcessSearch.normalize(oldValue) else { return }
            // Show matches at once instead of at the next tick; clearing needs no extra pass.
            guard !query.isEmpty, timer != nil, samplingMode == .normal, focusedModule != nil else { return }
            tick(recordsHistory: false)
        }
    }

    /// True while AtoBar holds the adapter cut. Copied into every battery sample published, so the
    /// menu bar, popover, rules and history treat the Mac as plugged in. Set by the battery
    /// controller; false for everyone else.
    ///
    /// Setting it shows at once. Clearing it does not: the registry still says unplugged until
    /// macOS notices the adapter is back, and that gap must not look like an unplug. Samples stay
    /// marked until the first fresh battery sample that reports a cable, or until one taken
    /// `resumeWait` or more after the clear, which is then a real unplug.
    public var adapterPausedByAtoBar = false {
        didSet {
            guard adapterPausedByAtoBar != oldValue else { return }
            if adapterPausedByAtoBar {
                resumedAt = nil
                snapshot.battery.adapterPausedByAtoBar = true
            } else {
                resumedAt = clock()
            }
        }
    }

    /// The charge limit in force, copied into every battery sample published so that history records it.
    /// Set by the battery controller; nil when control is off or the limit is not confirmed.
    public var chargeLimit: Int?

    /// How long after the flag clears a fresh sample without a cable counts as an unplug.
    static let resumeWait: TimeInterval = 5
    /// When the flag was cleared and no fresh sample has settled it yet.
    private var resumedAt: Date?
    /// Tests replace it.
    var clock: () -> Date = Date.init
    /// Seconds between ticks in reduced mode; tests shorten it.
    var reducedInterval: TimeInterval = 5

    /// The module whose popover is open, or nil. Set by the popover.
    public var focusedModule: ModuleID? {
        didSet {
            guard focusedModule != oldValue else { return }
            // A search belongs to the popover section that set it.
            processSearchQuery = ""
            focusGeneration &+= 1
            let hadProcesses = oldValue.map { CollectPlan.processModules.contains($0) } ?? false
            let wantsProcesses = focusedModule.map { CollectPlan.processModules.contains($0) } ?? false
            if hadProcesses && !wantsProcesses {
                // Keep the name cache; drop the rates so the next open starts clean.
                let processes = runner.processes
                sampleQueue.async { processes.dropDeltas() }
            }
            guard focusedModule != nil, timer != nil, samplingMode == .normal else { return }
            // Fetch the detail data right away instead of waiting for the next tick.
            tick()
            if wantsProcesses {
                // The first pass is only a baseline; a second one shows rates at once.
                scheduleFocusFollowUp()
            }
        }
    }

    public init(
        settingsStore: SettingsStore,
        smartReader: SMARTReading = NVMeSMARTReader(),
        ioReport: IOReportSampling = IOReportSampler(),
        ports: ListeningPortsScanning = ListeningPortsScanner(),
        projects: ProjectScanning = ProjectScanner(),
        docker: DockerClient = DockerClient(transport: DockerSocketTransport()),
        historyStore: HistoryStoring? = HistoryDatabase(url: HistoryDatabase.defaultURL),
        batteryReader: ((_ detailed: Bool) -> BatterySample)? = nil
    ) {
        self.settingsStore = settingsStore
        self.longHistory = HistoryRecorder(store: historyStore)
        self.docker = docker
        self.runner = SamplerRunner(
            smart: SMARTMonitor(reader: smartReader), ioReport: ioReport, ports: ports, projects: projects,
            docker: docker,
            batteryReader: batteryReader
        )
    }

    /// Preview and marketing renders only.
    /// Shows fixed readings instead of live ones: sets the snapshot and refills the eight
    /// histories with the last 120 values of each. `live`, when given, replaces the popover charts'
    /// 1m/5m/1h history. It starts no samplers or timers.
    public func loadDemo(snapshot: TelemetrySnapshot, histories: DemoHistories, live: HistoryStore? = nil) {
        func filled(_ values: [Double]) -> RingBuffer<Double> {
            var buffer = RingBuffer<Double>(capacity: 120)
            for value in values.suffix(buffer.capacity) { buffer.append(value) }
            return buffer
        }
        self.snapshot = snapshot
        cpuHistory = filled(histories.cpu)
        gpuHistory = filled(histories.gpu)
        memoryHistory = filled(histories.memory)
        memoryUsedHistory = filled(histories.memoryUsed)
        diskReadHistory = filled(histories.diskRead)
        diskWriteHistory = filled(histories.diskWrite)
        netDownHistory = filled(histories.netDown)
        netUpHistory = filled(histories.netUp)
        if let live { historyStore = live }
    }

    /// Short histories a menu bar item draws, matching the module's chosen reading.
    public func menubarHistories(for config: ModuleConfig) -> (primary: [Double], secondary: [Double]) {
        switch config.id {
        case .cpu: return (cpuHistory.values(), [])
        case .gpu: return (gpuHistory.values(), [])
        case .memory:
            return (config.memoryValue == .pressure ? memoryHistory.values() : memoryUsedHistory.values(), [])
        case .disks: return (diskReadHistory.values(), diskWriteHistory.values())
        case .network: return (netDownHistory.values(), netUpHistory.values())
        case .sensors, .power, .time, .weather: return ([], [])
        }
    }

    public func start() {
        stop()
        isRunning = true
        skipNextHistoryRecord = true
        fanControl.refreshAvailability()
        schedule()
    }

    public func stop() {
        isRunning = false
        cancelTimer()
    }

    /// Refreshes fan-helper availability and mirrors the result into `snapshot.sensors` immediately,
    /// so Settings, the Setup Wizard and the Sensors popover update without waiting for the next tick.
    public func refreshFanControlAvailability(completion: (@MainActor (Bool) -> Void)? = nil) {
        fanControl.refreshAvailability { [weak self] available in
            Task { @MainActor [weak self] in
                if let self {
                    self.snapshot.sensors.fanControlAvailable = available
                    self.snapshot.sensors.fanControlError = self.fanControl.lastError
                }
                completion?(available)
            }
        }
    }

    public func setCondition(_ c: SamplingCondition, active: Bool) {
        let change = conditions.set(c, active)
        guard change.from != change.to else { return }
        modeGeneration &+= 1
        if change.from != .normal {
            primeNext = true
            skipNextHistoryRecord = true
        }
        samplingMode = change.to
        let runnerRef = runner
        let mode = change.to
        sampleQueue.async { runnerRef.modeChanged(to: mode) }
        if change.from == .normal {
            longHistory.flushPartial()
        }
        if isRunning {
            schedule()
        }
        onSamplingModeChange?(change.from, change.to)
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        timerGeneration &+= 1
    }

    /// Timer for the current mode: user interval, 5 s, or none. Fires once at once.
    private func schedule() {
        cancelTimer()
        let interval: TimeInterval
        switch samplingMode {
        case .stopped:
            return
        case .reduced:
            interval = reducedInterval
        case .normal:
            interval = max(0.5, settingsStore.settings.sampleIntervalSeconds)
        }
        let generation = timerGeneration
        let t = DispatchSource.makeTimerSource(queue: sampleQueue)
        t.schedule(deadline: .now(), repeating: interval, leeway: Self.timerLeeway(forInterval: interval))
        t.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.timerGeneration == generation else { return }
                self.tick()
            }
        }
        t.resume()
        timer = t
    }

    /// Slack the system may add to a timer fire so it can coalesce wakeups: 10% of the interval,
    /// at least 50 ms.
    nonisolated static func timerLeeway(forInterval interval: TimeInterval) -> DispatchTimeInterval {
        .nanoseconds(Int(max(0.05, interval * 0.1) * 1_000_000_000))
    }

    private func scheduleFocusFollowUp() {
        let focus = focusGeneration
        let mode = modeGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self,
                  self.focusGeneration == focus,
                  self.modeGeneration == mode,
                  self.timer != nil,
                  self.samplingMode == .normal else { return }
            self.tick()
        }
    }

    private func plan(for settings: AppSettings, mode: SamplingMode, recordsHistory: Bool = true) -> CollectPlan {
        let enabled = Set(settings.modules.filter(\.enabled).map(\.id))
        let cpuGPUCombined = settings.modules.first(where: { $0.id == .cpu })?.showCPUAndGPUCombined ?? false
        return CollectPlan.make(
            mode: mode,
            focused: focusedModule,
            enabled: enabled,
            combined: settings.theme.combinedMode,
            cpuGPUCombined: cpuGPUCombined,
            ruleModules: ruleModules,
            ruleExtras: ruleExtras,
            // An extra tick records nothing, so it must not use up the history-only slot.
            historyTick: recordsHistory && historyTickDue(settings, mode: mode),
            hudModules: hudModules
        )
    }

    /// True when this tick should also sample the modules only the long history needs.
    /// Claims the slot, so the next one is due `extraSampleInterval` later.
    private func historyTickDue(_ settings: AppSettings, mode: SamplingMode) -> Bool {
        guard mode == .normal, settings.history.keepHistory else { return false }
        let now = Date()
        guard now.timeIntervalSince(lastHistoryExtraTick) >= historyExtraInterval else { return false }
        lastHistoryExtraTick = now
        return true
    }

    /// `recordsHistory` false is for an extra tick (a new search query): it publishes the snapshot
    /// but adds no point to the charts or the history, whose samples stay one interval apart.
    private func tick(recordsHistory: Bool = true) {
        let mode = samplingMode
        guard mode != .stopped else { return }
        let currentSettings = settingsStore.settings
        longHistory.isEnabled = currentSettings.history.keepHistory
        let plan = plan(for: currentSettings, mode: mode, recordsHistory: recordsHistory)
        // NetworkSampler pings 1.1.1.1 for an empty host.
        let pingHost = currentSettings.modules.first(where: { $0.id == .network })?.pingHost ?? ""
        let previous: TelemetrySnapshot? = mode == .reduced ? snapshot : nil
        let prime = primeNext
        primeNext = false
        let generation = modeGeneration
        let runnerRef = runner
        let fanControlAvailable = fanControl.isAvailable
        let fanControlError = fanControl.lastError
        let searchQuery = ProcessSearch.normalize(processSearchQuery)

        sampleQueue.async { [weak self] in
            // Also on a priming tick: the first pass is only a CPU baseline.
            let usage = plan.appUsage ? runnerRef.processes.sampleUsage() : nil
            let next = runnerRef.collect(
                plan: plan,
                previous: previous,
                pingHost: pingHost,
                fetchPublicIP: currentSettings.fetchPublicIP,
                fanControlAvailable: fanControlAvailable,
                fanControlError: fanControlError,
                processSearchQuery: searchQuery,
                portsView: currentSettings.portsView
            )
            // A priming sample only sets the delta baselines; publishing resumes next tick.
            guard !prime else { return }
            Task { @MainActor [weak self] in
                guard let self, self.modeGeneration == generation else { return }
                self.publish(next, plan: plan, usage: usage, recordHistory: mode == .normal && recordsHistory)
            }
        }
    }

    /// Whether the battery sample of `collected` counts as paused by AtoBar. After the flag clears
    /// it stays true until a fresh sample settles it; a sample carried from an earlier tick never does.
    func batteryMarkedPaused(for collected: TelemetrySnapshot) -> Bool {
        if adapterPausedByAtoBar { return true }
        guard let resumedAt else { return false }
        guard collected.freshModules?.contains(.power) ?? true else { return true }
        if collected.battery.isPluggedIn || clock().timeIntervalSince(resumedAt) >= Self.resumeWait {
            self.resumedAt = nil
            return false
        }
        return true
    }

    private func publish(_ collected: TelemetrySnapshot, plan: CollectPlan, usage: AppUsageLists?, recordHistory: Bool) {
        // Here and not in the sampler: the flag may have changed since the tick began, and a reduced
        // tick carries the previous battery sample, whose flag would be stale.
        let paused = batteryMarkedPaused(for: collected)
        var next = collected
        next.battery.adapterPausedByAtoBar = paused
        next.battery.chargeLimit = chargeLimit
        // Modules sampled only for the long history never reach the UI or the rules: on the other
        // nine ticks in ten they are empty, so showing them would flicker.
        let skipped = plan.historyOnly
        var shown = Self.withoutHistoryOnly(next, skipped)
        // Also when the battery is blanked above: the flag belongs to the app, not to a sample.
        shown.battery.adapterPausedByAtoBar = paused
        shown.battery.chargeLimit = chargeLimit
        snapshot = shown
        // Reduced mode: charts show a gap rather than flat carried-forward values.
        guard recordHistory else { return }
        if skipNextHistoryRecord {
            skipNextHistoryRecord = false
        } else {
            longHistory.record(
                next,
                sampled: next.freshModules ?? plan.modules,
                pingRecordable: plan.modules.contains(.network) && plan.networkProbes,
                usage: usage
            )
        }
        // The per-tick charts skip them too.
        if !skipped.contains(.cpu) { cpuHistory.append(next.cpu.totalPercent) }
        if !skipped.contains(.gpu) { gpuHistory.append(next.gpu.utilizationPercent) }
        if !skipped.contains(.memory) {
            memoryHistory.append(next.memory.pressurePercent)
            memoryUsedHistory.append(next.memory.usedPercent)
        }
        if !skipped.contains(.disks) {
            diskReadHistory.append(next.disk.readBytesPerSec)
            diskWriteHistory.append(next.disk.writeBytesPerSec)
        }
        if !skipped.contains(.network) {
            netDownHistory.append(next.network.downloadBytesPerSec)
            netUpHistory.append(next.network.uploadBytesPerSec)
        }
        // In place: a local copy would keep a second reference to every series and make each
        // append copy its storage. One notification, sent before the change like @Published does.
        objectWillChange.send()
        historyStore.record(next, excluding: skipped)
    }

    /// `s` as an ordinary tick would have produced it: each skipped module's sample back at its
    /// unsampled default and out of `freshModules`. SMART data and the listening-port list are not
    /// part of their module's sampler, so they stay.
    static func withoutHistoryOnly(_ s: TelemetrySnapshot, _ skipped: Set<ModuleID>) -> TelemetrySnapshot {
        guard !skipped.isEmpty else { return s }
        var out = s
        let blank = TelemetrySnapshot()
        if skipped.contains(.cpu) { out.cpu = blank.cpu }
        if skipped.contains(.gpu) { out.gpu = blank.gpu }
        if skipped.contains(.memory) { out.memory = blank.memory }
        if skipped.contains(.disks) {
            out.disk = blank.disk
            out.disk.smartDisks = s.disk.smartDisks
        }
        if skipped.contains(.network) {
            out.network = blank.network
            out.network.listeningPorts = s.network.listeningPorts
            out.network.projects = s.network.projects
        }
        if skipped.contains(.sensors) { out.sensors = blank.sensors }
        if skipped.contains(.power) { out.battery = blank.battery }
        if let fresh = s.freshModules { out.freshModules = fresh.subtracting(skipped) }
        return out
    }
}
