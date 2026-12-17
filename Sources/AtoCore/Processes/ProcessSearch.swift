import Foundation

/// Matches for one search of the process lists, already sorted by each list's metric and
/// trimmed. Built on the sampler queue from the full group list, which is dropped afterwards.
public struct ProcessSearchResult: Codable, Equatable, Sendable {
    /// The normalized query these rows answer, so the UI can tell a stale result from a current one.
    public var query: String
    /// Matching groups by CPU, with children by CPU.
    public var cpu: [ProcessGroup]
    /// Matching groups by memory footprint, with children by footprint.
    public var memory: [ProcessGroup]
    /// Groups that matched, before the lists were capped at `ProcessSearch.maxResults`.
    public var totalMatches: Int

    public init(query: String, cpu: [ProcessGroup], memory: [ProcessGroup], totalMatches: Int? = nil) {
        self.query = query
        self.cpu = cpu
        self.memory = memory
        self.totalMatches = totalMatches ?? max(cpu.count, memory.count)
    }
}

/// Searching the sampled process groups from the CPU and Memory popovers.
public enum ProcessSearch {
    /// Most groups returned per list.
    public static let maxResults = 20

    /// The query without surrounding whitespace; empty means no search.
    public static func normalize(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when `stat`'s name contains the query (case-insensitive) or its PID equals the
    /// query as a number. An empty query matches nothing.
    public static func matches(_ stat: ProcessStat, query: String) -> Bool {
        let q = normalize(query)
        guard !q.isEmpty else { return false }
        if stat.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil { return true }
        return Int32(q) == stat.pid
    }

    /// True when the app or process name, any member's name, or any member's PID (exact number)
    /// matches the query. An empty query matches nothing.
    public static func matches(_ group: ProcessGroup, query: String) -> Bool {
        let q = normalize(query)
        guard !q.isEmpty else { return false }
        if group.displayName.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil { return true }
        if let pid = Int32(q), group.primaryPID == pid { return true }
        return group.children.contains { matches($0, query: q) }
    }

    /// Matches among `groups` by CPU and by memory; nil for an empty query. Children are ordered
    /// matching ones first, then by the list's metric, at most `ProcessGrouping.maxChildren`.
    public static func results(groups: [ProcessGroup], query: String) -> ProcessSearchResult? {
        let q = normalize(query)
        guard !q.isEmpty else { return nil }
        let hits = groups.filter { matches($0, query: q) }

        func ranked(
            metric: (ProcessGroup) -> Double,
            childMetric: @escaping (ProcessStat) -> Double
        ) -> [ProcessGroup] {
            hits
                .sorted { a, b in
                    let (x, y) = (metric(a), metric(b))
                    return x != y ? x > y : a.id < b.id
                }
                .prefix(maxResults)
                .map { group in
                    guard group.children.count > 1 else { return group }
                    let sorted = group.children
                        .sorted { a, b in
                            let (ma, mb) = (matches(a, query: q), matches(b, query: q))
                            if ma != mb { return ma }
                            let (x, y) = (childMetric(a), childMetric(b))
                            return x != y ? x > y : a.pid < b.pid
                        }
                        .prefix(ProcessGrouping.maxChildren)
                    return group.withChildren(Array(sorted))
                }
        }

        return ProcessSearchResult(
            query: q,
            cpu: ranked(metric: { $0.cpuPercent }, childMetric: { $0.cpuPercent }),
            memory: ranked(metric: { Double($0.memoryBytes) }, childMetric: { Double($0.memoryBytes) }),
            totalMatches: hits.count
        )
    }
}
