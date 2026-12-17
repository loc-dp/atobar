import Foundation
#if os(macOS)
import Darwin
#endif

/// What Stop does on a listening-port row.
public enum StopKind: Equatable, Sendable {
    case container(id: String)
    case process(ProcessTarget)
}

/// Decides which listening-port rows may be stopped, and how.
public enum ListeningPortPolicy {
    /// nil means the row has no Stop button. The process target is built from the scan-time
    /// fields only, so the signaller's start-time guard compares against what the user saw.
    public static func stopKind(
        for row: ListeningPort,
        ownUID: UInt32 = getuid(),
        ownPID: Int32 = getpid()
    ) -> StopKind? {
        // 1. A matched container is stopped through Docker, never by signalling its host process.
        if let container = row.container { return .container(id: container.id) }
        // 2. An unmatched engine row is the container engine itself (Docker Desktop, OrbStack, ...).
        if DockerAPI.isRuntimeProcess(row.processName) { return nil }
        // 3. Helpers belong to an app; quitting the app is the right action, not Stop.
        if row.isAppHelper { return nil }
        // 4. OS-provided executables.
        if ProcessActionPolicy.isSystemExecutable(row.executablePath) { return nil }
        // 5. Own process, other users, low pids, protected apps.
        let target = ProcessTarget(
            pid: row.pid, startTime: row.startTime, uid: row.uid,
            executablePath: row.executablePath, bundleIdentifier: nil
        )
        guard ProcessActionPolicy.allows(target, ownUID: ownUID, ownPID: ownPID) else { return nil }
        // 6.
        return .process(target)
    }
}
