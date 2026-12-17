import XCTest
@testable import AtoCore

private final class Exchanges: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(socket: String, method: String, path: String)] = []
    private var answering: Set<String>

    init(answering: Set<String>) { self.answering = answering }

    var log: [(socket: String, method: String, path: String)] { lock.withLock { calls } }
    func setAnswering(_ sockets: Set<String>) { lock.withLock { answering = sockets } }

    func run(_ socket: String, _ method: String, _ path: String) -> (status: Int, body: Data)? {
        lock.lock()
        defer { lock.unlock() }
        calls.append((socket, method, path))
        guard answering.contains(socket) else { return nil }
        return path == "/_ping" ? (200, Data("OK".utf8)) : (200, Data("[]".utf8))
    }
}

final class ContainerRuntimeTests: XCTestCase {
    private let home = "/Users/me"

    private func candidates(
        env: [String: String] = [:],
        existing: Set<String>,
        colimaProfiles: [String] = [],
        tmp: String = "/var/folders/ab/T/"
    ) -> [DockerAPI.SocketCandidate] {
        DockerAPI.socketCandidates(
            environment: env, home: home, tmpDir: tmp,
            exists: { existing.contains($0) },
            subdirectories: { $0 == "/Users/me/.colima" ? colimaProfiles : [] }
        )
    }

    private let everySocket: Set<String> = [
        "/Users/me/.orbstack/run/docker.sock",
        "/Users/me/.colima/default/docker.sock",
        "/Users/me/.colima/work/docker.sock",
        "/Users/me/.rd/docker.sock",
        "/var/folders/ab/T/podman/podman-machine-default-api.sock",
        "/Users/me/.local/share/containers/podman/machine/podman.sock",
        "/Users/me/.docker/run/docker.sock",
        "/var/run/docker.sock",
        "/custom/engine.sock",
    ]

    // MARK: Discovery order

    func testOrderWithEveryRuntimePresent() {
        let found = candidates(env: ["DOCKER_HOST": "unix:///custom/engine.sock"], existing: everySocket, colimaProfiles: ["work", "default"])
        XCTAssertEqual(found.map(\.path), [
            "/custom/engine.sock",
            "/Users/me/.orbstack/run/docker.sock",
            "/Users/me/.colima/default/docker.sock",
            "/Users/me/.colima/work/docker.sock",
            "/Users/me/.rd/docker.sock",
            "/var/folders/ab/T/podman/podman-machine-default-api.sock",
            "/Users/me/.local/share/containers/podman/machine/podman.sock",
            "/Users/me/.docker/run/docker.sock",
            "/var/run/docker.sock",
        ])
        XCTAssertEqual(found.map(\.runtime), [.docker, .orbstack, .colima, .colima, .rancher, .podman, .podman, .docker, .docker])
    }

    func testOnlyExistingSocketsAreReturned() {
        let found = candidates(existing: ["/Users/me/.docker/run/docker.sock", "/var/run/docker.sock"])
        XCTAssertEqual(found.map(\.path), ["/Users/me/.docker/run/docker.sock", "/var/run/docker.sock"])
        XCTAssertEqual(found.first?.runtime, .docker)
        XCTAssertTrue(candidates(existing: []).isEmpty)
    }

    func testDockerHostComesFirstOnlyForUnixPaths() {
        let existing: Set<String> = ["/Users/me/.docker/run/docker.sock", "/custom/engine.sock"]
        XCTAssertEqual(candidates(env: ["DOCKER_HOST": "unix:///custom/engine.sock"], existing: existing).first?.path, "/custom/engine.sock")
        for host in ["tcp://127.0.0.1:2375", "ssh://box", "unix://relative.sock", ""] {
            XCTAssertEqual(candidates(env: ["DOCKER_HOST": host], existing: existing).map(\.path), ["/Users/me/.docker/run/docker.sock"], host)
        }
        // A missing DOCKER_HOST socket is skipped, not fatal.
        XCTAssertEqual(
            candidates(env: ["DOCKER_HOST": "unix:///gone.sock"], existing: ["/Users/me/.docker/run/docker.sock"]).map(\.path),
            ["/Users/me/.docker/run/docker.sock"]
        )
    }

    func testDockerHostPointingAtAKnownSocketIsListedOnce() {
        let found = candidates(
            env: ["DOCKER_HOST": "unix:///Users/me/.orbstack/run/docker.sock"],
            existing: ["/Users/me/.orbstack/run/docker.sock", "/var/run/docker.sock"]
        )
        XCTAssertEqual(found.map(\.path), ["/Users/me/.orbstack/run/docker.sock", "/var/run/docker.sock"])
        XCTAssertEqual(found.first?.runtime, .orbstack)
    }

    func testColimaDefaultBeatsOtherProfilesAndTmpDirWithoutSlashWorks() {
        let found = candidates(
            existing: ["/Users/me/.colima/a/docker.sock", "/Users/me/.colima/default/docker.sock", "/tmp/x/podman/podman-machine-default-api.sock"],
            colimaProfiles: ["b", "a", "default"],
            tmp: "/tmp/x"
        )
        XCTAssertEqual(found.map(\.path), [
            "/Users/me/.colima/default/docker.sock",
            "/Users/me/.colima/a/docker.sock",
            "/tmp/x/podman/podman-machine-default-api.sock",
        ])
    }

    func testRuntimeFromSocketPath() {
        XCTAssertEqual(DockerAPI.runtime(forSocketPath: "/Users/me/.orbstack/run/docker.sock"), .orbstack)
        XCTAssertEqual(DockerAPI.runtime(forSocketPath: "/Users/me/.colima/dev/docker.sock"), .colima)
        XCTAssertEqual(DockerAPI.runtime(forSocketPath: "/Users/me/.rd/docker.sock"), .rancher)
        XCTAssertEqual(DockerAPI.runtime(forSocketPath: "/var/folders/T/podman/podman-machine-default-api.sock"), .podman)
        XCTAssertEqual(DockerAPI.runtime(forSocketPath: "/Users/me/.docker/run/docker.sock"), .docker)
        XCTAssertEqual(DockerAPI.runtime(forSocketPath: "/var/run/docker.sock"), .docker)
    }

    func testBadgeNames() {
        XCTAssertEqual(ContainerRuntime.allCases.map(\.displayName), ["Docker", "OrbStack", "Colima", "Rancher", "Podman"])
    }

    // MARK: Process names and matching

    func testProcessNameRuntimes() {
        XCTAssertEqual(DockerAPI.runtime(forProcessName: "com.docker.backend"), .docker)
        XCTAssertEqual(DockerAPI.runtime(forProcessName: "OrbStack Helper"), .orbstack)
        XCTAssertEqual(DockerAPI.runtime(forProcessName: "limactl"), .colima)
        XCTAssertEqual(DockerAPI.runtime(forProcessName: "colima"), .colima)
        XCTAssertEqual(DockerAPI.runtime(forProcessName: "Rancher Desktop Helper"), .rancher)
        XCTAssertEqual(DockerAPI.runtime(forProcessName: "gvproxy"), .podman)
        XCTAssertEqual(DockerAPI.runtime(forProcessName: "podman"), .podman)
        XCTAssertNil(DockerAPI.runtime(forProcessName: "node"))
        XCTAssertNil(DockerAPI.runtime(forProcessName: "Python"))
    }

    private func row(name: String, port: UInt16) -> ListeningPort {
        ListeningPort(
            port: port, pid: 900, processName: name, startTime: 1, uid: 501, executablePath: nil,
            scope: .all, appBundlePath: nil, isAppHelper: false
        )
    }

    func testMatchCarriesRuntimeAndStatus() {
        let container = DockerContainer(
            id: "c1", name: "web", image: "nginx",
            ports: [DockerPortMapping(publicPort: 8080, ip: "0.0.0.0", type: "tcp")],
            status: "Up 3 hours", runtime: .orbstack
        )
        let matched = DockerAPI.match([row(name: "OrbStack Helper", port: 8080)], containers: [container])
        XCTAssertEqual(matched[0].container?.runtime, .orbstack)
        XCTAssertEqual(matched[0].container?.status, "Up 3 hours")
        XCTAssertEqual(ListeningPortPolicy.stopKind(for: matched[0], ownUID: 501, ownPID: 1), .container(id: "c1"))
    }

    func testRowOwnedByAnotherEngineIsNotMatched() {
        // Docker Desktop and OrbStack both run; OrbStack's socket answered and has a container on
        // 8080. The com.docker.backend row on 8080 is Docker Desktop's, not that container.
        let ports = [DockerPortMapping(publicPort: 8080, ip: "0.0.0.0", type: "tcp")]
        let orbContainer = DockerContainer(id: "c1", name: "web", image: "nginx", ports: ports, runtime: .orbstack)
        let matched = DockerAPI.match([row(name: "com.docker.backend", port: 8080)], containers: [orbContainer])
        XCTAssertNil(matched[0].container)
        XCTAssertNil(ListeningPortPolicy.stopKind(for: matched[0], ownUID: 501, ownPID: 1))
        // And the other way round.
        let dockerContainer = DockerContainer(id: "c2", name: "api", image: "x", ports: ports, runtime: .docker)
        XCTAssertNil(DockerAPI.match([row(name: "OrbStack Helper", port: 8080)], containers: [dockerContainer])[0].container)
        // limactl serves Colima and Rancher alike; an unknown answering engine is allowed.
        let rancher = DockerContainer(id: "c3", name: "db", image: "x", ports: ports, runtime: .rancher)
        XCTAssertEqual(DockerAPI.match([row(name: "limactl", port: 8080)], containers: [rancher])[0].container?.id, "c3")
        let unknown = DockerContainer(id: "c4", name: "db", image: "x", ports: ports)
        XCTAssertEqual(DockerAPI.match([row(name: "com.docker.backend", port: 8080)], containers: [unknown])[0].container?.id, "c4")
    }

    func testMatchFallsBackToTheProcessNameRuntime() {
        let container = DockerContainer(id: "c1", name: "db", image: "pg", ports: [DockerPortMapping(publicPort: 5432, ip: nil, type: "tcp")])
        let matched = DockerAPI.match([row(name: "limactl", port: 5432)], containers: [container])
        XCTAssertEqual(matched[0].container?.runtime, .colima)
    }

    func testUnmatchedEngineRowsHaveNoStop() {
        for name in ["OrbStack Helper", "limactl", "gvproxy", "Rancher Desktop Helper"] {
            XCTAssertNil(ListeningPortPolicy.stopKind(for: row(name: name, port: 1234), ownUID: 501, ownPID: 1), name)
        }
    }

    func testParseContainersReadsStatus() throws {
        let json = #"[{"Id":"a","Names":["/web"],"Image":"nginx","Status":"Up 2 minutes (healthy)","Ports":[]},{"Id":"b","Names":["/x"],"Image":"y","Status":"","Ports":[]},{"Id":"c","Names":["/z"],"Image":"y","Ports":[]}]"#
        let parsed = try DockerAPI.parseContainers(Data(json.utf8))
        XCTAssertEqual(parsed.map(\.status), ["Up 2 minutes (healthy)", nil, nil])
    }

    // MARK: Transport

    private let orb = DockerAPI.SocketCandidate(path: "/orb.sock", runtime: .orbstack)
    private let desktop = DockerAPI.SocketCandidate(path: "/desktop.sock", runtime: .docker)

    private func transport(
        found: [DockerAPI.SocketCandidate], exchanges: Exchanges
    ) -> DockerSocketTransport {
        DockerSocketTransport(candidates: { found }, exchange: { socket, method, path, _ in
            exchanges.run(socket, method, path)
        })
    }

    func testSkipsASocketThatDoesNotAnswerAndKeepsTheNextOne() async {
        let exchanges = Exchanges(answering: ["/desktop.sock"])
        let transport = transport(found: [orb, desktop], exchanges: exchanges)
        XCTAssertNil(transport.runtime)
        let reply = await transport.request(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertEqual(reply?.status, 200)
        XCTAssertEqual(transport.runtime, .docker)
        XCTAssertEqual(exchanges.log.map(\.socket), ["/orb.sock", "/desktop.sock", "/desktop.sock"])
        XCTAssertEqual(exchanges.log.map(\.path), ["/_ping", "/_ping", "/containers/json"])
    }

    func testFirstAnsweringSocketWinsAndStopGoesToIt() async {
        let exchanges = Exchanges(answering: ["/orb.sock", "/desktop.sock"])
        let transport = transport(found: [orb, desktop], exchanges: exchanges)
        _ = await transport.request(method: "GET", path: "/containers/json", timeout: 1)
        _ = await transport.request(method: "POST", path: "/containers/abc/stop", timeout: 15)
        XCTAssertEqual(transport.runtime, .orbstack)
        // Resolved once; the POST goes straight to the same socket without another ping.
        XCTAssertEqual(exchanges.log.map(\.path), ["/_ping", "/containers/json", "/containers/abc/stop"])
        XCTAssertEqual(Set(exchanges.log.map(\.socket)), ["/orb.sock"])
        XCTAssertEqual(exchanges.log.last?.method, "POST")
    }

    func testForgetsASocketThatStopsAnsweringAndFindsAnotherLater() async {
        let exchanges = Exchanges(answering: ["/orb.sock"])
        let transport = transport(found: [orb, desktop], exchanges: exchanges)
        _ = await transport.request(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertEqual(transport.runtime, .orbstack)

        exchanges.setAnswering(["/desktop.sock"])
        let failed = await transport.request(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertNil(failed)
        XCTAssertNil(transport.runtime)

        let recovered = await transport.request(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertEqual(recovered?.status, 200)
        XCTAssertEqual(transport.runtime, .docker)
    }

    func testNothingAnsweringReturnsNil() async {
        let transport = transport(found: [orb, desktop], exchanges: Exchanges(answering: []))
        let reply = await transport.request(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertNil(reply)
        XCTAssertNil(transport.runtime)
    }

    func testReplyCarriesTheRuntimeOfTheSocketThatProducedIt() async {
        let exchanges = Exchanges(answering: ["/orb.sock"])
        let transport = transport(found: [orb, desktop], exchanges: exchanges)
        let first = await transport.requestWithRuntime(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertEqual(first?.runtime, .orbstack)
        XCTAssertEqual(first?.reply.status, 200)
        exchanges.setAnswering([])
        let failed = await transport.requestWithRuntime(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertNil(failed)
    }

    func testClientStampsTheAnsweringRuntimeAndStatus() async {
        let json = #"[{"Id":"a","Names":["/web"],"Image":"nginx","Status":"Up 5 seconds","Ports":[{"IP":"0.0.0.0","PrivatePort":80,"PublicPort":8080,"Type":"tcp"}]}]"#
        let found = [orb]
        let transport = DockerSocketTransport(candidates: { found }, exchange: { _, _, path, _ in
            path == "/_ping" ? (200, Data("OK".utf8)) : (200, Data(json.utf8))
        })
        let client = DockerClient(transport: transport)
        await client.refresh()
        let containers = client.containers()
        XCTAssertEqual(containers.first?.runtime, .orbstack)
        XCTAssertEqual(containers.first?.status, "Up 5 seconds")
    }
}
