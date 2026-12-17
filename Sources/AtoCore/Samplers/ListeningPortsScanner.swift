import Foundation
#if os(macOS)
import Darwin
#endif

/// One listening TCP socket as read from the kernel, before processes are resolved.
public struct RawListener: Equatable, Sendable {
    public let pid: Int32
    public let port: UInt16
    public let address: String
    public let isIPv6: Bool

    public init(pid: Int32, port: UInt16, address: String, isIPv6: Bool) {
        self.pid = pid
        self.port = port
        self.address = address
        self.isIPv6 = isIPv6
    }
}

/// Pure logic behind `ListeningPortsScanner`.
public enum ListeningPortMath {
    /// libproc stores the port in network byte order in the low 16 bits of an Int32.
    public static func hostPort(fromNetworkOrder raw: Int32) -> UInt16 {
        UInt16(bigEndian: UInt16(truncatingIfNeeded: raw))
    }

    public static func scope(forAddress address: String) -> BindScope {
        switch address {
        case "::1": return .localhost
        case "0.0.0.0", "::": return .all
        default: return address.hasPrefix("127.") ? .localhost : .specific(address)
        }
    }

    /// One row per (pid, port): a dual-stack listener appears as an IPv4 and an IPv6 socket, and the
    /// widest scope wins. Listeners whose process is gone are dropped. Sorted by port, then pid.
    public static func merge(
        _ raw: [RawListener],
        identity: (Int32) -> (name: String, ProcessIdentity)?
    ) -> [ListeningPort] {
        struct Key: Hashable { let pid: Int32; let port: UInt16 }
        var widest: [Key: BindScope] = [:]
        for listener in raw {
            let scope = scope(forAddress: listener.address)
            let key = Key(pid: listener.pid, port: listener.port)
            if let existing = widest[key], rank(existing) >= rank(scope) { continue }
            widest[key] = scope
        }

        var identities: [Int32: (name: String, ProcessIdentity)?] = [:]
        var rows: [ListeningPort] = []
        for (key, scope) in widest {
            if identities[key.pid] == nil { identities[key.pid] = .some(identity(key.pid)) }
            guard let resolved = identities[key.pid] ?? nil else { continue }
            let path = resolved.1.path
            rows.append(ListeningPort(
                port: key.port,
                pid: key.pid,
                processName: resolved.name,
                startTime: resolved.1.startTime,
                uid: resolved.1.uid,
                executablePath: path,
                scope: scope,
                appBundlePath: path.flatMap(ProcessAppResolver.outermostBundle(forExecutable:)),
                isAppHelper: path.flatMap(ProcessAppResolver.helperBundle(forExecutable:)) != nil
            ))
        }
        return rows.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }

    /// Adds the project folder and stack badge. Apps and their helpers are skipped: their folder
    /// names no project. Forgets processes that no longer listen.
    public static func annotate(_ rows: [ListeningPort], cache: PortProjectCache) -> [ListeningPort] {
        let out = rows.map { row -> ListeningPort in
            guard row.appBundlePath == nil, !row.isAppHelper else { return row }
            let info = cache.info(pid: row.pid, startTime: row.startTime)
            var row = row
            row.projectFolder = info.folder
            row.stack = PortStackDetector.detect(
                processName: row.processName, executablePath: row.executablePath, files: info.files
            )
            return row
        }
        cache.keep(rows.map { ($0.pid, $0.startTime) })
        return out
    }

    private static func rank(_ scope: BindScope) -> Int {
        switch scope {
        case .localhost: return 0
        case .specific: return 1
        case .all: return 2
        }
    }
}

public protocol ListeningPortsScanning: Sendable {
    func scan() -> [ListeningPort]
}

/// Lists the current user's listening TCP sockets through libproc, without root.
public final class ListeningPortsScanner: ListeningPortsScanning {
    private let projects = PortProjectCache()

    public init() {}

    public func scan() -> [ListeningPort] {
        let uid = getuid()
        var raw: [RawListener] = []
        for pid in ProcessSampler.listPIDs() {
            var bsd = proc_bsdshortinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &bsd, bsdSize) == bsdSize,
                  bsd.pbsi_uid == uid else { continue }
            raw += Self.listeners(pid: pid)
        }
        let rows = ListeningPortMath.merge(raw) { pid in
            guard let identity = ProcessIdentityReader.read(pid: pid), identity.uid == uid else { return nil }
            return (Self.name(pid: pid, path: identity.path), identity)
        }
        return ListeningPortMath.annotate(rows, cache: projects)
    }

    private static func listeners(pid: Int32) -> [RawListener] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.size
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return [] }

        var out: [RawListener] = []
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let ini = tcp.tcpsi_ini
            let isIPv4 = ini.insi_vflag & UInt8(INI_IPV4) != 0
            var address = ini.insi_laddr
            guard let text = isIPv4
                ? format(&address.ina_46.i46a_addr4, family: AF_INET)
                : format(&address.ina_6, family: AF_INET6) else { continue }
            out.append(RawListener(
                pid: pid,
                port: ListeningPortMath.hostPort(fromNetworkOrder: ini.insi_lport),
                address: text,
                isIPv6: !isIPv4
            ))
        }
        return out
    }

    /// `address` is always a plain C address struct (`in_addr` or `in6_addr`).
    private static func format<T>(_ address: inout T, family: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = withUnsafeBytes(of: &address) { raw in
            inet_ntop(family, raw.baseAddress, &buffer, socklen_t(buffer.count)) != nil
        }
        return ok ? String(cString: buffer) : nil
    }

    private static func name(pid: Int32, path: String?) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &buffer, UInt32(buffer.count)) > 0 {
            let name = String(cString: buffer)
            if !name.isEmpty { return name }
        }
        return path.map { ($0 as NSString).lastPathComponent } ?? "pid \(pid)"
    }
}
