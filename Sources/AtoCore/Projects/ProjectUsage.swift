import Foundation

/// One thing a project runs: a process or a container. Only what Stop Project may stop is an item.
public struct ProjectItem: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: Codable, Equatable, Sendable {
        /// Pinned by the scan-time start time, so a reused pid is never signalled.
        case process(pid: Int32, startTime: UInt64, uid: UInt32, executablePath: String?)
        case container(id: String)
    }

    public let kind: Kind
    public let name: String
    /// The stack or container engine, as on the port rows.
    public let badge: String?
    /// Sorted; empty for something that runs in the background.
    public let ports: [UInt16]
    /// The stack serves web pages, so its first port is worth opening.
    public let opensInBrowser: Bool
    /// nil until measured.
    public var memoryBytes: UInt64?
    /// Percent of one core, like the CPU popover's list. nil until measured, and for containers.
    public var cpuPercent: Double?

    public var id: String {
        switch kind {
        case .process(let pid, let startTime, _, _): return "pid:\(pid):\(startTime)"
        case .container(let id): return "container:\(id)"
        }
    }

    public var isContainer: Bool {
        if case .container = kind { return true }
        return false
    }

    public init(
        kind: Kind, name: String, badge: String? = nil, ports: [UInt16] = [], opensInBrowser: Bool = false,
        memoryBytes: UInt64? = nil, cpuPercent: Double? = nil
    ) {
        self.kind = kind
        self.name = name
        self.badge = badge
        self.ports = ports
        self.opensInBrowser = opensInBrowser
        self.memoryBytes = memoryBytes
        self.cpuPercent = cpuPercent
    }
}

/// A project folder and everything found running for it.
public struct ProjectUsage: Identifiable, Codable, Equatable, Sendable {
    /// Full path of the project's folder.
    public let id: String
    public let name: String
    public var items: [ProjectItem]

    public init(id: String, name: String, items: [ProjectItem]) {
        self.id = id
        self.name = name
        self.items = items
    }

    public var ports: [UInt16] { Array(Set(items.flatMap(\.ports))).sorted() }
    public var containerCount: Int { items.filter(\.isContainer).count }
    public var processCount: Int { items.count - containerCount }
    public var backgroundCount: Int { items.filter(\.ports.isEmpty).count }
    public var browserPort: UInt16? { items.filter(\.opensInBrowser).flatMap(\.ports).min() }

    /// Sum of what is measured; nil while nothing is.
    public var memoryBytes: UInt64? {
        let known = items.compactMap(\.memoryBytes)
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    public var cpuPercent: Double? {
        let known = items.compactMap(\.cpuPercent)
        return known.isEmpty ? nil : known.reduce(0, +)
    }
}

/// The ports card's Projects view.
public struct ProjectList: Codable, Equatable, Sendable {
    public var projects: [ProjectUsage]
    /// Listening ports that belong to no project.
    public var other: [ListeningPort]

    public init(projects: [ProjectUsage] = [], other: [ListeningPort] = []) {
        self.projects = projects
        self.other = other
    }

    public var containerIDs: [String] {
        projects.flatMap(\.items).compactMap { item in
            if case .container(let id) = item.kind { return id }
            return nil
        }
    }

    /// The list with memory and CPU filled in. A process or container without a reading keeps nil.
    public func applying(rates: [Int32: ProcessRates], containerMemory: [String: UInt64]) -> ProjectList {
        var out = self
        for p in out.projects.indices {
            for i in out.projects[p].items.indices {
                switch out.projects[p].items[i].kind {
                case .process(let pid, _, _, _):
                    out.projects[p].items[i].memoryBytes = rates[pid]?.footprintBytes
                    out.projects[p].items[i].cpuPercent = rates[pid]?.cpuPercent
                case .container(let id):
                    out.projects[p].items[i].memoryBytes = containerMemory[id]
                }
            }
        }
        return out
    }
}
