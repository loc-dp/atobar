import Darwin
import SettingsKit
import XCTest
@testable import AtoCore

final class ProjectScannerTests: XCTestCase {
    private func ownPort() -> ListeningPort {
        ListeningPort(port: 1, pid: getpid(), processName: "xctest", startTime: 0, uid: getuid(), executablePath: nil,
                      scope: .localhost, appBundlePath: nil, isAppHelper: false)
    }

    func testLiveCandidatesShareTheGroup() throws {
        // Process gives the child this process's group.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        child.currentDirectoryURL = FileManager.default.temporaryDirectory
        try child.run()
        defer { child.terminate() }

        let found = ProjectScanner().candidates(for: [ownPort()])
        XCTAssertTrue(found.contains { $0.pid == getpid() })
        XCTAssertTrue(found.allSatisfy { getpgid($0.pid) == getpgrp() || getpgid($0.pid) == -1 })
        let sleeper = found.first { $0.pid == child.processIdentifier }
        if getpgid(child.processIdentifier) == getpgrp() {
            XCTAssertEqual(sleeper?.arguments, ["/bin/sleep", "30"])
            XCTAssertEqual(sleeper?.name, "sleep")
            XCTAssertNotNil(sleeper?.folder)
        } else {
            XCTAssertNil(sleeper)
        }
    }

    func testNoListenersMeansNoCandidates() {
        XCTAssertEqual(ProjectScanner().candidates(for: []), [])
    }

    func testParseArgumentsStopsBeforeTheEnvironment() {
        let text = "/bin/x\0\0\0x\0-v\0SECRET=1\0"
        let bytes: [UInt8] = [2, 0, 0, 0] + Array(text.utf8)
        XCTAssertEqual(ProjectScanner.parseArguments(bytes), ["x", "-v"])
        XCTAssertEqual(ProjectScanner.parseArguments([]), [])
        XCTAssertEqual(ProjectScanner.parseArguments([9, 0, 0, 0, 65]), [])
    }

    func testPortsViewDecodesLeniently() throws {
        func decode(_ json: String) throws -> PortsView {
            try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)).portsView
        }
        XCTAssertEqual(try decode("{}"), .projects)
        XCTAssertEqual(try decode(#"{"portsView":"ports"}"#), .ports)
        XCTAssertEqual(try decode(#"{"portsView":"grid"}"#), .projects)
    }
}
