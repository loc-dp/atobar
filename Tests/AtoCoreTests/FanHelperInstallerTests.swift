import XCTest
@testable import AtoCore

/// Counts how often a task got to run, from any thread.
private final class TickCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var ticks = 0

    func tick() {
        lock.lock()
        ticks += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return ticks
    }
}

final class FanHelperInstallerTests: XCTestCase {
    private static let hash = String(repeating: "ab", count: 32)
    private let app = URL(fileURLWithPath: "/Applications/AtoBar.app")
    private let exe = URL(fileURLWithPath: "/Applications/AtoBar.app/Contents/MacOS/AtoBar")
    private let inHelpers = "/Applications/AtoBar.app/Contents/Helpers/atobar-fanctl"
    private let besideExecutable = "/Applications/AtoBar.app/Contents/MacOS/atobar-fanctl"

    private func find(
        embedded: String?, development: Bool, existing: Set<String>, fileHash: String? = "file-hash"
    ) -> FanHelperInstaller.BundledHelper? {
        FanHelperInstaller.bundledHelper(
            bundleURL: app, executableURL: exe, embeddedHash: embedded, allowsDevelopmentBuild: development,
            isExecutable: { existing.contains($0) }, hashOfFile: { _ in fileHash }
        )
    }

    // MARK: - Bundled helper discovery

    func testReleaseUsesTheHelpersFolderAndTheEmbeddedHash() {
        let found = find(embedded: Self.hash, development: false, existing: [inHelpers, besideExecutable])
        XCTAssertEqual(found?.url.path, inHelpers)
        XCTAssertEqual(found?.sha256, Self.hash, "never the hash of the file that is there now")
    }

    func testReleaseIgnoresAHelperBesideTheExecutable() {
        XCTAssertNil(find(embedded: Self.hash, development: false, existing: [besideExecutable]))
        XCTAssertNil(find(embedded: Self.hash, development: true, existing: [besideExecutable]))
    }

    func testReleaseWithoutAUsableEmbeddedHashOffersNoInstall() {
        for embedded in [nil, "", "abc", String(repeating: "zz", count: 32)] {
            XCTAssertNil(find(embedded: embedded, development: false, existing: [inHelpers, besideExecutable]))
        }
    }

    func testDevelopmentBuildFallsBackToTheSiblingAndItsOwnHash() {
        let found = find(embedded: nil, development: true, existing: [besideExecutable])
        XCTAssertEqual(found?.url.path, besideExecutable)
        XCTAssertEqual(found?.sha256, "file-hash")
        XCTAssertNil(find(embedded: nil, development: true, existing: [besideExecutable], fileHash: nil))
    }

    func testBundledHelperIsNilWhenAbsent() {
        XCTAssertNil(find(embedded: Self.hash, development: false, existing: []))
        XCTAssertNil(find(embedded: nil, development: true, existing: []))
    }

    // MARK: - Verified copy

    /// Runs the copy-and-check steps of the root script as this user, in a temporary folder.
    private func runVerifiedCopy(of contents: String, expecting hash: String) throws -> (status: Int32, files: [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ato's helper \(UUID().uuidString)")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("atobar-fanctl")
        try Data(contents.utf8).write(to: source)

        let steps = ["set -e", "HELPER_DIR=\(FanHelperInstaller.shellQuote(target.path))"]
            + FanHelperInstaller.verifiedCopySteps(binaryPath: source.path, sha256: hash)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", steps.joined(separator: "; ")]
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        shell.waitUntilExit()
        return (shell.terminationStatus, try FileManager.default.contentsOfDirectory(atPath: target.path))
    }

    func testVerifiedCopyAcceptsTheExpectedHelper() throws {
        // SHA-256 of "hello".
        let result = try runVerifiedCopy(
            of: "hello", expecting: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        )
        XCTAssertEqual(result.status, 0)
    }

    func testVerifiedCopyRejectsAChangedHelperAndLeavesNothingBehind() throws {
        let result = try runVerifiedCopy(of: "tampered", expecting: Self.hash)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(result.files, [])
    }

    func testHashOfFileMatchesSHA256() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(
            FanHelperInstaller.sha256(ofFileAt: file),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        )
    }

    // MARK: - Validation & quoting

    func testUsernameValidation() {
        XCTAssertTrue(FanHelperInstaller.isValidUsername("mac"))
        XCTAssertTrue(FanHelperInstaller.isValidUsername("loc.dp_1-2"))
        XCTAssertFalse(FanHelperInstaller.isValidUsername(""))
        XCTAssertFalse(FanHelperInstaller.isValidUsername("root"))
        XCTAssertFalse(FanHelperInstaller.isValidUsername("-bad"))
        XCTAssertFalse(FanHelperInstaller.isValidUsername("mac; rm -rf /"))
        XCTAssertFalse(FanHelperInstaller.isValidUsername("mac\nroot"))
        XCTAssertFalse(FanHelperInstaller.isValidUsername("mac user"))
    }

    func testBinaryPathValidation() {
        XCTAssertTrue(FanHelperInstaller.isValidBinaryPath("/Applications/AtoBar.app/Contents/Helpers/atobar-fanctl"))
        XCTAssertTrue(FanHelperInstaller.isValidBinaryPath("/Volumes/AtoBar 2.0/Ato's App.app/Contents/Helpers/atobar-fanctl"))
        XCTAssertFalse(FanHelperInstaller.isValidBinaryPath("relative/path"))
        XCTAssertFalse(FanHelperInstaller.isValidBinaryPath("/"))
        XCTAssertFalse(FanHelperInstaller.isValidBinaryPath("/tmp/bad\nline"))
        XCTAssertFalse(FanHelperInstaller.isValidBinaryPath("/tmp/bad\0nul"))
    }

    func testShellAndAppleScriptQuoting() {
        XCTAssertEqual(
            FanHelperInstaller.shellQuote("/Volumes/Ato's Mac/atobar-fanctl"),
            "'/Volumes/Ato'\\''s Mac/atobar-fanctl'"
        )
        XCTAssertEqual(
            FanHelperInstaller.appleScriptStringLiteral(#"say "hi" \ now"#),
            #""say \"hi\" \\ now""#
        )
    }

    // MARK: - Command generation

    func testBuildInstallCommandIncludesSafetyChecksAndVisudo() throws {
        let cmd = try FanHelperInstaller.buildInstallShellCommand(
            binaryPath: "/Applications/AtoBar.app/Contents/Helpers/atobar-fanctl",
            sha256: Self.hash,
            username: "mac"
        )
        XCTAssertTrue(cmd.contains("set -e"))
        // The user-writable file is read once, into the root-owned folder, and only that copy is checked and installed.
        XCTAssertEqual(cmd.components(separatedBy: "/Applications/AtoBar.app").count - 1, 1)
        let check = try XCTUnwrap(cmd.range(of: Self.hash))
        let install = try XCTUnwrap(cmd.range(of: "/bin/mv -f \"$NEW\" \"$HELPER\""))
        let grant = try XCTUnwrap(cmd.range(of: "NOPASSWD"))
        XCTAssertLessThan(check.lowerBound, install.lowerBound)
        XCTAssertLessThan(install.lowerBound, grant.lowerBound)
        XCTAssertTrue(cmd.contains("/usr/sbin/visudo -cf \"$TMP\""))
        XCTAssertTrue(cmd.contains("/usr/bin/install -o root -g wheel -m 440 \"$TMP\" \"$SUDOERS\""))
        XCTAssertTrue(cmd.contains("/usr/bin/sudo -u \"$TARGET_USER\" /usr/bin/sudo -n \"$HELPER\" status"))
        XCTAssertTrue(cmd.contains("com.statbar.fanctl"))
        XCTAssertFalse(cmd.contains("\n"))
    }

    func testBuildInstallCommandRejectsUnsafeInput() {
        XCTAssertThrowsError(try FanHelperInstaller.buildInstallShellCommand(binaryPath: "not/abs", sha256: Self.hash, username: "mac")) { error in
            XCTAssertEqual(error as? FanHelperInstallerError, .invalidBinaryPath)
        }
        XCTAssertThrowsError(try FanHelperInstaller.buildInstallShellCommand(binaryPath: "/tmp/bin", sha256: Self.hash, username: "root")) { error in
            XCTAssertEqual(error as? FanHelperInstallerError, .invalidUsername)
        }
        XCTAssertThrowsError(try FanHelperInstaller.buildInstallShellCommand(binaryPath: "/tmp/bin", sha256: Self.hash, username: "a;id")) { error in
            XCTAssertEqual(error as? FanHelperInstallerError, .invalidUsername)
        }
    }

    func testBuildInstallCommandRejectsAnInvalidHash() {
        for hash in ["", "abc", "'; id; '", String(repeating: "zz", count: 32)] {
            XCTAssertThrowsError(
                try FanHelperInstaller.buildInstallShellCommand(binaryPath: "/tmp/bin", sha256: hash, username: "mac")
            ) { XCTAssertEqual($0 as? FanHelperInstallerError, .invalidHash) }
        }
    }

    func testBuildUninstallCommandRestoresAutoAndCleansLegacy() {
        let cmd = FanHelperInstaller.buildUninstallShellCommand()
        XCTAssertTrue(cmd.contains("'/Library/PrivilegedHelperTools/app.atolab.bar.fanctl' auto"))
        XCTAssertTrue(cmd.contains("/bin/rm -f"))
        XCTAssertTrue(cmd.contains("'/etc/sudoers.d/atobar-fanctl'"))
        XCTAssertTrue(cmd.contains("'/Library/PrivilegedHelperTools/com.statbar.fanctl'"))
    }

    func testUninstallRestoresBatteryBeforeRemoving() throws {
        let cmd = FanHelperInstaller.buildUninstallShellCommand()
        let helper = "'\(FanHelperInstaller.helperPath)'"
        let battery = try XCTUnwrap(cmd.range(of: "\(helper) battery-restore"))
        let fans = try XCTUnwrap(cmd.range(of: "\(helper) auto"))
        let remove = try XCTUnwrap(cmd.range(of: "/bin/rm -f"))
        XCTAssertLessThan(battery.lowerBound, fans.lowerBound)
        XCTAssertLessThan(fans.lowerBound, remove.lowerBound)
    }

    /// Runs the removal as this user, with every path moved into a temporary folder and a stand-in for the
    /// helper that exits with these codes. nil: no helper is there.
    private func runUninstall(battery: Int?, fans: Int = 0) throws -> (status: Int32, errors: String, files: [String], calls: String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("uninstall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let moved = [FanHelperInstaller.helperDirectory, "/etc/sudoers.d"]
            .reduce(FanHelperInstaller.buildUninstallShellCommand()) { $0.replacingOccurrences(of: $1, with: root.path) }
        // Nothing of the real installation may be left in what is run.
        guard !moved.contains("/Library/"), !moved.contains("/etc/") else {
            XCTFail("a real path is left: \(moved)")
            return (-1, "", [], "")
        }
        let helper = root.appendingPathComponent("app.atolab.bar.fanctl")
        let log = root.appendingPathComponent("calls")
        try Data().write(to: log)
        try Data().write(to: root.appendingPathComponent("atobar-fanctl"))
        if let battery {
            let script = """
            #!/bin/sh
            echo $1 >> '\(log.path)'
            echo "helper: $1" >&2
            case $1 in battery-restore) exit \(battery);; auto) exit \(fans);; esac
            """
            try Data(script.utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        }
        let shell = Process()
        let errors = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", moved]
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = errors
        try shell.run()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        return (
            shell.terminationStatus,
            String(decoding: errorData, as: UTF8.self).replacingOccurrences(of: root.path, with: "ROOT"),
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0 != "calls" }.sorted(),
            try String(contentsOf: log, encoding: .utf8)
        )
    }

    func testUninstallKeepsTheHelperWhenTheBatteryCannotBeRestored() throws {
        for fans in [0, 1] {
            let result = try runUninstall(battery: 1, fans: fans)
            XCTAssertEqual(result.status, 1)
            XCTAssertEqual(result.files, ["app.atolab.bar.fanctl", "atobar-fanctl"])
            XCTAssertEqual(result.calls, "battery-restore\nauto\n", "the fans go back in any case")
            let message = FanHelperInstallerError.batteryNotRestored.description
                .replacingOccurrences(of: FanHelperInstaller.helperDirectory, with: "ROOT")
                .replacingOccurrences(of: "/etc/sudoers.d", with: "ROOT")
            XCTAssertEqual(result.errors, message + "\n", "only the message reaches the user")
        }
    }

    func testUninstallRemovesTheHelperOtherwise() throws {
        // 64: a helper from before battery control.
        for (battery, fans) in [(0, 0), (64, 0), (0, 1), (nil, 0)] as [(Int?, Int)] {
            let result = try runUninstall(battery: battery, fans: fans)
            XCTAssertEqual(result.status, 0, "\(String(describing: battery)) \(fans)")
            XCTAssertEqual(result.files, [], "\(String(describing: battery)) \(fans)")
            XCTAssertEqual(result.errors, "")
        }
    }

    /// Taking the charger out and in again does not end a cut: only the helper does. So its restore comes first,
    /// and deleting it is the last resort.
    func testKeptHelperMessageSaysWhatToDo() throws {
        let message = FanHelperInstallerError.batteryNotRestored.description
        XCTAssertFalse(message.lowercased().contains("unplug"))
        let restore = try XCTUnwrap(message.range(of: "sudo \(FanHelperInstaller.helperPath) battery-restore"))
        let delete = try XCTUnwrap(
            message.range(of: "sudo rm -f \(FanHelperInstaller.sudoersPath) \(FanHelperInstaller.helperPath)")
        )
        XCTAssertLessThan(restore.lowerBound, delete.lowerBound)
        XCTAssertTrue(message.contains("can leave the charger off"))
        XCTAssertEqual(FanHelperInstaller.classifyAppleScriptError(code: 1, message: message), .failed(message))
    }

    func testBuildAppleScriptWrapsPromptAndAdminPrivileges() {
        let script = FanHelperInstaller.buildAppleScript(
            shellCommand: "echo \"ok\"",
            prompt: "Install helper"
        )
        XCTAssertEqual(
            script,
            #"do shell script "echo \"ok\"" with prompt "Install helper" with administrator privileges"#
        )
    }

    // MARK: - Error classification

    func testClassifyAppleScriptErrors() {
        XCTAssertEqual(FanHelperInstaller.classifyAppleScriptError(code: -128, message: "User canceled."), .cancelled)
        XCTAssertEqual(FanHelperInstaller.classifyAppleScriptError(code: nil, message: "User cancelled"), .cancelled)
        XCTAssertEqual(
            FanHelperInstaller.classifyAppleScriptError(code: 1, message: "visudo failed\n"),
            .failed("visudo failed")
        )
        XCTAssertEqual(
            FanHelperInstaller.classifyAppleScriptError(code: 1, message: nil),
            .failed("Administrator authorization failed.")
        )
    }

    // MARK: - Helper version

    /// Writes an executable shell script that stands in for the installed helper.
    private func makeHelper(_ body: String, in folder: URL) throws -> String {
        let url = folder.appendingPathComponent("atobar-fanctl")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func withTemporaryFolder<T>(_ body: (URL) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ato helper \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await body(folder)
    }

    private func state(of script: String, timeout: TimeInterval = 5) async throws -> HelperState {
        try await withTemporaryFolder { folder in
            let path = try makeHelper(script, in: folder)
            return await FanHelperInstaller.helperState(path: path, timeout: timeout)
        }
    }

    /// Whether a process whose command line matches `pattern` is running, checked with `pgrep`.
    private func isRunning(matching pattern: String) -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", pattern]
        pgrep.standardOutput = FileHandle.nullDevice
        try? pgrep.run()
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    /// Waits for every such process to be gone: a killed grandchild stays listed until launchd collects it.
    /// A process that never got to start is gone too, so the result does not depend on how fast the Mac is.
    private func waitUntilNoneRunning(matching pattern: String) async -> Bool {
        for _ in 0..<100 {
            if !isRunning(matching: pattern) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    /// A sleep length no other process uses, to find a stand-in's child by its command line.
    private func uniqueSleep() -> String {
        String(Int.random(in: 40_000...49_999))
    }

    func testHelperStateNotInstalled() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let missingState = await FanHelperInstaller.helperState(path: missing)
        XCTAssertEqual(missingState, .notInstalled)
        // A folder, or a file that cannot be run, is not an installed helper either.
        let results = try await withTemporaryFolder { folder -> [HelperState] in
            let plain = folder.appendingPathComponent("plain")
            try Data("2".utf8).write(to: plain)
            return [
                await FanHelperInstaller.helperState(path: folder.path),
                await FanHelperInstaller.helperState(path: plain.path)
            ]
        }
        XCTAssertEqual(results, [.notInstalled, .notInstalled])
    }

    func testOldHelperIsOutdated() async throws {
        let result = try await state(of: "echo 'usage: atobar-fanctl status' >&2; exit 64")
        XCTAssertEqual(result, .outdated)
    }

    func testVersion1IsCurrent() async throws {
        let result = try await state(of: #"[ "$1" = helper-version ] || exit 64; echo 1"#)
        XCTAssertEqual(result, .current)
    }

    func testNewerHelperIsCurrent() async throws {
        let newer = try await state(of: "echo 2")
        XCTAssertEqual(newer, .current)
        let padded = try await state(of: "printf '  12 \\n\\n'")
        XCTAssertEqual(padded, .current)
    }

    func testLowerOrUnreadableVersionIsOutdated() async throws {
        for output in ["0", "-3", "+1", "1.0", "1 2", "one", "", "0x1", "99999999999999999999999"] {
            let result = try await state(of: "printf '%s' '\(output)'")
            XCTAssertEqual(result, .outdated, "output \"\(output)\"")
        }
        let failing = try await state(of: "echo 1; exit 1")
        XCTAssertEqual(failing, .outdated, "a failing exit counts even when it printed a version")
    }

    @MainActor
    func testHelperStateDoesNotBlockTheCaller() async throws {
        // A call that blocked the main actor would stop this ticker until it returned. (Blocking a
        // cooperative-pool thread is not caught: the system adds threads when one blocks.)
        let counter = TickCounter()
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                counter.tick()
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let before = counter.count
        let result = try await state(of: "sleep \(uniqueSleep())", timeout: 0.6)
        let during = counter.count - before
        ticker.cancel()
        XCTAssertEqual(result, .outdated)
        XCTAssertGreaterThanOrEqual(during, 2, "the main actor must keep running during the wait")
    }

    func testHangingHelperIsOutdatedAndStopped() async throws {
        let started = Date()
        try await withTemporaryFolder { folder in
            let path = try makeHelper("sleep 30", in: folder)
            let result = await FanHelperInstaller.helperState(path: path, timeout: 0.4)
            XCTAssertEqual(result, .outdated)
            // The folder name is in the stand-in's command line, so this finds the helper itself.
            XCTAssertFalse(isRunning(matching: folder.lastPathComponent), "the helper must not outlive the limit")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    /// A helper that counts how often it was asked, and hangs the first `hangs` times. It is run once with
    /// another command first, because macOS takes a while to check a new executable file.
    private func makeCountingHelper(hangs: Int, then body: String, in folder: URL) throws -> (path: String, asked: () -> Int) {
        let path = try makeHelper("""
            [ "$1" = helper-version ] || exit 64
            echo asked >> "$0.log"
            [ "$(wc -l < "$0.log")" -gt \(hangs) ] || exec sleep 30
            \(body)
            """, in: folder)
        let warmUp = Process()
        warmUp.executableURL = URL(fileURLWithPath: path)
        try warmUp.run()
        warmUp.waitUntilExit()
        return (path, {
            ((try? String(contentsOfFile: path + ".log", encoding: .utf8)) ?? "").split(separator: "\n").count
        })
    }

    func testTimeoutIsAskedOnceMore() async throws {
        for (hangs, expected) in [(1, HelperState.current), (2, .outdated)] {
            try await withTemporaryFolder { folder in
                let helper = try makeCountingHelper(hangs: hangs, then: "echo 1", in: folder)
                let result = await FanHelperInstaller.helperState(path: helper.path, timeout: 0.5)
                XCTAssertEqual(result, expected, "\(hangs) timeouts")
                XCTAssertEqual(helper.asked(), 2)
            }
        }
    }

    func testWrongAnswerIsNotAskedAgain() async throws {
        for answer in ["echo 0", "exit 64", "kill -9 $$"] {
            try await withTemporaryFolder { folder in
                let helper = try makeCountingHelper(hangs: 0, then: answer, in: folder)
                let result = await FanHelperInstaller.helperState(path: helper.path)
                XCTAssertEqual(result, .outdated, answer)
                XCTAssertEqual(helper.asked(), 1, answer)
            }
        }
    }

    func testHelperThatIgnoresTerminateIsKilled() async throws {
        let started = Date()
        try await withTemporaryFolder { folder in
            let path = try makeHelper("trap '' TERM; while :; do :; done", in: folder)
            let result = await FanHelperInstaller.helperState(path: path, timeout: 0.4)
            XCTAssertEqual(result, .outdated)
            XCTAssertFalse(isRunning(matching: folder.lastPathComponent), "SIGKILL must follow when SIGTERM is ignored")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    func testGrandchildHoldingOutputOpenDoesNotHangAndIsStopped() async throws {
        let started = Date()
        let length = uniqueSleep()
        let result = try await withTemporaryFolder { folder -> HelperState in
            // The helper answers and exits at once, but a child keeps its stdout open.
            let path = try makeHelper("sleep \(length) &\necho 1", in: folder)
            return await FanHelperInstaller.helperState(path: path, timeout: 5)
        }
        XCTAssertEqual(result, .current)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15, "must not wait for the pipe to close")
        let gone = await waitUntilNoneRunning(matching: "sleep \(length)")
        XCTAssertTrue(gone, "a process the helper left behind is stopped")
    }

    func testGrandchildOfAHangingHelperIsStopped() async throws {
        let length = uniqueSleep()
        try await withTemporaryFolder { folder in
            let path = try makeHelper("sleep \(length) &\nwait", in: folder)
            let result = await FanHelperInstaller.helperState(path: path, timeout: 0.4)
            XCTAssertEqual(result, .outdated)
        }
        let gone = await waitUntilNoneRunning(matching: "sleep \(length)")
        XCTAssertTrue(gone)
    }

    func testHelperDoesNotInheritAnIgnoredSIGPIPE() async throws {
        // The app ignores SIGPIPE. A helper that inherited that would survive its own SIGPIPE and print "2".
        let previous = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, previous) }
        let result = try await state(of: "kill -PIPE $$; echo 1")
        XCTAssertEqual(result, .outdated)
    }

    func testHelperPrintingALotDoesNotHang() async throws {
        let started = Date()
        let result = try await state(of: "echo 1; head -c 20000000 /dev/zero | tr '\\0' 'x'")
        XCTAssertEqual(result, .outdated, "more than a version number is not a version number")
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
        let endless = try await state(of: "while :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; done", timeout: 0.5)
        XCTAssertEqual(endless, .outdated)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }
}
