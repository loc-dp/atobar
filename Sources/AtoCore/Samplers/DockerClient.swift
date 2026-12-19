import Foundation
import Network

public struct DockerPortMapping: Equatable, Sendable {
    public let publicPort: UInt16
    public let ip: String?
    public let type: String

    public init(publicPort: UInt16, ip: String?, type: String) {
        self.publicPort = publicPort
        self.ip = ip
        self.type = type
    }
}

/// The container engine behind a Docker-compatible socket. All of them speak the Docker Engine
/// API, so one client serves them; the case only decides the badge.
public enum ContainerRuntime: String, Codable, CaseIterable, Equatable, Sendable {
    case docker
    case orbstack
    case colima
    case rancher
    case podman

    /// Colima and Rancher Desktop both forward ports through Lima's `limactl`, so a row owned by
    /// that process cannot tell them apart: they count as one family.
    var family: ContainerRuntime {
        self == .rancher ? .colima : self
    }

    /// Product names: the same in every language.
    public var displayName: String {
        switch self {
        case .docker: return "Docker"
        case .orbstack: return "OrbStack"
        case .colima: return "Colima"
        case .rancher: return "Rancher"
        case .podman: return "Podman"
        }
    }
}

public struct DockerContainer: Equatable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    public let ports: [DockerPortMapping]
    /// The engine's own status line (`Up 3 hours`, `Up 2 minutes (healthy)`), as the API words it.
    public let status: String?
    /// Which engine answered; set by the client when it fetches the list.
    public var runtime: ContainerRuntime?
    /// The folder Docker Compose was run in; nil for a container started another way.
    public let composeFolder: String?
    /// The container's name in the Compose file: `db` for `shop-db-1`.
    public let composeService: String?

    public init(
        id: String, name: String, image: String, ports: [DockerPortMapping],
        status: String? = nil, runtime: ContainerRuntime? = nil, composeFolder: String? = nil,
        composeService: String? = nil
    ) {
        self.composeService = composeService
        self.composeFolder = composeFolder
        self.id = id
        self.name = name
        self.image = image
        self.ports = ports
        self.status = status
        self.runtime = runtime
    }
}

public protocol DockerTransport: Sendable {
    /// One HTTP/1.0 request over the socket; nil on connect failure or timeout.
    func request(method: String, path: String, timeout: TimeInterval) async -> (status: Int, body: Data)?
    /// The engine behind the socket that last answered; nil when unknown or not answering.
    var runtime: ContainerRuntime? { get }
    /// `request`, plus the engine of the socket that produced this very reply (not whichever
    /// socket is current by the time the caller looks).
    func requestWithRuntime(method: String, path: String, timeout: TimeInterval) async -> (reply: (status: Int, body: Data), runtime: ContainerRuntime?)?
}

public extension DockerTransport {
    var runtime: ContainerRuntime? { nil }

    func requestWithRuntime(method: String, path: String, timeout: TimeInterval) async -> (reply: (status: Int, body: Data), runtime: ContainerRuntime?)? {
        guard let reply = await request(method: method, path: path, timeout: timeout) else { return nil }
        return (reply, runtime)
    }
}

/// Talks HTTP/1.0 to the Docker Engine over its Unix socket. HTTP/1.0 means no chunked encoding
/// and the server closes the connection at the end, so the body is "everything until EOF".
public struct UnixSocketTransport: DockerTransport {
    static let maxResponseBytes = 4 * 1024 * 1024

    private let pathProvider: @Sendable () -> String?

    public init(socketPath: String) {
        self.pathProvider = { socketPath }
    }

    /// The path is resolved on every request, so Docker Desktop starting after the app is found.
    public init(pathProvider: @escaping @Sendable () -> String?) {
        self.pathProvider = pathProvider
    }

    public func request(method: String, path: String, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        let payload = Data("\(method) \(path) HTTP/1.0\r\nHost: docker\r\nContent-Length: 0\r\n\r\n".utf8)
        guard let socketPath = pathProvider() else { return nil }
        return await withCheckedContinuation { continuation in
            UnixSocketExchange(socketPath: socketPath, payload: payload, timeout: timeout, continuation: continuation).start()
        }
    }
}

/// One request/response on one connection. Every callback runs on `queue`, so the state needs no
/// lock, and `finish` resumes the continuation exactly once.
private final class UnixSocketExchange: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.atolab.bar.docker.socket", qos: .utility)
    private let connection: NWConnection
    private let payload: Data
    private let timeout: TimeInterval
    private var continuation: CheckedContinuation<(status: Int, body: Data)?, Never>?
    private var buffer = Data()
    private var receiving = false

    init(
        socketPath: String,
        payload: Data,
        timeout: TimeInterval,
        continuation: CheckedContinuation<(status: Int, body: Data)?, Never>
    ) {
        self.connection = NWConnection(to: .unix(path: socketPath), using: .tcp)
        self.payload = payload
        self.timeout = timeout
        self.continuation = continuation
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                send()
            case .waiting, .failed, .cancelled:
                // `.waiting` is a connect that cannot complete now (no socket, refused). The server
                // closing after its reply also surfaces as `.failed` (ENETDOWN) while received data
                // is still queued: with a receive pending, that receive delivers the rest and then
                // ends the exchange (the timeout is the backstop). Before the connection was ready
                // nothing will, so the exchange ends here.
                if !receiving { finish(nil) }
            default:
                break
            }
        }
        queue.asyncAfter(deadline: .now() + timeout) { [self] in finish(nil) }
        connection.start(queue: queue)
    }

    private func send() {
        connection.send(content: payload, contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [self] error in
            if error != nil { finish(nil) } else { receive() }
        })
    }

    private func receive() {
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
            guard continuation != nil else { return }
            if let data { buffer.append(data) }
            if buffer.count > UnixSocketTransport.maxResponseBytes {
                finish(nil)
            } else if error != nil || isComplete {
                // EOF ends the body; after an error, what arrived is all there is (the status line
                // is enough for stop and kill, and a cut-off list fails to parse).
                finish(DockerAPI.parseHTTPResponse(buffer))
            } else {
                receive()
            }
        }
    }

    private func finish(_ result: (status: Int, body: Data)?) {
        guard let continuation else { return }
        self.continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: result)
    }
}

public enum DockerAPI {
    private struct WireContainer: Decodable {
        struct WirePort: Decodable {
            let ip: String?
            let publicPort: UInt16?
            let type: String?
            enum CodingKeys: String, CodingKey {
                case ip = "IP"
                case publicPort = "PublicPort"
                case type = "Type"
            }
        }

        let id: String
        let names: [String]?
        let image: String?
        let ports: [WirePort]?
        let status: String?
        let labels: [String: String]?
        enum CodingKeys: String, CodingKey {
            case labels = "Labels"
            case id = "Id"
            case names = "Names"
            case image = "Image"
            case ports = "Ports"
            case status = "Status"
        }
    }

    /// Ports with no `PublicPort` (exposed, not published) are not mappings and are dropped.
    public static func parseContainers(_ data: Data) throws -> [DockerContainer] {
        try JSONDecoder().decode([WireContainer].self, from: data).map { wire in
            let raw = wire.names?.first ?? wire.id
            let name = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
            let mappings = (wire.ports ?? []).compactMap { port -> DockerPortMapping? in
                guard let publicPort = port.publicPort else { return nil }
                return DockerPortMapping(publicPort: publicPort, ip: port.ip, type: port.type ?? "tcp")
            }
            let status = wire.status.flatMap { $0.isEmpty ? nil : $0 }
            let folder = wire.labels?["com.docker.compose.project.working_dir"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            return DockerContainer(
                id: wire.id, name: name, image: wire.image ?? "", ports: mappings, status: status,
                composeFolder: folder, composeService: wire.labels?["com.docker.compose.service"]
            )
        }
    }

    private struct WireStats: Decodable {
        struct Memory: Decodable {
            let usage: UInt64?
            let stats: [String: UInt64]?
        }

        let memory: Memory?
        enum CodingKeys: String, CodingKey { case memory = "memory_stats" }
    }

    /// The memory `docker stats` shows: usage without the file cache, whose key depends on the cgroup
    /// version. nil when the engine gave none.
    public static func parseMemory(_ data: Data) -> UInt64? {
        guard let memory = try? JSONDecoder().decode(WireStats.self, from: data).memory,
              let usage = memory.usage, usage > 0 else { return nil }
        let cache = memory.stats?["total_inactive_file"] ?? memory.stats?["inactive_file"] ?? 0
        return cache < usage ? usage - cache : usage
    }

    public static func parseHTTPResponse(_ raw: Data) -> (status: Int, body: Data)? {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = raw.range(of: separator) else { return nil }
        let head = String(decoding: raw[raw.startIndex..<end.lowerBound], as: UTF8.self)
        let statusLine = head.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else { return nil }
        return (status, Data(raw[end.upperBound...]))
    }

    /// The engine a helper process belongs to, from its name; nil for any other process. These are
    /// the processes that own a published port on the host while the container runs in a VM.
    public static func runtime(forProcessName name: String) -> ContainerRuntime? {
        let lower = name.lowercased()
        if lower.hasPrefix("com.docker") { return .docker }
        if lower.contains("orbstack") { return .orbstack }
        if lower.contains("rancher") { return .rancher }
        if lower.contains("colima") || lower.hasPrefix("limactl") { return .colima }
        if lower.contains("podman") || lower.hasPrefix("gvproxy") || lower.hasPrefix("vfkit") { return .podman }
        return nil
    }

    /// Whether a row's process is a container engine's helper rather than the program behind it.
    public static func isRuntimeProcess(_ name: String) -> Bool {
        runtime(forProcessName: name) != nil
    }

    /// Only an engine's helper process (`com.docker.backend`, `OrbStack Helper`, `limactl`, ...)
    /// owns a published port; a row is named when exactly one container publishes that TCP port.
    /// When several do (on different host IPs), the row could be any of them: it keeps the process
    /// name and gets no container Stop.
    public static func match(_ ports: [ListeningPort], containers: [DockerContainer]) -> [ListeningPort] {
        ports.map { row in
            guard let hint = runtime(forProcessName: row.processName) else { return row }
            let hits = containers.filter { container in
                container.ports.contains { $0.type == "tcp" && $0.publicPort == row.port }
            }
            guard hits.count == 1, let hit = hits.first else { return row }
            // Two engines can run at once, and the list comes from one of them. A row owned by the
            // other engine's helper must not be named after (or stop) this engine's container.
            if let answered = hit.runtime, answered.family != hint.family { return row }
            var named = row
            named.container = DockerContainerRef(
                id: hit.id, name: hit.name, image: hit.image,
                runtime: hit.runtime ?? hint, status: hit.status
            )
            return named
        }
    }

    // MARK: Socket discovery

    /// A socket that may hold a container engine, with the engine it belongs to.
    public struct SocketCandidate: Equatable, Sendable {
        public let path: String
        public let runtime: ContainerRuntime

        public init(path: String, runtime: ContainerRuntime) {
            self.path = path
            self.runtime = runtime
        }
    }

    /// Which engine a socket path belongs to, from where it lives.
    public static func runtime(forSocketPath path: String) -> ContainerRuntime {
        let lower = path.lowercased()
        if lower.contains("/.orbstack/") { return .orbstack }
        if lower.contains("/.colima/") { return .colima }
        if lower.contains("/.rd/") { return .rancher }
        if lower.contains("podman") { return .podman }
        return .docker
    }

    /// Sockets worth asking, best first: `DOCKER_HOST` (a `unix://` path), OrbStack, Colima
    /// (`default`, then other profiles), Rancher Desktop, Podman, Docker Desktop, `/var/run`.
    /// Only sockets that exist are returned; whether one answers is the transport's question.
    /// Pure: the file system comes in through `exists` and `subdirectories`.
    public static func socketCandidates(
        environment: [String: String],
        home: String,
        tmpDir: String,
        exists: (String) -> Bool,
        subdirectories: (String) -> [String]
    ) -> [SocketCandidate] {
        let home = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
        let tmp = tmpDir.hasSuffix("/") ? String(tmpDir.dropLast()) : tmpDir
        var all: [SocketCandidate] = []

        if let host = environment["DOCKER_HOST"], host.hasPrefix("unix://") {
            let path = String(host.dropFirst("unix://".count))
            if path.hasPrefix("/") { all.append(SocketCandidate(path: path, runtime: runtime(forSocketPath: path))) }
        }
        all.append(SocketCandidate(path: home + "/.orbstack/run/docker.sock", runtime: .orbstack))
        all.append(SocketCandidate(path: home + "/.colima/default/docker.sock", runtime: .colima))
        for profile in subdirectories(home + "/.colima").sorted() where profile != "default" {
            all.append(SocketCandidate(path: "\(home)/.colima/\(profile)/docker.sock", runtime: .colima))
        }
        all.append(SocketCandidate(path: home + "/.rd/docker.sock", runtime: .rancher))
        all.append(SocketCandidate(path: tmp + "/podman/podman-machine-default-api.sock", runtime: .podman))
        all.append(SocketCandidate(path: home + "/.local/share/containers/podman/machine/podman.sock", runtime: .podman))
        all.append(SocketCandidate(path: home + "/.docker/run/docker.sock", runtime: .docker))
        all.append(SocketCandidate(path: "/var/run/docker.sock", runtime: .docker))

        var seen = Set<String>()
        return all.filter { exists($0.path) && seen.insert($0.path).inserted }
    }

    /// `socketCandidates` against this Mac. `DOCKER_HOST` is usually unset for an app started from
    /// Finder, so nothing depends on it.
    public static func currentSocketCandidates() -> [SocketCandidate] {
        let fm = FileManager.default
        return socketCandidates(
            environment: ProcessInfo.processInfo.environment,
            home: NSHomeDirectory(),
            tmpDir: NSTemporaryDirectory(),
            exists: { fm.fileExists(atPath: $0) },
            subdirectories: { dir in
                ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { name in
                    var isDirectory: ObjCBool = false
                    return fm.fileExists(atPath: dir + "/" + name, isDirectory: &isDirectory) && isDirectory.boolValue
                }
            }
        )
    }

    public static var defaultSocketPath: String? {
        currentSocketCandidates().first?.path
    }
}

/// Finds the first socket that exists and answers (`GET /_ping` returns 200), then keeps using it
/// for the list, Stop and Kill. When it stops answering it is forgotten and the next request looks
/// again, so an engine started after the app is found.
public final class DockerSocketTransport: DockerTransport, @unchecked Sendable {
    public typealias Exchange = @Sendable (_ socketPath: String, _ method: String, _ path: String, _ timeout: TimeInterval) async -> (status: Int, body: Data)?

    private let candidates: @Sendable () -> [DockerAPI.SocketCandidate]
    private let exchange: Exchange
    private let lock = NSLock()
    private var current: DockerAPI.SocketCandidate?

    public init(
        candidates: @escaping @Sendable () -> [DockerAPI.SocketCandidate] = { DockerAPI.currentSocketCandidates() },
        exchange: @escaping Exchange = { socketPath, method, path, timeout in
            await UnixSocketTransport(socketPath: socketPath).request(method: method, path: path, timeout: timeout)
        }
    ) {
        self.candidates = candidates
        self.exchange = exchange
    }

    public var runtime: ContainerRuntime? { lock.withLock { current?.runtime } }

    public func request(method: String, path: String, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        await requestWithRuntime(method: method, path: path, timeout: timeout)?.reply
    }

    public func requestWithRuntime(method: String, path: String, timeout: TimeInterval) async -> (reply: (status: Int, body: Data), runtime: ContainerRuntime?)? {
        if let known = lock.withLock({ current }) {
            if let reply = await exchange(known.path, method, path, timeout) { return (reply, known.runtime) }
            forget(known)
            return nil
        }
        for candidate in candidates() {
            guard let ping = await exchange(candidate.path, "GET", "/_ping", 1), ping.status == 200 else { continue }
            lock.withLock { current = candidate }
            guard let reply = await exchange(candidate.path, method, path, timeout) else {
                forget(candidate)
                return nil
            }
            return (reply, candidate.runtime)
        }
        return nil
    }

    private func forget(_ candidate: DockerAPI.SocketCandidate) {
        lock.withLock { if current == candidate { current = nil } }
    }
}

public final class DockerClient: @unchecked Sendable {
    private static let cacheLifetime: TimeInterval = 10
    /// The engine answers a stop only once the container ended: 10 s by default, longer when a Compose
    /// file sets `stop_grace_period`.
    private static let stopTimeout: TimeInterval = 45
    private static let killTimeout: TimeInterval = 15
    private static let statsTimeout: TimeInterval = 3

    private let transport: DockerTransport?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: [DockerContainer] = []
    private var fetchedAt: Date?
    private var inFlight: Task<Void, Never>?
    private var cachedMemory: [String: UInt64] = [:]
    private var memoryIDs: Set<String> = []
    private var memoryFetchedAt: Date?
    private var memoryInFlight = false

    public init(transport: DockerTransport?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.now = now
    }

    /// Cached containers; starts a background refresh when the cache is older than 10 s. Never blocks.
    public func containers() -> [DockerContainer] {
        guard transport != nil else { return [] }
        lock.lock()
        let stale = fetchedAt.map { now().timeIntervalSince($0) >= Self.cacheLifetime } ?? true
        let result = cached
        lock.unlock()
        if stale { _ = startRefresh() }
        return result
    }

    /// Fetches the container list now and updates the cache; joins a refresh that is already running.
    public func refresh() async {
        await startRefresh()?.value
    }

    /// Last known memory of `ids`; asks the engine again in the background when that is older than 10 s
    /// or the set changed. Never blocks.
    public func memory(for ids: [String]) -> [String: UInt64] {
        guard let transport, !ids.isEmpty else { return [:] }
        let wanted = Set(ids.filter(Self.isValidID))
        lock.lock()
        let stale = memoryFetchedAt.map { now().timeIntervalSince($0) >= Self.cacheLifetime } ?? true
        let result = cachedMemory.filter { wanted.contains($0.key) }
        let starts = (stale || wanted != memoryIDs) && !memoryInFlight
        if starts { memoryInFlight = true }
        lock.unlock()
        guard starts else { return result }
        Task { [self] in
            let fresh = await withTaskGroup(of: (String, UInt64?).self) { group in
                for id in wanted {
                    group.addTask {
                        // `one-shot` skips the second sample, which only CPU needs and takes a second.
                        let reply = await transport.request(
                            method: "GET", path: "/containers/\(id)/stats?stream=false&one-shot=true",
                            timeout: Self.statsTimeout
                        )
                        return (id, reply.flatMap { $0.status == 200 ? DockerAPI.parseMemory($0.body) : nil })
                    }
                }
                var out: [String: UInt64] = [:]
                for await (id, bytes) in group { out[id] = bytes }
                return out
            }
            lock.withLock {
                // One late answer keeps its last reading instead of blanking the row.
                cachedMemory = cachedMemory.filter { wanted.contains($0.key) }.merging(fresh) { $1 }
                memoryIDs = wanted
                memoryFetchedAt = now()
                memoryInFlight = false
            }
        }
        return result
    }

    /// The id goes into the URL path: only what a Docker id or name can contain.
    private static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".."
            && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }
    }

    /// True when the container no longer runs: also when it had already stopped (304) or was removed (404).
    public func stop(containerID: String) async -> Bool {
        await post(containerID, action: "stop", success: [204, 304, 404], timeout: Self.stopTimeout)
    }

    /// The engine answers 409 to a kill of a container that is not running.
    public func kill(containerID: String) async -> Bool {
        await post(containerID, action: "kill", success: [204, 404, 409], timeout: Self.killTimeout)
    }

    private func post(_ id: String, action: String, success: Set<Int>, timeout: TimeInterval) async -> Bool {
        guard let transport, Self.isValidID(id) else { return false }
        let reply = await transport.request(method: "POST", path: "/containers/\(id)/\(action)", timeout: timeout)
        return reply.map { success.contains($0.status) } ?? false
    }

    /// The refresh in flight, or a new one; nil without a socket. One at a time.
    private func startRefresh() -> Task<Void, Never>? {
        guard let transport else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let inFlight { return inFlight }
        let task = Task { [self] in
            let answer = await transport.requestWithRuntime(method: "GET", path: "/containers/json", timeout: 1)
            var fresh: [DockerContainer] = []
            if let answer, answer.reply.status == 200, let parsed = try? DockerAPI.parseContainers(answer.reply.body) {
                let runtime = answer.runtime
                fresh = parsed.map { container in
                    var stamped = container
                    stamped.runtime = runtime
                    return stamped
                }
            }
            // A failed read also stamps the time, so a stopped Docker is asked once per 10 s.
            lock.withLock {
                cached = fresh
                fetchedAt = now()
                inFlight = nil
            }
        }
        inFlight = task
        return task
    }
}
