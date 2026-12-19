import Foundation
#if os(macOS)
import Darwin
#endif

/// What became of each item Stop Project was aimed at.
public struct ProjectStopOutcome: Equatable, Sendable {
    public var stopped: [ProjectItem]
    /// Still running, or the request failed.
    public var remaining: [ProjectItem]

    public init(stopped: [ProjectItem] = [], remaining: [ProjectItem] = []) {
        self.stopped = stopped
        self.remaining = remaining
    }
}

/// Stops exactly the items it is given. Processes go first, so a server can close its database
/// connections before the database's container stops.
public struct ProjectStopper: Sendable {
    /// How long processes get to end after SIGTERM, as on a port row.
    static let graceMilliseconds = 3_000
    private static let stepMilliseconds = 100

    private let signaller: ProcessSignaller
    private let stopContainer: @Sendable (String) async -> Bool
    private let killContainer: @Sendable (String) async -> Bool
    private let pause: @Sendable (_ milliseconds: Int) async -> Void

    public init(
        signaller: ProcessSignaller = ProcessSignaller(),
        stopContainer: @escaping @Sendable (String) async -> Bool,
        killContainer: @escaping @Sendable (String) async -> Bool,
        pause: @escaping @Sendable (_ milliseconds: Int) async -> Void = {
            try? await Task.sleep(nanoseconds: UInt64($0) * 1_000_000)
        }
    ) {
        self.signaller = signaller
        self.stopContainer = stopContainer
        self.killContainer = killContainer
        self.pause = pause
    }

    public init(docker: DockerClient) {
        self.init(
            stopContainer: { await docker.stop(containerID: $0) },
            killContainer: { await docker.kill(containerID: $0) }
        )
    }

    /// Whether a process ended on its own since. Always false for a container: only the engine knows.
    public func hasEnded(_ item: ProjectItem) -> Bool {
        guard case .process(let pid, let startTime, let uid, let path) = item.kind else { return false }
        return !signaller.isAlive(ProcessTarget(
            pid: pid, startTime: startTime, uid: uid, executablePath: path, bundleIdentifier: nil
        ))
    }

    /// SIGTERM and the engine's own stop. Never escalates: what is left is reported.
    public func stop(_ items: [ProjectItem]) async -> ProjectStopOutcome {
        await run(items, signal: SIGTERM, container: stopContainer)
    }

    /// SIGKILL and the engine's kill, for what `stop` left.
    public func force(_ items: [ProjectItem]) async -> ProjectStopOutcome {
        await run(items, signal: SIGKILL, container: killContainer)
    }

    private func run(
        _ items: [ProjectItem], signal: Int32, container: @escaping @Sendable (String) async -> Bool
    ) async -> ProjectStopOutcome {
        var ended = Set<String>()
        var waiting: [(id: String, target: ProcessTarget)] = []
        for item in items {
            guard case .process(let pid, let startTime, let uid, let path) = item.kind else { continue }
            let target = ProcessTarget(
                pid: pid, startTime: startTime, uid: uid, executablePath: path, bundleIdentifier: nil
            )
            switch signaller.signal(signal, to: target) {
            case .sent: waiting.append((item.id, target))
            // The process the user saw has already ended.
            case .gone, .replaced: ended.insert(item.id)
            case .failed: break
            }
        }
        var waited = 0
        while true {
            waiting.removeAll { entry in
                guard !signaller.isAlive(entry.target) else { return false }
                ended.insert(entry.id)
                return true
            }
            if waiting.isEmpty || waited >= Self.graceMilliseconds { break }
            await pause(Self.stepMilliseconds)
            waited += Self.stepMilliseconds
        }

        await withTaskGroup(of: (String, Bool).self) { group in
            for item in items {
                guard case .container(let id) = item.kind else { continue }
                let itemID = item.id
                group.addTask { (itemID, await container(id)) }
            }
            for await (id, ok) in group where ok { ended.insert(id) }
        }
        return ProjectStopOutcome(
            stopped: items.filter { ended.contains($0.id) }, remaining: items.filter { !ended.contains($0.id) }
        )
    }
}
