import Darwin
import XCTest
@testable import AtoCore

final class ListeningPortsTests: XCTestCase {
    private func identity(_ pid: Int32, path: String?) -> (name: String, ProcessIdentity)? {
        ("proc\(pid)", ProcessIdentity(pid: pid, startTime: 1, uid: 501, path: path))
    }

    func testHostPortFromNetworkOrder() {
        XCTAssertEqual(ListeningPortMath.hostPort(fromNetworkOrder: Int32(UInt16(3000).bigEndian)), 3000)
    }

    func testScope() {
        XCTAssertEqual(ListeningPortMath.scope(forAddress: "127.0.0.1"), .localhost)
        XCTAssertEqual(ListeningPortMath.scope(forAddress: "::1"), .localhost)
        XCTAssertEqual(ListeningPortMath.scope(forAddress: "0.0.0.0"), .all)
        XCTAssertEqual(ListeningPortMath.scope(forAddress: "::"), .all)
        XCTAssertEqual(ListeningPortMath.scope(forAddress: "192.168.1.5"), .specific("192.168.1.5"))
    }

    func testMergeDedupsIPv4AndIPv6WidestScopeWins() {
        let raw = [
            RawListener(pid: 10, port: 5000, address: "127.0.0.1", isIPv6: false),
            RawListener(pid: 10, port: 5000, address: "::", isIPv6: true),
        ]
        let merged = ListeningPortMath.merge(raw) { _ in
            ("node", ProcessIdentity(pid: 10, startTime: 1, uid: 501, path: "/opt/homebrew/bin/node"))
        }
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].scope, .all)
        XCTAssertEqual(merged[0].processName, "node")
        XCTAssertFalse(merged[0].isAppHelper)
        XCTAssertNil(merged[0].appBundlePath)
    }

    func testMergeDedupLocalhostBeatsNothingButSpecificBeatsLocalhost() {
        let raw = [
            RawListener(pid: 10, port: 5000, address: "127.0.0.1", isIPv6: false),
            RawListener(pid: 10, port: 5000, address: "192.168.1.5", isIPv6: false),
        ]
        let merged = ListeningPortMath.merge(raw) { identity($0, path: nil) }
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].scope, .specific("192.168.1.5"))
    }

    func testMergeDropsVanishedProcess() {
        let raw = [
            RawListener(pid: 10, port: 5000, address: "::", isIPv6: true),
            RawListener(pid: 11, port: 5001, address: "::", isIPv6: true),
        ]
        let merged = ListeningPortMath.merge(raw) { $0 == 10 ? nil : identity($0, path: nil) }
        XCTAssertEqual(merged.map(\.pid), [11])
    }

    func testMergeMarksHelper() {
        let path = "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
        let raw = [RawListener(pid: 20, port: 2375, address: "127.0.0.1", isIPv6: false)]
        let merged = ListeningPortMath.merge(raw) { identity($0, path: path) }
        XCTAssertEqual(merged.count, 1)
        XCTAssertTrue(merged[0].isAppHelper)
        XCTAssertEqual(merged[0].appBundlePath, "/Applications/Docker.app")
        XCTAssertEqual(merged[0].executablePath, path)
        XCTAssertEqual(merged[0].id, "20:2375")
    }

    func testHomebrewFrameworkPythonServerIsStoppable() {
        let path = "/opt/homebrew/Cellar/python@3.14/3.14.0/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"
        let raw = [RawListener(pid: 30, port: 8000, address: "::", isIPv6: true)]
        let merged = ListeningPortMath.merge(raw) { identity($0, path: path) }
        XCTAssertEqual(merged.count, 1)
        XCTAssertFalse(merged[0].isAppHelper)
        guard case .process(let target)? = ListeningPortPolicy.stopKind(for: merged[0], ownUID: 501, ownPID: 99)
        else { return XCTFail("a Homebrew Python dev server must have Stop") }
        XCTAssertEqual(target.pid, 30)
    }

    func testMergeSortedByPort() {
        let raw = [
            RawListener(pid: 2, port: 8000, address: "::", isIPv6: true),
            RawListener(pid: 3, port: 3000, address: "::", isIPv6: true),
            RawListener(pid: 1, port: 3000, address: "::", isIPv6: true),
        ]
        let merged = ListeningPortMath.merge(raw) { identity($0, path: nil) }
        XCTAssertEqual(merged.map(\.port), [3000, 3000, 8000])
        XCTAssertEqual(merged.map(\.pid), [1, 3, 2])
    }

    func testListeningPortRoundTripsThroughCodable() throws {
        var sample = NetworkSample()
        sample.listeningPorts = [
            ListeningPort(
                port: 80, pid: 1, processName: "x", startTime: 2, uid: 501, executablePath: nil,
                scope: .specific("10.0.0.1"), appBundlePath: nil, isAppHelper: false,
                container: DockerContainerRef(id: "abc", name: "web", image: "nginx")
            ),
        ]
        let data = try JSONEncoder().encode(sample)
        XCTAssertEqual(try JSONDecoder().decode(NetworkSample.self, from: data), sample)
    }

    func testLiveScannerFindsOwnListener() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 1), 0)

        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        XCTAssertEqual(named, 0)
        let boundPort = UInt16(bigEndian: out.sin_port)
        XCTAssertNotEqual(boundPort, 0)

        let ports = ListeningPortsScanner().scan()
        XCTAssertTrue(ports.contains { $0.port == boundPort && $0.pid == getpid() && $0.scope == .localhost })
    }

    // MARK: Stop eligibility

    private func row(
        pid: Int32 = 500, name: String = "node", uid: UInt32 = 501,
        path: String? = "/opt/homebrew/bin/node", helper: Bool = false,
        container: DockerContainerRef? = nil
    ) -> ListeningPort {
        ListeningPort(port: 3000, pid: pid, processName: name, startTime: 77, uid: uid, executablePath: path,
                      scope: .localhost, appBundlePath: nil, isAppHelper: helper, container: container)
    }

    func testMatchedContainerRowStopsContainer() {
        let ref = DockerContainerRef(id: "abc", name: "web", image: "nginx")
        let r = row(pid: 700, name: "com.docker.backend",
                    path: "/Applications/Docker.app/Contents/MacOS/com.docker.backend", helper: true, container: ref)
        XCTAssertEqual(ListeningPortPolicy.stopKind(for: r, ownUID: 501, ownPID: 99), .container(id: "abc"))
    }

    func testUnmatchedDockerRowHasNoStop() {
        let r = row(pid: 700, name: "com.docker.backend", path: "/opt/homebrew/bin/com.docker.backend")
        XCTAssertNil(ListeningPortPolicy.stopKind(for: r, ownUID: 501, ownPID: 99))
    }

    func testAppHelperRowHasNoStop() {
        let r = row(name: "Code Helper (Plugin)",
                    path: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)",
                    helper: true)
        XCTAssertNil(ListeningPortPolicy.stopKind(for: r, ownUID: 501, ownPID: 99))
    }

    func testSystemExecutableHasNoStop() {
        for path in ["/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter",
                     "/usr/sbin/sshd", "/bin/zsh", "/sbin/launchd"] {
            XCTAssertNil(ListeningPortPolicy.stopKind(for: row(path: path), ownUID: 501, ownPID: 99), path)
        }
    }

    func testOwnProcessHasNoStop() {
        XCTAssertNil(ListeningPortPolicy.stopKind(for: row(pid: 99), ownUID: 501, ownPID: 99))
    }

    func testStandaloneCLIStopsProcess() {
        let r = row()
        XCTAssertEqual(
            ListeningPortPolicy.stopKind(for: r, ownUID: 501, ownPID: 99),
            .process(ProcessTarget(pid: 500, startTime: 77, uid: 501,
                                   executablePath: "/opt/homebrew/bin/node", bundleIdentifier: nil))
        )
        let local = row(path: "/usr/local/bin/redis-server")
        XCTAssertNotNil(ListeningPortPolicy.stopKind(for: local, ownUID: 501, ownPID: 99))
    }

    func testOtherUserHasNoStop() {
        XCTAssertNil(ListeningPortPolicy.stopKind(for: row(uid: 0), ownUID: 501, ownPID: 99))
    }

    func testLowPIDsHaveNoStop() {
        XCTAssertNil(ListeningPortPolicy.stopKind(for: row(pid: 1), ownUID: 501, ownPID: 99))
        XCTAssertNil(ListeningPortPolicy.stopKind(for: row(pid: 0), ownUID: 501, ownPID: 99))
    }
}
