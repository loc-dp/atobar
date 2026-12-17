import Foundation

/// The fan-control calls `FanModeController` needs, so tests can use a recording fake.
public protocol FanControlling: AnyObject, Sendable {
    var isAvailable: Bool { get }
    var lastError: String? { get }
    func setFanTargetRPM(fanIndex: Int, rpm: Double)
    func restoreAutomaticFans(wait: Bool)
    func refreshAvailability()
}

/// Runs the optional root helper (`atobar-fanctl`) through `sudo -n`.
///
/// Fan control is available only after `sudo ./Scripts/install-fan-helper.sh`
/// has installed the helper and its sudoers rule. Without that, every call is a
/// no-op and `isAvailable` stays false.
public final class FanControlClient: FanControlling, @unchecked Sendable {
    public static let helperPath = "/Library/PrivilegedHelperTools/app.atolab.bar.fanctl"
    public static let installCommand = "sudo ./Scripts/install-fan-helper.sh"

    private let queue = DispatchQueue(label: "app.atolab.bar.fancontrol", qos: .utility)
    private let lock = NSLock()
    private var available = false
    private var pendingTargets: [Int: Double] = [:]
    private var drainScheduled = false
    private var failure: String?

    public init() {}

    public var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return available
    }

    /// Last helper error from a speed change, cleared by the next success or by `restoreAutomaticFans`.
    public var lastError: String? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    /// Re-checks, in the background, whether the helper is installed and allowed to run.
    public func refreshAvailability() {
        refreshAvailability(completion: nil)
    }

    /// Re-checks, in the background, whether the helper is installed and calls `completion` with the result.
    public func refreshAvailability(completion: (@Sendable (Bool) -> Void)?) {
        queue.async { [weak self] in
            guard let self else {
                completion?(false)
                return
            }
            let ok = self.runHelper(["status"]).ok
            self.lock.lock()
            self.available = ok
            if ok { self.failure = nil }
            self.lock.unlock()
            completion?(ok)
        }
    }

    /// Requests a fan speed. Rapid requests (a slider drag) are coalesced so only
    /// the latest speed per fan reaches the helper.
    public func setFanTargetRPM(fanIndex: Int, rpm: Double) {
        lock.lock()
        pendingTargets[fanIndex] = rpm
        let shouldSchedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if shouldSchedule {
            queue.async { [weak self] in self?.drainTargets() }
        }
    }

    /// Hands the fans back to automatic control. Pass `wait: true` when quitting.
    public func restoreAutomaticFans(wait: Bool = false) {
        lock.lock()
        pendingTargets.removeAll()
        failure = nil
        lock.unlock()
        let work = { [weak self] in _ = self?.runHelper(["auto"]) }
        if wait {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    private func drainTargets() {
        lock.lock()
        let targets = pendingTargets
        pendingTargets.removeAll()
        drainScheduled = false
        lock.unlock()
        for (index, rpm) in targets.sorted(by: { $0.key < $1.key }) {
            let result = runHelper(["set", String(index), String(Int(rpm.rounded()))])
            lock.lock()
            failure = result.ok ? nil : (result.message.isEmpty ? "Fan \(index + 1) did not accept the new speed." : result.message)
            lock.unlock()
        }
    }

    private func runHelper(_ arguments: [String]) -> (ok: Bool, message: String) {
        #if os(macOS)
        guard FileManager.default.isExecutableFile(atPath: Self.helperPath) else { return (false, "The AtoBar helper is not installed.") }
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", Self.helperPath] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return (false, error.localizedDescription)
        }
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "atobar-fanctl: ", with: "")
        return (process.terminationStatus == 0, message)
        #else
        return (false, "")
        #endif
    }
}
