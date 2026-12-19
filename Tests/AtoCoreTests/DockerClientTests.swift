import Darwin
import XCTest
@testable import AtoCore

private final class FakeDockerTransport: DockerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [(method: String, path: String, timeout: TimeInterval)] = []
    private var _reply: (status: Int, body: Data)?

    init(status: Int, body: String = "[]") { _reply = (status, Data(body.utf8)) }
    init(reply: (status: Int, body: Data)?) { _reply = reply }

    func setReply(_ reply: (status: Int, body: Data)?) { lock.withLock { _reply = reply } }

    var requests: [(method: String, path: String, timeout: TimeInterval)] {
        lock.lock(); defer { lock.unlock() }
        return _requests
    }

    func request(method: String, path: String, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        return lock.withLock { _requests.append((method, path, timeout)); return _reply }
    }
}

private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    var value: String { lock.withLock { text } }
    func set(_ newValue: String) { lock.withLock { text = newValue } }
}

private final class PathBox: @unchecked Sendable {
    private let lock = NSLock()
    private var path: String?
    var value: String? { lock.withLock { path } }
    func set(_ newValue: String?) { lock.withLock { path = newValue } }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    var now: Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); date += seconds; lock.unlock() }
}

final class DockerClientTests: XCTestCase {
    private func row(pid: Int32, name: String, port: UInt16) -> ListeningPort {
        ListeningPort(
            port: port, pid: pid, processName: name, startTime: 1, uid: 501, executablePath: nil,
            scope: .all, appBundlePath: nil, isAppHelper: false
        )
    }

    private func container(_ name: String, ports: [(UInt16, String)]) -> DockerContainer {
        DockerContainer(
            id: "id-\(name)", name: name, image: "img",
            ports: ports.map { DockerPortMapping(publicPort: $0.0, ip: "0.0.0.0", type: $0.1) }
        )
    }

    func testParseContainersWithNullPorts() throws {
        let json = #"[{"Id":"abc","Names":["/sparktal-api-1"],"Image":"sparktal-api","Ports":[{"IP":"0.0.0.0","PrivatePort":8000,"PublicPort":8001,"Type":"tcp"},{"IP":"::","PrivatePort":8000,"PublicPort":8001,"Type":"tcp"}]},{"Id":"def","Names":["/worker"],"Image":"w","Ports":null}]"#
        let c = try DockerAPI.parseContainers(Data(json.utf8))
        XCTAssertEqual(c.map(\.name), ["sparktal-api-1", "worker"])
        XCTAssertEqual(c[0].ports.first?.publicPort, 8001)
        XCTAssertEqual(c[1].ports, [])
    }

    func testParseComposeFolder() throws {
        let json = #"[{"Id":"a","Labels":{"com.docker.compose.project.working_dir":"/Users/me/shop"}},{"Id":"b","Labels":{}},{"Id":"c","Labels":null},{"Id":"d","Labels":{"com.docker.compose.project.working_dir":"shop"}}]"#
        XCTAssertEqual(try DockerAPI.parseContainers(Data(json.utf8)).map(\.composeFolder), ["/Users/me/shop", nil, nil, nil])
    }

    func testParseMemoryLeavesTheFileCacheOut() {
        func parse(_ json: String) -> UInt64? { DockerAPI.parseMemory(Data(json.utf8)) }
        XCTAssertEqual(parse(#"{"memory_stats":{"usage":100,"stats":{"inactive_file":30}}}"#), 70)
        XCTAssertEqual(parse(#"{"memory_stats":{"usage":100,"stats":{"total_inactive_file":40,"inactive_file":30}}}"#), 60)
        XCTAssertEqual(parse(#"{"memory_stats":{"usage":100}}"#), 100)
        XCTAssertEqual(parse(#"{"memory_stats":{"usage":10,"stats":{"inactive_file":30}}}"#), 10)
        XCTAssertNil(parse(#"{"memory_stats":{}}"#))
        XCTAssertNil(parse("x"))
    }

    func testMemoryIsCachedAndAsksOnlyForValidIDs() async throws {
        let transport = FakeDockerTransport(status: 200, body: #"{"memory_stats":{"usage":64}}"#)
        let clock = Clock(Date(timeIntervalSince1970: 0))
        let client = DockerClient(transport: transport, now: { clock.now })
        XCTAssertEqual(client.memory(for: ["abc", "../x"]), [:])
        for _ in 0..<200 where client.memory(for: ["abc", "../x"]).isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(client.memory(for: ["abc", "../x"]), ["abc": 64])
        XCTAssertEqual(transport.requests.map(\.path), ["/containers/abc/stats?stream=false&one-shot=true"])
        XCTAssertEqual(transport.requests.map(\.method), ["GET"])
        clock.advance(11)
        _ = client.memory(for: ["abc"])
        for _ in 0..<200 where transport.requests.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testMemoryKeepsTheLastReadingWhenAnAnswerIsLate() async throws {
        let transport = FakeDockerTransport(status: 200, body: #"{"memory_stats":{"usage":64}}"#)
        let clock = Clock(Date(timeIntervalSince1970: 0))
        let client = DockerClient(transport: transport, now: { clock.now })
        for _ in 0..<200 where client.memory(for: ["abc"]).isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        transport.setReply(nil)
        clock.advance(11)
        _ = client.memory(for: ["abc"])
        for _ in 0..<200 where transport.requests.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(client.memory(for: ["abc"]), ["abc": 64])
    }

    func testParseSkipsPortWithoutPublicPort() throws {
        let json = #"[{"Id":"abc","Names":["/db"],"Image":"postgres","Ports":[{"PrivatePort":5432,"Type":"tcp"}]}]"#
        let c = try DockerAPI.parseContainers(Data(json.utf8))
        XCTAssertEqual(c.count, 1)
        XCTAssertEqual(c[0].ports, [])
    }

    func testParseHTTPResponse() {
        let raw = Data("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n[]".utf8)
        XCTAssertEqual(DockerAPI.parseHTTPResponse(raw)?.status, 200)
        XCTAssertEqual(DockerAPI.parseHTTPResponse(raw)?.body, Data("[]".utf8))
        XCTAssertEqual(DockerAPI.parseHTTPResponse(Data("HTTP/1.1 204 No Content\r\n\r\n".utf8))?.status, 204)
        XCTAssertNil(DockerAPI.parseHTTPResponse(Data("garbage".utf8)))
        XCTAssertNil(DockerAPI.parseHTTPResponse(Data("HTTP/1.0 200 OK\r\nContent-Type: x".utf8)))
    }

    func testMatchNamesDockerRowsOnly() {
        let rows = [row(pid: 17565, name: "com.docker.backend", port: 8001), row(pid: 300, name: "node", port: 8001)]
        let matched = DockerAPI.match(rows, containers: [container("sparktal-api-1", ports: [(8001, "tcp")])])
        XCTAssertEqual(matched[0].container?.name, "sparktal-api-1")
        XCTAssertEqual(matched[0].container?.id, "id-sparktal-api-1")
        XCTAssertNil(matched[1].container)
    }

    func testMatchWithSeveralContainersOnOnePortNamesNone() {
        // Two containers publish 8080 on different host IPs: the row could be either one, so it
        // keeps the process name and gets no container Stop.
        let a = DockerContainer(id: "id-a", name: "a", image: "img", ports: [DockerPortMapping(publicPort: 8080, ip: "127.0.0.1", type: "tcp")])
        let b = DockerContainer(id: "id-b", name: "b", image: "img", ports: [DockerPortMapping(publicPort: 8080, ip: "192.168.1.5", type: "tcp")])
        let rows = [row(pid: 17565, name: "com.docker.backend", port: 8080)]
        let matched = DockerAPI.match(rows, containers: [a, b])
        XCTAssertNil(matched[0].container)
        XCTAssertNil(ListeningPortPolicy.stopKind(for: matched[0], ownUID: 501, ownPID: 99))
        // One container publishing the port on both IPv4 and IPv6 is still one match.
        let both = DockerContainer(id: "id-c", name: "c", image: "img", ports: [
            DockerPortMapping(publicPort: 8080, ip: "0.0.0.0", type: "tcp"),
            DockerPortMapping(publicPort: 8080, ip: "::", type: "tcp"),
        ])
        XCTAssertEqual(DockerAPI.match(rows, containers: [both])[0].container?.name, "c")
    }

    func testMatchIgnoresUDPMapping() {
        let rows = [row(pid: 17565, name: "com.docker.backend", port: 8001)]
        let matched = DockerAPI.match(rows, containers: [container("dns", ports: [(8001, "udp")])])
        XCTAssertNil(matched[0].container)
    }

    func testClientWithoutSocketReturnsEmpty() async {
        // No transport at all, and a transport whose path provider finds no socket.
        for transport in [nil, UnixSocketTransport(pathProvider: { nil })] as [DockerTransport?] {
            let client = DockerClient(transport: transport)
            XCTAssertEqual(client.containers(), [])
            await client.refresh()
            XCTAssertEqual(client.containers(), [])
            let stopped = await client.stop(containerID: "abc")
            XCTAssertFalse(stopped)
        }
    }

    func testTransportResolvesSocketPathPerRequest() async throws {
        let body = String(repeating: "y", count: 10)
        let server = try serveOnce { fd, _ in
            let reply = Array("HTTP/1.0 200 OK\r\n\r\n\(body)".utf8)
            _ = write(fd, reply, reply.count)
        }
        defer { server.cleanup() }
        let path = PathBox()
        let transport = UnixSocketTransport(pathProvider: { path.value })
        let before = await transport.request(method: "GET", path: "/x", timeout: 1)
        XCTAssertNil(before, "Docker not running yet")
        path.set(server.path)
        let after = await transport.request(method: "GET", path: "/x", timeout: 5)
        XCTAssertEqual(after?.status, 200)
    }

    func testClientCachesFor10Seconds() async throws {
        let body = #"[{"Id":"abc","Names":["/web"],"Image":"nginx","Ports":null}]"#
        let transport = FakeDockerTransport(status: 200, body: body)
        let clock = Clock(Date(timeIntervalSince1970: 1_000))
        let client = DockerClient(transport: transport, now: { clock.now })

        // The first call never blocks: it returns the empty cache and starts a refresh.
        XCTAssertEqual(client.containers(), [])
        await client.refresh()
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests[0].method, "GET")
        XCTAssertEqual(transport.requests[0].path, "/containers/json")
        XCTAssertEqual(transport.requests[0].timeout, 1)

        clock.advance(5)
        XCTAssertEqual(client.containers().map(\.name), ["web"])
        XCTAssertEqual(client.containers().map(\.name), ["web"])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.requests.count, 1, "two calls within 10 s make no request")

        clock.advance(6)
        XCTAssertEqual(client.containers().map(\.name), ["web"], "stale cache is still returned at once")
        await client.refresh() // joins the refresh containers() started
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testStaleCacheStartsOnlyOneRefresh() async {
        let transport = FakeDockerTransport(status: 200)
        let clock = Clock(Date(timeIntervalSince1970: 1_000))
        let client = DockerClient(transport: transport, now: { clock.now })
        _ = client.containers()
        _ = client.containers()
        _ = client.containers()
        await client.refresh()
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testFailedRefreshClearsCache() async throws {
        let transport = FakeDockerTransport(
            status: 200, body: #"[{"Id":"a","Names":["/x"],"Image":"i","Ports":null}]"#
        )
        let clock = Clock(Date(timeIntervalSince1970: 1_000))
        let client = DockerClient(transport: transport, now: { clock.now })
        await client.refresh()
        XCTAssertEqual(client.containers().count, 1)

        transport.setReply(nil) // Docker stopped
        await client.refresh()
        XCTAssertEqual(client.containers(), [])
        let afterFailure = transport.requests.count

        clock.advance(5)
        XCTAssertEqual(client.containers(), [])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(transport.requests.count, afterFailure, "a failed read is not retried within 10 s")
    }

    func testStopTreats304AsSuccess() async {
        let notModified = FakeDockerTransport(status: 304)
        let client = DockerClient(transport: notModified)
        let ok = await client.stop(containerID: "abc123")
        XCTAssertTrue(ok)
        XCTAssertEqual(notModified.requests.first?.method, "POST")
        XCTAssertEqual(notModified.requests.first?.path, "/containers/abc123/stop")
        XCTAssertEqual(notModified.requests.first?.timeout, 45)

        let failing = DockerClient(transport: FakeDockerTransport(status: 500))
        let failed = await failing.stop(containerID: "abc123")
        XCTAssertFalse(failed)
    }

    func testKillRequiresExactly204() async {
        let transport = FakeDockerTransport(status: 204)
        let client = DockerClient(transport: transport)
        let killed = await client.kill(containerID: "abc123")
        XCTAssertTrue(killed)
        XCTAssertEqual(transport.requests.first?.path, "/containers/abc123/kill")
        let notModified = DockerClient(transport: FakeDockerTransport(status: 304))
        let result = await notModified.kill(containerID: "abc123")
        XCTAssertFalse(result)
    }

    func testRejectsContainerIDWithPathCharacters() async {
        let transport = FakeDockerTransport(status: 204)
        let client = DockerClient(transport: transport)
        let stopped = await client.stop(containerID: "../images/json")
        XCTAssertFalse(stopped)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testLiveDockerListsContainers() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let found = DockerAPI.defaultSocketPath
        try XCTSkipUnless(found != nil, "no Docker socket found")
        let path = try XCTUnwrap(found)
        let r = await UnixSocketTransport(socketPath: path).request(method: "GET", path: "/containers/json", timeout: 1)
        XCTAssertEqual(r?.status, 200)
        if let r { XCTAssertNoThrow(try DockerAPI.parseContainers(r.body)) }
    }

    // MARK: Transport over a real Unix socket

    /// Serves one connection on a throwaway socket: reads the request head, then `respond` writes
    /// whatever it likes and the connection is closed (HTTP/1.0 style).
    private func serveOnce(
        respond: @escaping (Int32, String) -> Void
    ) throws -> (path: String, cleanup: () -> Void) {
        let path = "/tmp/atobar-docker-\(UUID().uuidString.prefix(8)).sock"
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in path.utf8CString.withUnsafeBytes { buf.copyMemory(from: $0) } }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try XCTSkipUnless(bound == 0 && listen(server, 1) == 0, "cannot create a test socket")
        DispatchQueue.global().async {
            let client = accept(server, nil, nil)
            guard client >= 0 else { return }
            var head = Data()
            var byte: UInt8 = 0
            while !head.suffix(4).elementsEqual(Data("\r\n\r\n".utf8)), read(client, &byte, 1) == 1 { head.append(byte) }
            respond(client, String(decoding: head, as: UTF8.self))
            close(client)
        }
        return (path, { close(server); unlink(path) })
    }

    func testTransportReadsLargeResponseUntilEOF() async throws {
        let body = String(repeating: "x", count: 300_000)
        let server = try serveOnce { fd, _ in
            let response = Array("HTTP/1.0 200 OK\r\n\r\n\(body)".utf8)
            var sent = 0
            while sent < response.count {
                let n = response[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if n <= 0 { break }
                sent += n
            }
        }
        defer { server.cleanup() }
        let r = await UnixSocketTransport(socketPath: server.path).request(method: "GET", path: "/containers/json", timeout: 5)
        XCTAssertEqual(r?.status, 200)
        XCTAssertEqual(r?.body.count, 300_000)
    }

    func testTransportSendsHTTP10Request() async throws {
        let seen = RequestBox()
        let server = try serveOnce { fd, head in
            seen.set(head)
            let reply = Array("HTTP/1.0 204 No Content\r\n\r\n".utf8)
            _ = write(fd, reply, reply.count)
        }
        defer { server.cleanup() }
        let r = await UnixSocketTransport(socketPath: server.path).request(method: "POST", path: "/containers/abc/stop", timeout: 5)
        XCTAssertEqual(r?.status, 204)
        XCTAssertTrue(seen.value.hasPrefix("POST /containers/abc/stop HTTP/1.0\r\n"))
    }

    func testTransportTimesOutOnSilentServer() async throws {
        let server = try serveOnce { _, _ in Thread.sleep(forTimeInterval: 3) }
        defer { server.cleanup() }
        let started = Date()
        let r = await UnixSocketTransport(socketPath: server.path).request(method: "GET", path: "/x", timeout: 0.5)
        XCTAssertNil(r)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testTransportMissingSocketReturnsNil() async {
        let r = await UnixSocketTransport(socketPath: "/tmp/atobar-no-such.sock").request(method: "GET", path: "/x", timeout: 1)
        XCTAssertNil(r)
    }
}
