import Foundation
#if os(macOS)
import Darwin
#endif

/// A process an action is aimed at, pinned by PID and start time.
public struct ProcessTarget: Equatable, Sendable {
    public let pid: Int32
    public let startTime: UInt64
    public let uid: UInt32
    public let executablePath: String?
    public let bundleIdentifier: String?

    public init(pid: Int32, startTime: UInt64, uid: UInt32, executablePath: String?, bundleIdentifier: String?) {
        self.pid = pid
        self.startTime = startTime
        self.uid = uid
        self.executablePath = executablePath
        self.bundleIdentifier = bundleIdentifier
    }
}

/// The single gate every Stop/Quit action goes through.
public enum ProcessActionPolicy {
    public static let protectedBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.SystemUIServer",
        "com.apple.WindowManager",
        "com.apple.loginwindow",
        "com.apple.controlcenter",
        "com.apple.Spotlight",
        "com.apple.notificationcenterui",
    ]

    /// False for: pid <= 1, our own pid, a process owned by someone else (root included),
    /// a protected bundle id, or an executable under /System/.
    public static func allows(_ t: ProcessTarget, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> Bool {
        guard t.pid > 1, t.pid != ownPID else { return false }
        guard t.uid == ownUID else { return false }
        if let id = t.bundleIdentifier, protectedBundleIDs.contains(id) { return false }
        if let path = t.executablePath, path.hasPrefix("/System/") { return false }
        return true
    }

    /// OS-provided executables: /System/, /usr/ (except /usr/local/), /sbin/, /bin/.
    public static func isSystemExecutable(_ path: String?) -> Bool {
        guard let path else { return false }
        if path.hasPrefix("/usr/local/") { return false }
        return ["/System/", "/usr/", "/sbin/", "/bin/"].contains(where: { path.hasPrefix($0) })
    }
}

public enum SignalOutcome: Equatable, Sendable {
    case sent, gone, replaced, failed(Int32)
}

/// Sends a signal only if the PID still belongs to the process the user saw.
public struct ProcessSignaller: Sendable {
    private let currentStartTime: @Sendable (Int32) -> UInt64?
    private let send: @Sendable (Int32, Int32) -> Int32

    /// `send(pid, signal)` returns 0 on success, otherwise an errno value.
    public init(currentStartTime: @escaping @Sendable (Int32) -> UInt64? = { ProcessIdentityReader.startTime(pid: $0) },
                send: @escaping @Sendable (Int32, Int32) -> Int32 = { Darwin.kill($0, $1) == 0 ? 0 : errno }) {
        self.currentStartTime = currentStartTime
        self.send = send
    }

    public func signal(_ signal: Int32, to target: ProcessTarget) -> SignalOutcome {
        // kill(0) and kill(-1) address whole process groups / every process we may signal.
        guard target.pid > 1 else { return .failed(EINVAL) }
        guard let now = currentStartTime(target.pid) else { return .gone }
        guard now == target.startTime else { return .replaced }
        let err = send(target.pid, signal)
        if err == 0 { return .sent }
        return err == ESRCH ? .gone : .failed(err)
    }

    public func isAlive(_ target: ProcessTarget) -> Bool {
        currentStartTime(target.pid) == target.startTime
    }
}

// MARK: - Quit planning

public extension ProcessStat {
    /// The process as the user saw it in a row: PID pinned by the scan-time start time. Never
    /// re-read at action time, so a recycled PID shows up as a start-time mismatch when signalling.
    var actionTarget: ProcessTarget {
        ProcessTarget(pid: pid, startTime: startTime, uid: uid, executablePath: executablePath, bundleIdentifier: nil)
    }
}

/// What Quit and Force Quit do for one row. Every target has passed `ProcessActionPolicy`.
public enum QuitPlan: Equatable, Sendable {
    /// UI calls `NSRunningApplication(processIdentifier:).terminate()`; force adds SIGKILL to survivors.
    case terminateApp(primaryPID: Int32, survivors: [ProcessTarget])
    /// SIGTERM (quit) or SIGKILL (force) each, guarded by start time.
    case signalEach([ProcessTarget])
}

/// The outcome of planning a quit at action time.
public enum QuitResolution: Equatable, Sendable {
    case plan(QuitPlan)
    /// The policy refuses the group's primary process.
    case refused
    /// Nothing the user saw is left to quit: the app exited, or its primary PID now belongs to
    /// a different process.
    case gone
}

public enum QuitPlanner {
    /// nil when the policy refuses the group's primary process, or when there is nothing to
    /// signal. See `resolve` for the cases.
    public static func plan(
        for group: ProcessGroup,
        hasRunningApp: Bool,
        members: [ProcessTarget],
        ownUID: UInt32 = getuid(),
        ownPID: Int32 = getpid()
    ) -> QuitPlan? {
        if case .plan(let plan) = resolve(for: group, hasRunningApp: hasRunningApp, members: members,
                                          ownUID: ownUID, ownPID: ownPID) { return plan }
        return nil
    }

    /// `members` are every process of the group (for an app, the live scan; for a `pid:` group,
    /// its own child), each carrying the start time it had when it was read.
    ///
    /// `.terminateApp` (a PID-addressed AppKit terminate) is returned only when the live primary
    /// has the start time the group was built with. A primary that is absent from `members`, or
    /// whose start time differs (PID reuse), or whose scan-time start time is unknown, is never
    /// terminated: its helpers are signalled instead, each guarded by its own start time.
    public static func resolve(
        for group: ProcessGroup,
        hasRunningApp: Bool,
        members: [ProcessTarget],
        ownUID: UInt32 = getuid(),
        ownPID: Int32 = getpid()
    ) -> QuitResolution {
        let primaryChild = group.children.first(where: { $0.pid == group.primaryPID })
        let primary: ProcessTarget
        if let child = primaryChild {
            primary = ProcessTarget(pid: child.pid, startTime: child.startTime, uid: child.uid,
                                    executablePath: child.executablePath, bundleIdentifier: group.bundleIdentifier)
        } else {
            primary = ProcessTarget(pid: group.primaryPID, startTime: group.primaryStartTime, uid: group.uid,
                                    executablePath: group.bundlePath, bundleIdentifier: group.bundleIdentifier)
        }
        guard ProcessActionPolicy.allows(primary, ownUID: ownUID, ownPID: ownPID) else { return .refused }

        let allowed = members.filter { ProcessActionPolicy.allows($0, ownUID: ownUID, ownPID: ownPID) }
        if group.isApp {
            if hasRunningApp {
                let expected = group.primaryStartTime != 0 ? group.primaryStartTime : (primaryChild?.startTime ?? 0)
                let live = members.first(where: { $0.pid == group.primaryPID })
                if let live, expected != 0 {
                    if live.startTime != expected { return .gone }
                    return .plan(.terminateApp(primaryPID: group.primaryPID,
                                               survivors: allowed.filter { $0.pid != group.primaryPID }))
                }
                // Primary gone or unverifiable: helpers only.
                let helpers = allowed.filter { $0.pid != group.primaryPID }
                return helpers.isEmpty ? .gone : .plan(.signalEach(helpers))
            }
            if members.isEmpty { return .gone }
            return allowed.isEmpty ? .refused : .plan(.signalEach(allowed))
        }
        return allowed.isEmpty ? .refused : .plan(.signalEach(allowed))
    }

    /// A single process row (a CLI tool, a network row, an expanded child or a standalone row).
    /// `isRegularApp` says the PID is a running regular app (the UI's `NSRunningApplication`
    /// with a `.regular` activation policy): Quit then asks the app to terminate the way Cmd-Q
    /// does, so it can offer to save, instead of sending SIGTERM.
    public static func plan(
        for process: ProcessStat,
        executablePath: String?,
        isRegularApp: Bool = false,
        ownUID: UInt32 = getuid(),
        ownPID: Int32 = getpid()
    ) -> QuitPlan? {
        let target = ProcessTarget(pid: process.pid, startTime: process.startTime, uid: process.uid,
                                   executablePath: executablePath, bundleIdentifier: nil)
        guard ProcessActionPolicy.allows(target, ownUID: ownUID, ownPID: ownPID) else { return nil }
        if isRegularApp { return .terminateApp(primaryPID: process.pid, survivors: []) }
        return .signalEach([target])
    }

    /// A single process row at action time. An app terminate is planned only when `liveStartTime`
    /// (read now) equals the start time the row was scanned with; otherwise the PID was reused or
    /// the process exited, and nothing is sent. Force Quit always signals (SIGKILL, guarded by the
    /// signaller's own start-time check), never an AppKit terminate.
    public static func resolve(
        for process: ProcessStat,
        executablePath: String?,
        isRegularApp: Bool,
        liveStartTime: UInt64?,
        force: Bool = false,
        ownUID: UInt32 = getuid(),
        ownPID: Int32 = getpid()
    ) -> QuitResolution {
        guard let plan = plan(for: process, executablePath: executablePath, isRegularApp: isRegularApp && !force,
                              ownUID: ownUID, ownPID: ownPID) else { return .refused }
        if case .terminateApp = plan {
            guard process.startTime != 0, liveStartTime == process.startTime else { return .gone }
        }
        return .plan(plan)
    }

    /// The process behind a standalone (`pid:`) group, which Quit treats as a single process row.
    /// nil for an app group.
    public static func standaloneProcess(of group: ProcessGroup) -> ProcessStat? {
        guard !group.isApp else { return nil }
        return group.children.first(where: { $0.pid == group.primaryPID })
    }
}

public enum ProcessGroupMembers {
    /// Every process of ours that runs from `bundlePath`'s helper locations, read now. Does one
    /// libproc read per PID: call it off the main actor, at action time, never per frame.
    public static func live(bundlePath: String, ownUID: UInt32 = getuid()) -> [ProcessTarget] {
        #if os(macOS)
        var result: [ProcessTarget] = []
        for pid in ProcessSampler.listPIDs() {
            guard let identity = ProcessIdentityReader.read(pid: pid), identity.uid == ownUID,
                  let path = identity.path,
                  ProcessAppResolver.helperBundle(forExecutable: path) == bundlePath else { continue }
            result.append(ProcessTarget(pid: pid, startTime: identity.startTime, uid: identity.uid,
                                        executablePath: path, bundleIdentifier: nil))
        }
        return result
        #else
        return []
        #endif
    }
}
