import Foundation
#if os(macOS)
import Darwin
#endif

/// Converts Mach absolute-time ticks to nanoseconds. Multiplies before dividing, in
/// `Double`, so a timebase like 125/3 does not lose its fractional part.
public enum MachTime {
    public static func nanoseconds(ticks: UInt64, numer: UInt32, denom: UInt32) -> Double {
        guard denom != 0 else { return Double(ticks) }
        return Double(ticks) * Double(numer) / Double(denom)
    }
}

/// One process's cumulative counters at a single pass.
public struct ProcessRawSample: Sendable {
    public let pid: Int32
    public let startTime: UInt64
    public let cpuTimeNanoseconds: Double
    public let footprintBytes: UInt64
    public let diskReadBytes: UInt64
    public let diskWriteBytes: UInt64

    public init(
        pid: Int32,
        startTime: UInt64,
        cpuTimeNanoseconds: Double,
        footprintBytes: UInt64,
        diskReadBytes: UInt64,
        diskWriteBytes: UInt64
    ) {
        self.pid = pid
        self.startTime = startTime
        self.cpuTimeNanoseconds = cpuTimeNanoseconds
        self.footprintBytes = footprintBytes
        self.diskReadBytes = diskReadBytes
        self.diskWriteBytes = diskWriteBytes
    }
}

public struct ProcessRates: Sendable {
    public let pid: Int32
    public let cpuPercent: Double
    public let footprintBytes: UInt64
    public let diskReadBytesPerSec: Double
    public let diskWriteBytesPerSec: Double

    public init(
        pid: Int32,
        cpuPercent: Double,
        footprintBytes: UInt64,
        diskReadBytesPerSec: Double,
        diskWriteBytesPerSec: Double
    ) {
        self.pid = pid
        self.cpuPercent = cpuPercent
        self.footprintBytes = footprintBytes
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
    }
}

/// Turns cumulative per-process counters into rates. Baselines are keyed by
/// `(pid, startTime)` so a reused PID never yields a bogus delta.
public struct ProcessDeltaTracker {
    private struct Key: Hashable {
        let pid: Int32
        let startTime: UInt64
    }

    private var previous: [Key: ProcessRawSample] = [:]

    public init() {}

    public mutating func update(_ samples: [ProcessRawSample], elapsedSeconds: Double) -> [ProcessRates] {
        let canComputeRates = elapsedSeconds > 0
        var next: [Key: ProcessRawSample] = [:]
        next.reserveCapacity(samples.count)
        var rates: [ProcessRates] = []
        rates.reserveCapacity(samples.count)

        for sample in samples {
            let key = Key(pid: sample.pid, startTime: sample.startTime)
            next[key] = sample

            var cpuPercent = 0.0
            var readRate = 0.0
            var writeRate = 0.0
            if canComputeRates, let old = previous[key] {
                let cpuDelta = sample.cpuTimeNanoseconds - old.cpuTimeNanoseconds
                if cpuDelta > 0 {
                    cpuPercent = cpuDelta / (elapsedSeconds * 1_000_000_000) * 100
                }
                if sample.diskReadBytes > old.diskReadBytes {
                    readRate = Double(sample.diskReadBytes - old.diskReadBytes) / elapsedSeconds
                }
                if sample.diskWriteBytes > old.diskWriteBytes {
                    writeRate = Double(sample.diskWriteBytes - old.diskWriteBytes) / elapsedSeconds
                }
            }
            rates.append(
                ProcessRates(
                    pid: sample.pid,
                    cpuPercent: cpuPercent,
                    footprintBytes: sample.footprintBytes,
                    diskReadBytesPerSec: readRate,
                    diskWriteBytesPerSec: writeRate
                )
            )
        }

        previous = next
        return rates
    }

    public mutating func reset() {
        previous.removeAll()
    }
}

public struct ProcessPass: Sendable {
    public let topCPU: [ProcessGroup]
    public let topMemory: [ProcessGroup]
    public let topDisk: [ProcessGroup]
    public let names: [Int32: String]
    /// Every sampled process's identity, for filling rows that carry a PID (the network list).
    public let identities: [Int32: ProcessIdentity]
    /// Every sampled process's use, for the projects of the ports card.
    public let rates: [Int32: ProcessRates]
    /// Matches for the query the pass was asked for; nil without one.
    public let search: ProcessSearchResult?

    public init(
        topCPU: [ProcessGroup],
        topMemory: [ProcessGroup],
        topDisk: [ProcessGroup],
        names: [Int32: String],
        identities: [Int32: ProcessIdentity] = [:],
        rates: [Int32: ProcessRates] = [:],
        search: ProcessSearchResult? = nil
    ) {
        self.rates = rates
        self.topCPU = topCPU
        self.topMemory = topMemory
        self.topDisk = topDisk
        self.names = names
        self.identities = identities
        self.search = search
    }

    static let limit = 8
    static let minCPUPercent = 0.05
    static let minFootprintBytes: UInt64 = 1_048_576

    /// Selects the top lists from groups. Thresholds apply to the group sums: CPU drops
    /// < 0.05%, memory drops <= 1 MiB, disk drops 0 bytes/s. Each list's groups carry their
    /// children sorted by that list's metric, at most `ProcessGrouping.maxChildren`.
    static func make(groups: [ProcessGroup]) -> (topCPU: [ProcessGroup], topMemory: [ProcessGroup], topDisk: [ProcessGroup]) {
        func top(
            keep: (ProcessGroup) -> Bool,
            metric: @escaping (ProcessGroup) -> Double,
            childMetric: @escaping (ProcessStat) -> Double
        ) -> [ProcessGroup] {
            groups
                .filter(keep)
                .sorted { a, b in
                    let (x, y) = (metric(a), metric(b))
                    return x != y ? x > y : a.id < b.id
                }
                .prefix(limit)
                .map { group in
                    guard group.children.count > 1 else { return group }
                    let sorted = group.children
                        .sorted { a, b in
                            let (x, y) = (childMetric(a), childMetric(b))
                            return x != y ? x > y : a.pid < b.pid
                        }
                        .prefix(ProcessGrouping.maxChildren)
                    return group.withChildren(Array(sorted))
                }
        }

        let cpu = top(
            keep: { $0.cpuPercent >= minCPUPercent },
            metric: { $0.cpuPercent },
            childMetric: { $0.cpuPercent }
        )
        let memory = top(
            keep: { $0.memoryBytes > minFootprintBytes },
            metric: { Double($0.memoryBytes) },
            childMetric: { Double($0.memoryBytes) }
        )
        let disk = top(
            keep: { $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec > 0 },
            metric: { $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec },
            childMetric: { $0.diskReadBytesPerSec + $0.diskWriteBytesPerSec }
        )
        return (cpu, memory, disk)
    }
}

/// One `proc_listallpids` and one `proc_pid_rusage` per PID per pass; names, identities and app bundles
/// are cached per process lifetime. Groups helpers into their app.
public final class ProcessSampler: @unchecked Sendable {
    private struct NameKey: Hashable {
        let pid: Int32
        let startTime: UInt64
    }

    /// Everything about a process that is resolved once per (pid, start time).
    private struct CachedProcess {
        let name: String
        let identity: ProcessIdentity
        let helperBundle: String?
    }

    private let lock = NSLock()
    private var tracker = ProcessDeltaTracker()
    private var nameCache: [NameKey: CachedProcess] = [:]
    private var pidNames: [Int32: String] = [:]
    private var lastPassUptime: TimeInterval?
    private var usageTracker = ProcessDeltaTracker()
    private var lastUsageUptime: TimeInterval?

    public init() {}

    public func dropDeltas() {
        lock.lock()
        defer { lock.unlock() }
        tracker.reset()
        lastPassUptime = nil
    }

    /// Makes the next `sampleUsage` a baseline again, so it never spans time that was not recorded.
    func dropUsageBaseline() {
        lock.lock()
        defer { lock.unlock() }
        usageTracker.reset()
        lastUsageUptime = nil
    }

    public func name(for pid: Int32) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return pidNames[pid]
    }

    /// With a non-empty `searchQuery` the pass also matches it against every sampled group; the
    /// full list is dropped when the pass returns, so nothing extra is kept between passes.
    public func sample(searchQuery: String = "") -> ProcessPass {
        #if os(macOS)
        lock.lock()
        defer { lock.unlock() }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastPassUptime.map { now - $0 } ?? 0
        lastPassUptime = now

        let (groups, names, identities, rates) = pass(&tracker, elapsed: elapsed)
        let lists = ProcessPass.make(groups: groups)
        return ProcessPass(
            topCPU: lists.topCPU, topMemory: lists.topMemory, topDisk: lists.topDisk,
            names: names, identities: identities, rates: rates,
            search: ProcessSearch.results(groups: groups, query: searchQuery)
        )
        #else
        return ProcessPass(topCPU: [], topMemory: [], topDisk: [], names: [:])
        #endif
    }

    /// What each app used since the last call, for the history. It keeps its own CPU baseline, so the
    /// popover's passes in between do not shorten the time it covers. Nil when there is no recent call
    /// to measure from (the first one, or history was off in between): that call only sets the baseline.
    public func sampleUsage() -> AppUsageLists? {
        #if os(macOS)
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastUsageUptime.map { now - $0 } ?? 0
        lastUsageUptime = now
        let (groups, _, _, _) = pass(&usageTracker, elapsed: elapsed)
        guard Self.isUsableUsageSpan(elapsed) else { return nil }
        return AppUsageKind.lists(groups: groups, cores: ProcessInfo.processInfo.activeProcessorCount)
        #else
        return nil
        #endif
    }

    /// A longer gap means history was off in between; its usage does not belong to this minute.
    static func isUsableUsageSpan(_ elapsed: TimeInterval) -> Bool { elapsed > 0 && elapsed <= 120 }

    #if os(macOS)
    /// Reads every process, with rates against `baseline`, and groups helpers into their app.
    /// Call with `lock` held.
    private func pass(
        _ baseline: inout ProcessDeltaTracker, elapsed: TimeInterval
    ) -> (groups: [ProcessGroup], names: [Int32: String], identities: [Int32: ProcessIdentity], rates: [Int32: ProcessRates]) {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)

        var raws: [ProcessRawSample] = []
        for pid in Self.listPIDs() {
            guard let raw = Self.readRusage(pid: pid, timebase: timebase) else { continue }
            raws.append(raw)
        }

        let rates = baseline.update(raws, elapsedSeconds: elapsed)

        var newCache: [NameKey: CachedProcess] = [:]
        newCache.reserveCapacity(raws.count)
        var names: [Int32: String] = [:]
        names.reserveCapacity(raws.count)
        var identities: [Int32: ProcessIdentity] = [:]
        identities.reserveCapacity(raws.count)
        var members: [GroupMember] = []
        members.reserveCapacity(raws.count)
        for (raw, rate) in zip(raws, rates) {
            let key = NameKey(pid: raw.pid, startTime: raw.startTime)
            let entry = nameCache[key] ?? {
                let identity = Self.memberIdentity(raw: raw, read: ProcessIdentityReader.read(pid: raw.pid))
                return CachedProcess(
                    name: Self.resolveName(pid: raw.pid),
                    identity: identity,
                    helperBundle: identity.path.flatMap(ProcessAppResolver.helperBundle(forExecutable:))
                )
            }()
            newCache[key] = entry
            names[raw.pid] = entry.name
            identities[raw.pid] = entry.identity
            members.append(GroupMember(rates: rate, name: entry.name, identity: entry.identity,
                                       helperBundle: entry.helperBundle))
        }
        nameCache = newCache
        pidNames = names

        let groups = ProcessGrouping.groups(members, bundleInfo: ProcessAppResolver.info(bundlePath:))
        return (groups, names, identities, Dictionary(rates.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first }))
    }
    #endif

    /// The identity to cache for `raw`'s process. A read that failed, or that returned a
    /// different start time (the PID was reused between the two reads), gives uid 0 and no
    /// path with the sampled start time, so the process is a standalone group that actions refuse.
    static func memberIdentity(raw: ProcessRawSample, read: ProcessIdentity?) -> ProcessIdentity {
        if let read, read.startTime == raw.startTime { return read }
        return ProcessIdentity(pid: raw.pid, startTime: raw.startTime, uid: 0, path: nil)
    }

    #if os(macOS)
    static func listPIDs() -> [Int32] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        // The kernel fills the buffer in ascending PID order and stops when it is full, so a buffer that is
        // too small drops the newest processes. The estimate is only a start: grow until the answer fits.
        var capacity = max(Int(estimate) * 2 + 256, 1024)
        while true {
            var pids = [Int32](repeating: 0, count: capacity)
            // proc_listallpids returns a pid count (libproc already divided the byte count), not bytes.
            let returned = proc_listallpids(&pids, Int32(capacity * MemoryLayout<Int32>.size))
            guard returned > 0 else { return [] }
            if Int(returned) >= capacity, capacity < 1 << 20 {
                capacity *= 2
                continue
            }
            return pids[0..<min(capacity, Int(returned))].filter { $0 > 0 }
        }
    }

    private static func readRusage(pid: Int32, timebase: mach_timebase_info_data_t) -> ProcessRawSample? {
        var rusage = rusage_info_v4()
        let kr = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rPtr)
            }
        }
        guard kr == 0 else { return nil }
        let ticks = rusage.ri_user_time &+ rusage.ri_system_time
        return ProcessRawSample(
            pid: pid,
            startTime: rusage.ri_proc_start_abstime,
            cpuTimeNanoseconds: MachTime.nanoseconds(ticks: ticks, numer: timebase.numer, denom: timebase.denom),
            footprintBytes: rusage.ri_phys_footprint,
            diskReadBytes: rusage.ri_diskio_bytesread,
            diskWriteBytes: rusage.ri_diskio_byteswritten
        )
    }

    /// The kernel cuts process names off at this many bytes.
    static let maxProcNameLength = 31

    /// The executable's file name when there is no process name or `procName` is its cut-off start;
    /// a process that renamed itself keeps the name it chose.
    static func fullName(procName: String, executable: String) -> String {
        procName.isEmpty || executable.hasPrefix(procName) ? executable : procName
    }

    private static func resolveName(pid: Int32) -> String {
        var nameBuf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        let name = String(cString: nameBuf)
        if !name.isEmpty, name.utf8.count < maxProcNameLength { return name }

        var pathBuf = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        if length > 0 {
            let last = (String(cString: pathBuf) as NSString).lastPathComponent
            if !last.isEmpty { return fullName(procName: name, executable: last) }
        }
        return name.isEmpty ? "pid \(pid)" : name
    }
    #endif
}
