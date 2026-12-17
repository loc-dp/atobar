import Foundation
#if os(macOS)
import Darwin
#endif

/// The language or server a listening process looks like. Names are product names: the same in
/// every language.
public enum PortStack: String, Codable, CaseIterable, Equatable, Sendable {
    case node
    case bun
    case vite
    case nextjs
    case python
    case go
    case rust
    case postgres
    case redis

    public var displayName: String {
        switch self {
        case .node: return "Node"
        case .bun: return "Bun"
        case .vite: return "Vite"
        case .nextjs: return "Next.js"
        case .python: return "Python"
        case .go: return "Go"
        case .rust: return "Rust"
        case .postgres: return "Postgres"
        case .redis: return "Redis"
        }
    }
}

/// Maps a process to one `PortStack`, from its name and path and the marker files in its folder.
public enum PortStackDetector {
    /// Marker files looked for in the process's folder; `configNames` also in each extension of
    /// `configExtensions`.
    static let markerFiles = ["bun.lockb", "bun.lock", "pyproject.toml", "go.mod", "Cargo.toml"]
    static let configNames = ["vite.config", "next.config"]
    static let configExtensions = ["ts", "js", "mjs", "cjs", "mts", "cts"]

    /// Every file name `PortProject.read` checks for.
    public static var candidateFileNames: [String] {
        markerFiles + configNames.flatMap { name in configExtensions.map { "\(name).\($0)" } }
    }

    /// `files` holds the names of the marker files present in the process's folder (empty when it
    /// has none or the folder is unknown). Names decide first, then the folder's markers.
    public static func detect(processName: String, executablePath: String?, files: Set<String>) -> PortStack? {
        let name = processName.lowercased()
        let exe = executablePath.map { ($0 as NSString).lastPathComponent.lowercased() } ?? ""
        func named(_ prefix: String) -> Bool { name.hasPrefix(prefix) || exe.hasPrefix(prefix) }
        func hasConfig(_ base: String) -> Bool { files.contains { $0.hasPrefix(base + ".") } }

        if named("postgres") || name == "postmaster" || exe == "postmaster" { return .postgres }
        if named("redis-") { return .redis }
        // Next.js retitles its server process.
        if named("next-server") { return .nextjs }

        let isBun = name == "bun" || exe == "bun"
        let isNode = name == "node" || name == "nodejs" || exe == "node" || exe == "nodejs"
        if isBun || isNode {
            if hasConfig("next.config") { return .nextjs }
            if hasConfig("vite.config") { return .vite }
            // A project managed by Bun whose dev server runs under Node anyway.
            if isBun || files.contains("bun.lockb") || files.contains("bun.lock") { return .bun }
            return .node
        }
        if named("python") { return .python }

        // A compiled binary with an arbitrary name: where it was built, then its folder.
        if let path = executablePath {
            if path.contains("/go-build") { return .go }
            if path.contains("/target/debug/") || path.contains("/target/release/") { return .rust }
        }
        if files.contains("go.mod") { return .go }
        if files.contains("Cargo.toml") { return .rust }
        if files.contains("pyproject.toml") { return .python }
        return nil
    }
}

/// A process's current directory and which marker files sit in it.
public struct PortProjectInfo: Equatable, Sendable {
    /// Full path; nil for `/`, an empty path or an unreadable directory.
    public var folder: String?
    public var files: Set<String>

    public static let none = PortProjectInfo(folder: nil, files: [])

    public init(folder: String?, files: Set<String>) {
        self.folder = folder
        self.files = files
    }
}

public enum PortProject {
    /// `/` is where launchd-style processes and GUI apps sit: it names no project.
    public static func folder(fromCwd cwd: String) -> String? {
        cwd.isEmpty || cwd == "/" ? nil : cwd
    }

    /// Folders where touching a file can raise a macOS "would like to access files" prompt:
    /// Desktop, Documents, Downloads, iCloud Drive and removable or network volumes. Marker files
    /// are not checked there; the folder path itself needs no file access.
    public static func isProtectedLocation(_ path: String, home: String) -> Bool {
        let root = home.hasSuffix("/") ? String(home.dropLast()) : home
        let protected = [
            root + "/Desktop", root + "/Documents", root + "/Downloads",
            root + "/Library/Mobile Documents", "/Volumes",
        ]
        return protected.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Reads `pid`'s current directory (`PROC_PIDVNODEPATHINFO`) and checks it for marker files.
    /// Cheap: one syscall plus a handful of `access` calls, done once per process.
    public static func read(pid: Int32) -> PortProjectInfo {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let got = withUnsafeMutablePointer(to: &info) { proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, $0, size) }
        guard got == size else { return .none }
        let cwd = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard let folder = folder(fromCwd: cwd) else { return .none }
        guard !isProtectedLocation(folder, home: FileManager.default.homeDirectoryForCurrentUser.path) else {
            return PortProjectInfo(folder: folder, files: [])
        }
        let present = PortStackDetector.candidateFileNames.filter { access(folder + "/" + $0, F_OK) == 0 }
        return PortProjectInfo(folder: folder, files: Set(present))
    }
}

/// Remembers what `read` found for each process, so the folder and its marker files are looked up
/// once per (pid, start time). A recycled pid has a different start time and is read again.
public final class PortProjectCache: @unchecked Sendable {
    private struct Key: Hashable {
        let pid: Int32
        let startTime: UInt64
    }

    private let reader: @Sendable (Int32) -> PortProjectInfo
    private let lock = NSLock()
    private var entries: [Key: PortProjectInfo] = [:]

    public init(reader: @escaping @Sendable (Int32) -> PortProjectInfo = { PortProject.read(pid: $0) }) {
        self.reader = reader
    }

    public func info(pid: Int32, startTime: UInt64) -> PortProjectInfo {
        let key = Key(pid: pid, startTime: startTime)
        lock.lock()
        let cached = entries[key]
        lock.unlock()
        if let cached { return cached }
        let fresh = reader(pid)
        lock.lock()
        entries[key] = fresh
        lock.unlock()
        return fresh
    }

    /// Drops processes that are no longer listening.
    public func keep(_ live: [(pid: Int32, startTime: UInt64)]) {
        let keys = Set(live.map { Key(pid: $0.pid, startTime: $0.startTime) })
        lock.lock()
        entries = entries.filter { keys.contains($0.key) }
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }
}

/// One row of the listening-ports card: a scanned listener, or a pinned port nothing listens on.
public struct PortCardEntry: Identifiable, Equatable, Sendable {
    public let port: UInt16
    /// nil: a pinned port with no listener.
    public let row: ListeningPort?
    public let isPinned: Bool

    public var id: String { row?.id ?? "pin:\(port)" }

    public init(port: UInt16, row: ListeningPort?, isPinned: Bool) {
        self.port = port
        self.row = row
        self.isPinned = isPinned
    }
}

public enum PinnedPorts {
    /// Pinned ports first, in the order they were pinned, each with all of its listeners (by pid)
    /// or one not-listening entry; then every other listener by port, then pid.
    public static func merge(scan: [ListeningPort], pinned: [UInt16]) -> [PortCardEntry] {
        let byPort = Dictionary(grouping: scan, by: \.port)
        var seen = Set<UInt16>()
        var out: [PortCardEntry] = []
        for port in pinned where seen.insert(port).inserted {
            let rows = (byPort[port] ?? []).sorted { $0.pid < $1.pid }
            if rows.isEmpty {
                out.append(PortCardEntry(port: port, row: nil, isPinned: true))
            } else {
                out += rows.map { PortCardEntry(port: port, row: $0, isPinned: true) }
            }
        }
        let rest = scan.filter { !seen.contains($0.port) }.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
        return out + rest.map { PortCardEntry(port: $0.port, row: $0, isPinned: false) }
    }

    /// Unpins `port` when pinned, else pins it last.
    public static func toggled(_ pinned: [UInt16], port: UInt16) -> [UInt16] {
        pinned.contains(port) ? pinned.filter { $0 != port } : pinned + [port]
    }
}
