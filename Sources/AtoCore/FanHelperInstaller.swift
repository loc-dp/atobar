import CryptoKit
import Foundation
#if os(macOS)
import AppKit
import MachO
#endif

/// Result of an in-app one-click helper install or uninstall.
public enum FanHelperInstallOutcome: Equatable, Sendable {
    case succeeded
    case cancelled
    case failed(String)
}

/// What the installed root helper can do, judged by the version it reports.
public enum HelperState: Equatable, Sendable {
    /// No helper file is installed.
    case notInstalled
    /// A helper is there but older than this app needs, or it did not answer: fan control may still
    /// work, but nothing newer is sent to it.
    case outdated
    case current
}

/// Errors thrown while building the privileged install command before prompting the user.
public enum FanHelperInstallerError: Error, Equatable, CustomStringConvertible {
    case bundledHelperMissing
    case invalidUsername
    case invalidBinaryPath
    case invalidHash
    case helperChanged
    case batteryNotRestored

    public var description: String {
        switch self {
        case .bundledHelperMissing:
            return "The AtoBar helper is not bundled in this copy of AtoBar."
        case .invalidUsername:
            return "Could not determine a valid macOS user account."
        case .invalidBinaryPath:
            return "The bundled AtoBar helper path is not valid."
        case .invalidHash:
            return "The bundled AtoBar helper has no valid checksum."
        case .helperChanged:
            return "The AtoBar helper in this copy of AtoBar is not the one it was built with. Download AtoBar again."
        case .batteryNotRestored:
            return "Charging could not be put back to normal, so the AtoBar helper was kept. AtoBar keeps trying. If your Mac still does not charge, run this in Terminal: sudo \(FanHelperInstaller.helperPath) battery-restore. Removing the helper before that can leave the charger off. To remove it anyway: sudo rm -f \(FanHelperInstaller.sudoersPath) \(FanHelperInstaller.helperPath)"
        }
    }
}

/// Installs or removes the optional root helper for fans and battery (`atobar-fanctl`) from inside the app
/// using macOS's native administrator authorization dialog — no Terminal or Xcode required.
public enum FanHelperInstaller {
    public static let helperDirectory = "/Library/PrivilegedHelperTools"
    public static let helperPath = FanControlClient.helperPath
    public static let sudoersPath = "/etc/sudoers.d/atobar-fanctl"
    public static let legacyHelperPath = "/Library/PrivilegedHelperTools/com.statbar.fanctl"
    public static let legacySudoersPath = "/etc/sudoers.d/statbar-fanctl"
    public static let bundledRelativePath = "Contents/Helpers/atobar-fanctl"

    /// A helper that may be installed, and the SHA-256 its root-owned copy must have.
    public struct BundledHelper: Equatable, Sendable {
        public let url: URL
        public let sha256: String
    }

    /// Finds the helper this build may install.
    ///
    /// `Scripts/build-app.sh` links the helper's SHA-256 into the app's executable; such a build takes
    /// the helper only from `Contents/Helpers`, and only with that hash. A build without it (`swift run`)
    /// offers the helper only in debug, also from beside the executable, pinned to the file's own hash.
    public static func bundledHelper(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        embeddedHash: String? = embeddedHelperHash,
        allowsDevelopmentBuild: Bool = isDebugBuild,
        isExecutable: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
                && !isDir.boolValue
                && FileManager.default.isExecutableFile(atPath: path)
        },
        hashOfFile: (URL) -> String? = { sha256(ofFileAt: $0) }
    ) -> BundledHelper? {
        let inBundle = bundleURL.appendingPathComponent(bundledRelativePath).resolvingSymlinksInPath()
        if let embeddedHash {
            guard isValidHash(embeddedHash), isExecutable(inBundle.path) else { return nil }
            return BundledHelper(url: inBundle, sha256: embeddedHash)
        }
        guard allowsDevelopmentBuild else { return nil }
        let sibling = executableURL?.deletingLastPathComponent()
            .appendingPathComponent("atobar-fanctl").resolvingSymlinksInPath()
        for candidate in [inBundle, sibling].compactMap({ $0 }) where isExecutable(candidate.path) {
            return hashOfFile(candidate).map { BundledHelper(url: candidate, sha256: $0) }
        }
        return nil
    }

    public static var isBundledHelperAvailable: Bool {
        bundledHelper() != nil
    }

    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// The helper's SHA-256 that `Scripts/build-app.sh` links into the `__TEXT,__fanctl_sha` section.
    public static let embeddedHelperHash: String? = {
        #if os(macOS)
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        var size: UInt = 0
        guard let bytes = getsectiondata(header, "__TEXT", "__fanctl_sha", &size) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(size)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        #else
        return nil
        #endif
    }()

    public static func sha256(ofFileAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 64 lowercase hex digits, so it is also safe to embed in a shell command.
    public static func isValidHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Strict POSIX short-username check before embedding into sudoers / shell commands.
    public static func isValidUsername(_ username: String) -> Bool {
        guard !username.isEmpty, username != "root", !username.hasPrefix("-") else { return false }
        return username.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_" || scalar == "-"
        }
    }

    public static func isValidBinaryPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count > 1 else { return false }
        return !path.contains("\0") && !path.contains("\n") && !path.contains("\r")
    }

    /// POSIX single-quote escaping: safe for arbitrary file paths inside `/bin/sh -c`.
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Escapes a string as an AppleScript double-quoted string literal.
    public static func appleScriptStringLiteral(_ value: String) -> String {
        let sanitized = value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(sanitized)\""
    }

    /// Shell steps that copy the helper into the root-owned `$HELPER_DIR` as `$NEW` and stop unless the
    /// copy has the expected hash. The app's folder is writable by the user, so the original could be
    /// swapped at any time: it is read once, and only the checked copy is ever installed.
    static func verifiedCopySteps(binaryPath: String, sha256: String) -> [String] {
        [
            // Set before the trap: an inherited TMP must not be deleted by it.
            "NEW=''",
            "TMP=''",
            "trap '/bin/rm -f \"$NEW\" \"$TMP\"' EXIT",
            "NEW=$(/usr/bin/mktemp \"$HELPER_DIR/.atobar-fanctl.XXXXXX\")",
            "/bin/cat \(shellQuote(binaryPath)) > \"$NEW\"",
            "SUM=$(/usr/bin/env -i /usr/bin/openssl dgst -sha256 -r < \"$NEW\")",
            "if [ \"${SUM%% *}\" != \(shellQuote(sha256)) ]; then echo \(shellQuote(FanHelperInstallerError.helperChanged.description)) >&2; exit 1; fi"
        ]
    }

    /// Builds the root shell command that installs the bundled helper binary and a tightly scoped
    /// `/etc/sudoers.d/atobar-fanctl` rule for `username` (mirrors `Scripts/install-fan-helper.sh`).
    public static func buildInstallShellCommand(binaryPath: String, sha256: String, username: String) throws -> String {
        guard isValidBinaryPath(binaryPath) else { throw FanHelperInstallerError.invalidBinaryPath }
        guard isValidHash(sha256) else { throw FanHelperInstallerError.invalidHash }
        guard isValidUsername(username) else { throw FanHelperInstallerError.invalidUsername }

        let qUser = shellQuote(username)
        let qDir = shellQuote(helperDirectory)
        let qHelper = shellQuote(helperPath)
        let qSudoers = shellQuote(sudoersPath)
        let qLegacyHelper = shellQuote(legacyHelperPath)
        let qLegacySudoers = shellQuote(legacySudoersPath)

        // Single-line POSIX sh script so AppleScript never has to handle embedded newlines.
        let prepare = [
            "set -e",
            "HELPER_DIR=\(qDir)",
            "HELPER=\(qHelper)",
            "SUDOERS=\(qSudoers)",
            "TARGET_USER=\(qUser)",
            "[ -d \"$HELPER_DIR\" ] || /usr/bin/install -d -o root -g wheel -m 755 \"$HELPER_DIR\"",
            "if [ \"$(/usr/bin/stat -f '%Su' \"$HELPER_DIR\")\" != \"root\" ] || [ -n \"$(/usr/bin/find \"$HELPER_DIR\" -maxdepth 0 \\( -perm -g+w -o -perm -o+w \\))\" ]; then echo 'PrivilegedHelperTools permissions are unsafe.' >&2; exit 1; fi"
        ]
        let install = [
            "/usr/sbin/chown root:wheel \"$NEW\"",
            "/bin/chmod 755 \"$NEW\"",
            "/bin/mv -f \"$NEW\" \"$HELPER\"",
            "TMP=$(/usr/bin/mktemp)",
            "printf '%s ALL=(root) NOPASSWD: %s\\n' \"$TARGET_USER\" \"$HELPER\" > \"$TMP\"",
            "/usr/sbin/visudo -cf \"$TMP\" >/dev/null",
            "/usr/bin/install -o root -g wheel -m 440 \"$TMP\" \"$SUDOERS\"",
            "/bin/rm -f \(qLegacySudoers) \(qLegacyHelper)",
            "/usr/bin/sudo -u \"$TARGET_USER\" /usr/bin/sudo -n \"$HELPER\" status >/dev/null"
        ]
        return (prepare + verifiedCopySteps(binaryPath: binaryPath, sha256: sha256) + install)
            .joined(separator: "; ")
    }

    /// Builds the root shell command that restores the battery and automatic fans, and removes the helper and
    /// sudoers rule. When the battery cannot be restored nothing is removed (as in `Scripts/install-fan-helper.sh`),
    /// because only the helper can do that later.
    public static func buildUninstallShellCommand() -> String {
        let qHelper = shellQuote(helperPath)
        let qSudoers = shellQuote(sudoersPath)
        let qLegacyHelper = shellQuote(legacyHelperPath)
        let qLegacySudoers = shellQuote(legacySudoersPath)
        return [
            "set -e",
            "BATTERY=0",
            // The battery goes first: it must be back to normal even if the fans fail. What the helper says
            // about a failure is dropped, so that the user gets only the message below.
            "if [ -x \(qHelper) ]; then \(qHelper) battery-restore 2>/dev/null || BATTERY=$?; \(qHelper) auto 2>/dev/null || true; fi",
            // 64: a helper from before battery control does not know the command, and never changed the battery.
            "if [ \"$BATTERY\" != 0 ] && [ \"$BATTERY\" != 64 ]; then echo \(shellQuote(FanHelperInstallerError.batteryNotRestored.description)) >&2; exit 1; fi",
            "/bin/rm -f \(qSudoers) \(qHelper) \(qLegacySudoers) \(qLegacyHelper)"
        ].joined(separator: "; ")
    }

    public static func buildAppleScript(shellCommand: String, prompt: String) -> String {
        "do shell script \(appleScriptStringLiteral(shellCommand)) with prompt \(appleScriptStringLiteral(prompt)) with administrator privileges"
    }

    public static func classifyAppleScriptError(code: Int?, message: String?) -> FanHelperInstallOutcome {
        if code == -128 {
            return .cancelled
        }
        let cleaned = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().contains("user canceled") || cleaned.lowercased().contains("user cancelled") {
            return .cancelled
        }
        return .failed(cleaned.isEmpty ? "Administrator authorization failed." : cleaned)
    }

    /// Prompts for macOS administrator credentials (Touch ID / password) and installs the bundled helper.
    public static func install(
        prompt: String = "AtoBar needs administrator access to install the AtoBar helper."
    ) async -> FanHelperInstallOutcome {
        guard let helper = bundledHelper() else {
            return .failed(FanHelperInstallerError.bundledHelperMissing.description)
        }
        // Before asking for a password; the root script checks its own copy again.
        guard sha256(ofFileAt: helper.url) == helper.sha256 else {
            return .failed(FanHelperInstallerError.helperChanged.description)
        }
        let command: String
        do {
            command = try buildInstallShellCommand(
                binaryPath: helper.url.path, sha256: helper.sha256, username: NSUserName()
            )
        } catch {
            return .failed("\(error)")
        }
        let script = buildAppleScript(shellCommand: command, prompt: prompt)
        return await runPrivilegedAppleScript(script)
    }

    /// Prompts for macOS administrator credentials, restores automatic fan control, and removes the helper.
    public static func uninstall(
        prompt: String = "AtoBar needs administrator access to remove the AtoBar helper."
    ) async -> FanHelperInstallOutcome {
        let command = buildUninstallShellCommand()
        let script = buildAppleScript(shellCommand: command, prompt: prompt)
        return await runPrivilegedAppleScript(script)
    }

    private static func runPrivilegedAppleScript(_ source: String) async -> FanHelperInstallOutcome {
        #if os(macOS)
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let appleScript = NSAppleScript(source: source) else {
                    continuation.resume(returning: .failed("Could not prepare administrator installer script."))
                    return
                }
                var errorInfo: NSDictionary?
                _ = appleScript.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue
                    let message = (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                        ?? (errorInfo[NSAppleScript.errorMessage] as? String)
                    continuation.resume(returning: classifyAppleScriptError(code: code, message: message))
                } else {
                    continuation.resume(returning: .succeeded)
                }
            }
        }
        #else
        return .failed("AtoBar helper installation is only supported on macOS.")
        #endif
    }

    // MARK: - Helper version

    /// The helper version this app needs: 1 is the first release's, with `helper-version` and the battery commands.
    /// A helper without `helper-version` is older than that.
    public static let requiredHelperVersion = 1

    /// Asks the installed helper for its version, running it directly: `helper-version` needs no root,
    /// and a helper from before it exists exits 64.
    ///
    /// The helper is stopped, with its children, once `timeout` seconds have passed, and then asked once
    /// more: at a busy login a good helper can be too slow. Any answer, also a wrong one, settles it. The
    /// wait happens off the caller's thread and actor.
    public static func helperState(path: String = helperPath, timeout: TimeInterval = 5) async -> HelperState {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: path)
        else { return .notInstalled }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                func ask() -> RunResult {
                    runForOutput(path: path, arguments: ["helper-version"], timeout: timeout)
                }
                var result = ask()
                if case .timedOut = result { result = ask() }
                guard case .output(let output) = result else { return continuation.resume(returning: .outdated) }
                continuation.resume(returning: state(forVersionOutput: output))
            }
        }
    }

    /// Only a plain positive integer counts; anything else could be a message from some other program.
    static func state(forVersionOutput output: String) -> HelperState {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let version = Int(text), version > 0
        else { return .outdated }
        return version >= requiredHelperVersion ? .current : .outdated
    }

    /// The most output kept from the helper: a version number is a few bytes.
    private static let versionOutputLimit = 4096

    private enum RunResult {
        /// It exited with status 0 and printed no more than `versionOutputLimit` bytes.
        case output(String)
        case timedOut
        /// It did not start, failed, or printed too much.
        case failed
    }

    /// Runs `path` and returns its standard output if it exited with status 0 within `timeout` seconds.
    /// Blocks the calling thread.
    ///
    /// The child gets its own process group, so on a timeout, or when it leaves children behind, they are
    /// stopped with it (SIGTERM, then SIGKILL after a second). The wait is for the child itself, never for
    /// the pipe to close: a grandchild may hold it open. Output beyond the limit is read and dropped so a
    /// chatty child cannot block on a full pipe.
    private static func runForOutput(path: String, arguments: [String], timeout: TimeInterval) -> RunResult {
        #if os(macOS)
        var pipeEnds: [Int32] = [0, 0]
        guard pipe(&pipeEnds) == 0 else { return .failed }
        let readEnd = pipeEnds[0]
        var writeEnd = pipeEnds[1]
        let nullInput = open("/dev/null", O_RDONLY)
        let nullOutput = open("/dev/null", O_WRONLY)
        defer {
            close(readEnd)
            for descriptor in [writeEnd, nullInput, nullOutput] where descriptor >= 0 { close(descriptor) }
        }
        guard nullInput >= 0, nullOutput >= 0 else { return .failed }
        _ = fcntl(readEnd, F_SETFL, fcntl(readEnd, F_GETFL) | O_NONBLOCK)

        guard let child = try? ChildProcessSpawn.start(
            path: path, arguments: arguments,
            input: nullInput, output: writeEnd, errors: nullOutput,
            separation: .processGroup
        ) else { return .failed }
        // Only the child writes: with the parent's copy closed, the pipe ends when the last child lets go.
        close(writeEnd)
        writeEnd = -1

        var collected = Data()
        var overflowed = false
        var outputClosed = false
        func drain() {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(readEnd, &buffer, buffer.count)
                guard count > 0 else {
                    outputClosed = count == 0
                    return
                }
                if collected.count + count > versionOutputLimit {
                    overflowed = true
                } else {
                    collected.append(contentsOf: buffer[0..<count])
                }
            }
        }
        /// True once the child has exited. It stays unreaped, so its process group id cannot be reused.
        func hasExited() -> Bool {
            var info = siginfo_t()
            return waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == child
        }

        /// Waits up to 10 ms for more output, so a chatty child is not slowed down by the polling.
        func pause() {
            var watched = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            if outputClosed || poll(&watched, 1, 10) < 0 { usleep(10_000) }
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout) * 1_000_000_000)
        var timedOut = false
        while !hasExited() {
            drain()
            // The child may have exited since the check above: that answer still counts.
            if DispatchTime.now().uptimeNanoseconds >= deadline, !hasExited() {
                timedOut = true
                break
            }
            pause()
        }
        if timedOut {
            killpg(child, SIGTERM)
            let graceEnd = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            while !hasExited(), DispatchTime.now().uptimeNanoseconds < graceEnd {
                drain()
                pause()
            }
        }
        // Whatever the child left behind goes too, so nothing keeps running after the answer.
        killpg(child, SIGKILL)
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0, errno == EINTR {}
        drain()

        let exitedCleanly = status & 0x7f == 0 && (status >> 8) & 0xff == 0
        guard !timedOut else { return .timedOut }
        guard !overflowed, exitedCleanly else { return .failed }
        return .output(String(decoding: collected, as: UTF8.self))
        #else
        return .failed
        #endif
    }
}
