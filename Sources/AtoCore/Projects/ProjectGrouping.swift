import Foundation
#if os(macOS)
import Darwin
#endif

/// A process that may belong to a project: one that listens, or one that shares a process group
/// with it.
public struct ProjectCandidate: Equatable, Sendable {
    public let pid: Int32
    public let pgid: Int32
    public let startTime: UInt64
    public let uid: UInt32
    public let name: String
    public let arguments: [String]
    public let executablePath: String?
    /// Runs from a real app's own helper locations.
    public let isAppHelper: Bool
    /// Current directory; nil when unreadable or `/`.
    public let folder: String?
    /// Marker files in `folder` (`PortStackDetector.candidateFileNames`).
    public let files: Set<String>

    public init(
        pid: Int32, pgid: Int32, startTime: UInt64, uid: UInt32, name: String, arguments: [String] = [],
        executablePath: String? = nil, isAppHelper: Bool = false, folder: String?, files: Set<String> = []
    ) {
        self.pid = pid
        self.pgid = pgid
        self.startTime = startTime
        self.uid = uid
        self.name = name
        self.arguments = arguments
        self.executablePath = executablePath
        self.isAppHelper = isAppHelper
        self.folder = folder
        self.files = files
    }
}

/// Sorts listening ports, the processes started with them and containers into projects.
public enum ProjectGrouping {
    private struct Job: Hashable {
        let pgid: Int32
        let root: String
    }

    /// `ports` already carry their containers (`DockerAPI.match`). Every item returned has passed the
    /// same checks as a port row's Stop button, so whatever a project lists may be stopped.
    public static func list(
        ports: [ListeningPort],
        candidates: [ProjectCandidate],
        containers: [DockerContainer],
        home: String,
        exists: (String) -> Bool,
        ownUID: UInt32 = getuid(),
        ownPID: Int32 = getpid()
    ) -> ProjectList {
        var roots: [String: String?] = [:]
        func root(_ folder: String) -> String? {
            if let known = roots[folder] { return known }
            let found = ProjectRoot.root(of: folder, home: home, exists: exists)
            roots[folder] = .some(found)
            return found
        }

        // The other processes in an agent's, editor's or app's own group are its helpers (language
        // and MCP servers), not the project's, even when one of them listens. A server started from a
        // terminal, or by an agent's shell command, has a group of its own.
        let sessionGroups = Set(candidates.filter { $0.isAppHelper || isSessionTool($0) }.map(\.pgid))

        var members: [(candidate: ProjectCandidate, root: String)] = []
        for candidate in candidates
        where !sessionGroups.contains(candidate.pgid) && mayJoin(candidate, ownUID: ownUID, ownPID: ownPID) {
            if let folder = candidate.folder, let root = root(folder) { members.append((candidate, root)) }
        }

        // A row and its candidate are read moments apart: the start time says it is the same process.
        let portsByPID = Dictionary(
            grouping: ports.filter { $0.container == nil && !DockerAPI.isRuntimeProcess($0.processName) }, by: \.pid
        )
        func listening(_ c: ProjectCandidate) -> [ListeningPort] {
            (portsByPID[c.pid] ?? []).filter { $0.startTime == c.startTime }
        }

        var items: [String: [ProjectItem]] = [:]
        var placed = Set<String>()
        var jobs = Set<Job>()
        for (candidate, root) in members {
            let rows = listening(candidate)
            guard !rows.isEmpty else { continue }
            if candidate.pgid > 1 { jobs.insert(Job(pgid: candidate.pgid, root: root)) }
            placed.formUnion(rows.map(\.id))
            items[root, default: []].append(item(candidate, root: root, ports: rows.map(\.port)))
        }
        for (candidate, root) in members
        where listening(candidate).isEmpty && jobs.contains(Job(pgid: candidate.pgid, root: root)) {
            // Postgres runs one process per connection and task; they end with the one that listens.
            if PortStackDetector.detect(
                processName: candidate.name, executablePath: candidate.executablePath, files: []
            ) == .postgres { continue }
            items[root, default: []].append(item(candidate, root: root, ports: []))
        }

        var containerPorts = Set<UInt16>()
        for container in containers {
            guard let folder = container.composeFolder, let root = root(folder) else { continue }
            let published = Array(Set(container.ports.filter { $0.type == "tcp" }.map(\.publicPort))).sorted()
            containerPorts.formUnion(published)
            items[root, default: []].append(ProjectItem(
                kind: .container(id: container.id), name: container.composeService ?? container.name,
                badge: (container.runtime ?? .docker).displayName, ports: published
            ))
        }

        let names = displayNames(Array(items.keys))
        let projects = items.map { root, found in
            ProjectUsage(id: root, name: names[root] ?? root, items: found.sorted(by: precedes))
        }.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        let other = ports.filter { row in
            if placed.contains(row.id) { return false }
            let isEngineRow = row.container != nil || DockerAPI.isRuntimeProcess(row.processName)
            return !(isEngineRow && containerPorts.contains(row.port))
        }
        return ProjectList(projects: projects, other: other)
    }

    private static func isSessionTool(_ c: ProjectCandidate) -> Bool {
        ProjectToolPolicy.isSessionTool(name: c.name, executablePath: c.executablePath, arguments: c.arguments)
    }

    private static func mayJoin(_ c: ProjectCandidate, ownUID: UInt32, ownPID: Int32) -> Bool {
        guard !c.isAppHelper, !DockerAPI.isRuntimeProcess(c.name),
              !ProcessActionPolicy.isSystemExecutable(c.executablePath),
              !ProjectToolPolicy.isShell(name: c.name, executablePath: c.executablePath, arguments: c.arguments),
              !isSessionTool(c) else { return false }
        let target = ProcessTarget(
            pid: c.pid, startTime: c.startTime, uid: c.uid, executablePath: c.executablePath, bundleIdentifier: nil
        )
        return ProcessActionPolicy.allows(target, ownUID: ownUID, ownPID: ownPID)
    }

    private static func item(_ c: ProjectCandidate, root: String, ports: [UInt16]) -> ProjectItem {
        let stack = PortStackDetector.detect(processName: c.name, executablePath: c.executablePath, files: c.files)
        let script = ProjectToolPolicy.scriptName(
            name: c.name, executablePath: c.executablePath, arguments: c.arguments
        )
        // In a monorepo the package folder (`web`, `api`) says more than `node`. A background
        // process often shares that folder with the server, so its script comes first.
        let package = c.folder.flatMap { $0 == root ? nil : ($0 as NSString).lastPathComponent }
        let name = (ports.isEmpty ? script ?? package : package ?? script) ?? c.name
        let servesPages: Bool
        switch stack {
        case .node, .bun, .vite, .nextjs, .python, .go, .rust: servesPages = true
        case .postgres, .redis, nil: servesPages = false
        }
        return ProjectItem(
            kind: .process(pid: c.pid, startTime: c.startTime, uid: c.uid, executablePath: c.executablePath),
            name: name, badge: stack?.displayName, ports: Array(Set(ports)).sorted(),
            opensInBrowser: servesPages && !ports.isEmpty
        )
    }

    /// Listeners by port, then background items by name.
    private static func precedes(_ a: ProjectItem, _ b: ProjectItem) -> Bool {
        switch (a.ports.first, b.ports.first) {
        case let (x?, y?): return (x, a.id) < (y, b.id)
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return (a.name.lowercased(), a.id) < (b.name.lowercased(), b.id)
        }
    }

    /// The folder's name, with its parent's when two projects share it.
    private static func displayNames(_ roots: [String]) -> [String: String] {
        let byName = Dictionary(grouping: roots) { ($0 as NSString).lastPathComponent }
        var out: [String: String] = [:]
        for (name, sharing) in byName {
            for root in sharing {
                let parent = ((root as NSString).deletingLastPathComponent as NSString).lastPathComponent
                out[root] = sharing.count > 1 && !parent.isEmpty && parent != "/" ? "\(parent)/\(name)" : name
            }
        }
        return out
    }
}
