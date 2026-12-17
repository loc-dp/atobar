import XCTest

/// Runs the built helper as a normal user. Nothing here can write to the SMC: the commands that do
/// must refuse before they open anything.
final class HelperCommandTests: XCTestCase {
    private static let batteryCommands = [
        "helper-version", "probe-caps", "read-temp", "battery-restore", "battery-session"
    ]

    private struct Outcome {
        let status: Int32
        let output: String
        let errors: String
    }

    override func setUpWithError() throws {
        // As root the refusals below would turn into real hardware writes.
        try XCTSkipIf(geteuid() == 0, "must not run as root")
    }

    /// Stdin is empty, so a session that started by mistake would end at once.
    private func runHelper(_ arguments: [String]) throws -> Outcome {
        let helper = Process()
        helper.executableURL = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("atobar-fanctl")
        helper.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = output
        helper.standardError = errors
        try helper.run()
        // Both outputs are far smaller than a pipe's buffer, so reading one after the other cannot block.
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        helper.waitUntilExit()
        XCTAssertEqual(helper.terminationReason, .exit)
        return Outcome(
            status: helper.terminationStatus,
            output: String(decoding: outputData, as: UTF8.self),
            errors: String(decoding: errorData, as: UTF8.self)
        )
    }

    func testHelperVersionPrints1() throws {
        let result = try runHelper(["helper-version"])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "1\n")
    }

    func testUnknownCommandExits64() throws {
        for arguments in [[], ["nonsense"], ["battery"]] {
            let result = try runHelper(arguments)
            XCTAssertEqual(result.status, 64, "\(arguments)")
            XCTAssertEqual(result.output, "", "\(arguments)")
        }
    }

    func testExtraArgumentExits64() throws {
        for command in Self.batteryCommands {
            let result = try runHelper([command, "extra"])
            XCTAssertEqual(result.status, 64, command)
            XCTAssertEqual(result.output, "", command)
        }
    }

    func testUsageNamesEveryBatteryCommand() throws {
        let errors = try runHelper([]).errors
        for command in Self.batteryCommands {
            XCTAssertTrue(errors.contains(command), command)
        }
    }

    func testSessionWithoutRootExits77() throws {
        let result = try runHelper(["battery-session"])
        XCTAssertEqual(result.status, 77)
        XCTAssertEqual(result.output, "")
    }

    func testRestoreWithoutRootExits77() throws {
        let result = try runHelper(["battery-restore"])
        XCTAssertEqual(result.status, 77)
        XCTAssertEqual(result.output, "")
    }

    func testProbeCapsListsEveryCapability() throws {
        let result = try runHelper(["probe-caps"])
        try XCTSkipIf(result.status == 69, "no SMC on this machine")
        XCTAssertEqual(result.status, 0)
        let lines = result.output.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        XCTAssertEqual(lines.map(\.first), ["discharge", "inhibit", "cap", "hardware-80", "led"])
        for line in lines {
            XCTAssertTrue(line.count == 2 && ["yes", "no"].contains(line[1]), "\(line)")
        }
    }

    func testReadTempPrintsOneDecimalOrExits1() throws {
        let result = try runHelper(["read-temp"])
        try XCTSkipIf(result.status == 69, "no SMC on this machine")
        if result.status == 0 {
            XCTAssertNotNil(result.output.range(of: #"^\d{1,2}\.\d\n$"#, options: .regularExpression), result.output)
        } else {
            XCTAssertEqual(result.status, 1)
            XCTAssertEqual(result.output, "")
        }
    }
}
