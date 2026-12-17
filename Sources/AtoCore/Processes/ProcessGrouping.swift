import Foundation

/// One row of a process list: an app with its helpers folded in, or a single process that
/// belongs to no app. `id` is the bundle path or `pid:<pid>` and stays the same when the
/// helpers' PIDs change, so per-row history follows the app.
public struct ProcessGroup: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let bundlePath: String?
    public let bundleIdentifier: String?
    /// The app's own process (or the lowest PID when none matches its executable).
    public let primaryPID: Int32
    /// Owner of the primary process; 0 when the identity could not be read.
    public let uid: UInt32
    /// Start time of the primary process when the pass read it; 0 when unknown. Quitting an app
    /// compares it with the live primary, so a reused PID is never terminated.
    public let primaryStartTime: UInt64
    public let memberCount: Int
    public let cpuPercent: Double
    public let memoryBytes: UInt64
    public let diskReadBytesPerSec: Double
    public let diskWriteBytesPerSec: Double
    /// Members, sorted by the list's metric, at most `ProcessGrouping.maxChildren`. A standalone
    /// process has itself as the only child, so its start time and path are known.
    public let children: [ProcessStat]

    public var isApp: Bool { bundlePath != nil }

    /// Group id of a process that belongs to no app.
    public static func standaloneID(pid: Int32) -> String { "pid:\(pid)" }

    public init(
        id: String,
        displayName: String,
        bundlePath: String?,
        bundleIdentifier: String?,
        primaryPID: Int32,
        uid: UInt32,
        primaryStartTime: UInt64 = 0,
        memberCount: Int,
        cpuPercent: Double = 0,
        memoryBytes: UInt64 = 0,
        diskReadBytesPerSec: Double = 0,
        diskWriteBytesPerSec: Double = 0,
        children: [ProcessStat] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.bundlePath = bundlePath
        self.bundleIdentifier = bundleIdentifier
        self.primaryPID = primaryPID
        self.uid = uid
        self.primaryStartTime = primaryStartTime
        self.memberCount = memberCount
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.children = children
    }

    func withChildren(_ children: [ProcessStat]) -> ProcessGroup {
        ProcessGroup(
            id: id, displayName: displayName, bundlePath: bundlePath, bundleIdentifier: bundleIdentifier,
            primaryPID: primaryPID, uid: uid, primaryStartTime: primaryStartTime,
            memberCount: memberCount, cpuPercent: cpuPercent,
            memoryBytes: memoryBytes, diskReadBytesPerSec: diskReadBytesPerSec,
            diskWriteBytesPerSec: diskWriteBytesPerSec, children: children
        )
    }
}

/// A process with its rates, name and identity, ready to be grouped.
public struct GroupMember: Sendable {
    public let rates: ProcessRates
    public let name: String
    public let identity: ProcessIdentity
    /// The app whose helper locations the executable runs from
    /// (`ProcessAppResolver.helperBundle`), or nil for a standalone process.
    public let helperBundle: String?

    /// Resolves `helperBundle` from the identity's path.
    public init(rates: ProcessRates, name: String, identity: ProcessIdentity) {
        self.init(rates: rates, name: name, identity: identity,
                  helperBundle: identity.path.flatMap(ProcessAppResolver.helperBundle(forExecutable:)))
    }

    /// With a `helperBundle` already resolved (cached per process lifetime by the sampler).
    public init(rates: ProcessRates, name: String, identity: ProcessIdentity, helperBundle: String?) {
        self.rates = rates
        self.name = name
        self.identity = identity
        self.helperBundle = helperBundle
    }
}

public enum ProcessGrouping {
    public static let maxChildren = 10

    /// All groups, unsorted, with every member as an unsorted child (apps only). A process
    /// joins an app only when it runs from one of the bundle's helper locations
    /// (`GroupMember.helperBundle`); any other process is its own `pid:<pid>` group.
    public static func groups(_ members: [GroupMember], bundleInfo: (String) -> AppBundleInfo) -> [ProcessGroup] {
        var byBundle: [String: [GroupMember]] = [:]
        var bundleOrder: [String] = []
        var result: [ProcessGroup] = []

        for member in members {
            if let bundle = member.helperBundle {
                if byBundle[bundle] == nil { bundleOrder.append(bundle) }
                byBundle[bundle, default: []].append(member)
            } else {
                result.append(standalone(member))
            }
        }

        for bundle in bundleOrder {
            guard let group = byBundle[bundle] else { continue }
            result.append(appGroup(bundle: bundle, members: group, info: bundleInfo(bundle)))
        }
        return result
    }

    private static func stat(_ m: GroupMember) -> ProcessStat {
        ProcessStat(
            pid: m.rates.pid,
            name: m.name,
            cpuPercent: m.rates.cpuPercent,
            memoryBytes: m.rates.footprintBytes,
            diskReadBytesPerSec: m.rates.diskReadBytesPerSec,
            diskWriteBytesPerSec: m.rates.diskWriteBytesPerSec,
            startTime: m.identity.startTime,
            uid: m.identity.uid,
            executablePath: m.identity.path
        )
    }

    private static func standalone(_ m: GroupMember) -> ProcessGroup {
        ProcessGroup(
            id: ProcessGroup.standaloneID(pid: m.rates.pid),
            displayName: m.name,
            bundlePath: nil,
            bundleIdentifier: nil,
            primaryPID: m.rates.pid,
            uid: m.identity.uid,
            primaryStartTime: m.identity.startTime,
            memberCount: 1,
            cpuPercent: m.rates.cpuPercent,
            memoryBytes: m.rates.footprintBytes,
            diskReadBytesPerSec: m.rates.diskReadBytesPerSec,
            diskWriteBytesPerSec: m.rates.diskWriteBytesPerSec,
            children: [stat(m)]
        )
    }

    private static func appGroup(bundle: String, members: [GroupMember], info: AppBundleInfo) -> ProcessGroup {
        let mainPath = info.executableName.map { "\(bundle)/Contents/MacOS/\($0)" }
        let primary = members
            .filter { mainPath != nil && $0.identity.path == mainPath }
            .min { $0.rates.pid < $1.rates.pid }
            ?? members.min { $0.rates.pid < $1.rates.pid }!

        return ProcessGroup(
            id: bundle,
            displayName: info.displayName,
            bundlePath: bundle,
            bundleIdentifier: info.bundleIdentifier,
            primaryPID: primary.rates.pid,
            uid: primary.identity.uid,
            primaryStartTime: primary.identity.startTime,
            memberCount: members.count,
            cpuPercent: members.reduce(0) { $0 + $1.rates.cpuPercent },
            memoryBytes: members.reduce(0) { $0 + $1.rates.footprintBytes },
            diskReadBytesPerSec: members.reduce(0) { $0 + $1.rates.diskReadBytesPerSec },
            diskWriteBytesPerSec: members.reduce(0) { $0 + $1.rates.diskWriteBytesPerSec },
            children: members.map(stat)
        )
    }
}
