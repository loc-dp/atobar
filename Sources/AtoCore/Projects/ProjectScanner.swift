import Foundation
#if os(macOS)
import Darwin
#endif

public protocol ProjectScanning: Sendable {
    /// The listeners in `ports` and the processes that share a process group with one of them.
    func candidates(for ports: [ListeningPort]) -> [ProjectCandidate]
}

/// Reads process groups, folders and arguments through libproc and sysctl, for the user's own
/// processes only.
public final class ProjectScanner: ProjectScanning {
    private let folders = PortProjectCache()

    public init() {}

    public func candidates(for ports: [ListeningPort]) -> [ProjectCandidate] {
        let listeners = Set(ports.filter { !DockerAPI.isRuntimeProcess($0.processName) }.map(\.pid))
        guard !listeners.isEmpty else {
            folders.keep([])
            return []
        }
        let uid = getuid()
        var groups: [(pid: Int32, pgid: Int32)] = []
        for pid in ProcessSampler.listPIDs() {
            guard let info = Self.shortInfo(pid: pid), info.pbsi_uid == uid else { continue }
            groups.append((pid, Int32(bitPattern: info.pbsi_pgid)))
        }
        let wanted = Set(groups.filter { listeners.contains($0.pid) && $0.pgid > 1 }.map(\.pgid))
        let out = groups.compactMap { pid, pgid -> ProjectCandidate? in
            guard wanted.contains(pgid), let identity = ProcessIdentityReader.read(pid: pid),
                  identity.uid == uid else { return nil }
            let isHelper = identity.path.flatMap(ProcessAppResolver.helperBundle(forExecutable:)) != nil
            // An app's folder names no project: leave it unread.
            let info = isHelper ? .none : folders.info(pid: pid, startTime: identity.startTime)
            return ProjectCandidate(
                pid: pid, pgid: pgid, startTime: identity.startTime, uid: identity.uid,
                name: Self.name(pid: pid, path: identity.path), arguments: isHelper ? [] : Self.arguments(pid: pid),
                executablePath: identity.path, isAppHelper: isHelper, folder: info.folder, files: info.files
            )
        }
        folders.keep(out.map { ($0.pid, $0.startTime) })
        return out
    }

    private static func shortInfo(pid: Int32) -> proc_bsdshortinfo? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func name(pid: Int32, path: String?) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        let name = String(cString: buffer)
        return name.isEmpty ? path.map { ($0 as NSString).lastPathComponent } ?? "\(pid)" : name
    }

    /// argv through `KERN_PROCARGS2`. Used only to recognise tools and name scripts; never stored.
    static func arguments(pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        return parseArguments(Array(buffer.prefix(size)))
    }

    /// The layout is argc, the executable's path, zero padding, then argc strings (and after them the
    /// environment, which is never read: it can hold secrets).
    static func parseArguments(_ bytes: [UInt8]) -> [String] {
        guard bytes.count > 4 else { return [] }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0 else { return [] }
        var index = 4
        while index < bytes.count, bytes[index] != 0 { index += 1 }
        while index < bytes.count, bytes[index] == 0 { index += 1 }
        var out: [String] = []
        while out.count < Int(count), index < bytes.count {
            let end = bytes[index...].firstIndex(of: 0) ?? bytes.count
            out.append(String(decoding: bytes[index..<end], as: UTF8.self))
            index = end + 1
        }
        return out
    }
}
