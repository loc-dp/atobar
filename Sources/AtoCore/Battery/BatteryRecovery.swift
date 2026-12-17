import Foundation
import SMCKit
import SettingsKit

/// What a battery session may have left changed, written before each temporary change so the next launch
/// can undo it after a crash. No file means nothing was changed.
public struct BatteryMarker: Codable, Equatable, Sendable {
    /// The adapter, charge inhibit, charge cap or MagSafe LED may have been changed.
    public var sessionOpen = false
    /// Sleep was turned off by AtoBar, not by the user. Recovery allows sleep again because of this, so it
    /// may only be set when `SystemSleepSetting.isDisabled()` read false right before `clamshell-sleep on`.
    /// After true the user had turned sleep off: send the command, but leave this false. After nil nobody
    /// knows whose setting it is, so do not send the command at all.
    public var sleepDisabledByUs = false
    /// The Apple charge limit to put back after a temporary change.
    public var limitToRestore: Int?
    /// The Apple limit found when battery control was turned on, to put back when it is turned off. It stays
    /// through a clean quit, so recovery neither acts on it nor clears it.
    public var originalLimit: Int?

    /// The limits PowerUI takes. Anything else in the file is not a limit to put back.
    static let limitRange = 1...100

    public init(
        sessionOpen: Bool = false, sleepDisabledByUs: Bool = false,
        limitToRestore: Int? = nil, originalLimit: Int? = nil
    ) {
        self.sessionOpen = sessionOpen
        self.sleepDisabledByUs = sleepDisabledByUs
        self.limitToRestore = limitToRestore
        self.originalLimit = originalLimit
    }

    /// A field that is missing takes its default. One of the wrong type fails the whole marker.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sessionOpen = try values.decodeIfPresent(Bool.self, forKey: .sessionOpen) ?? false
        sleepDisabledByUs = try values.decodeIfPresent(Bool.self, forKey: .sleepDisabledByUs) ?? false
        limitToRestore = try values.decodeIfPresent(Int.self, forKey: .limitToRestore)
        originalLimit = try values.decodeIfPresent(Int.self, forKey: .originalLimit)
        self = normalized
    }

    /// With a limit outside the range counted as none.
    var normalized: BatteryMarker {
        var marker = self
        if let limit = limitToRestore, !Self.limitRange.contains(limit) { marker.limitToRestore = nil }
        if let limit = originalLimit, !Self.limitRange.contains(limit) { marker.originalLimit = nil }
        return marker
    }
}

/// The marker file. Nothing here creates the folder or the file unless there is something to remember.
public struct BatteryMarkerStore: Sendable {
    private let url: URL

    /// `battery-recovery.json`, beside `config.json`.
    public static func defaultURL() -> URL {
        SettingsStore.defaultConfigURL().deletingLastPathComponent()
            .appendingPathComponent("battery-recovery.json")
    }

    public init(url: URL = Self.defaultURL()) {
        self.url = url
    }

    /// Nil when there is no file. A file that cannot be read or decoded may belong to an open session, so
    /// it counts as one, and as nothing else: the user's own settings are not ours to change.
    public func load() -> BatteryMarker? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let marker = try? JSONDecoder().decode(BatteryMarker.self, from: data)
        else { return BatteryMarker(sessionOpen: true) }
        return marker
    }

    /// Replaces the file in one step. An empty marker removes it.
    public func save(_ marker: BatteryMarker) throws {
        let marker = marker.normalized
        if marker == BatteryMarker() {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                // Already gone.
            }
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(marker).write(to: url, options: .atomic)
    }
}

public enum BatteryRecoveryStep: Equatable, Sendable {
    case restoreHardware
    case allowSleep
    case setAppleLimit(Int)

    /// Whether the step goes through the root helper. The Apple limit does not.
    var needsHelper: Bool {
        switch self {
        case .restoreHardware, .allowSleep: return true
        case .setAppleLimit: return false
        }
    }
}

/// Undoes what a battery session left changed when the app, or the Mac, went away in the middle of it.
public enum BatteryRecovery {
    /// What the marker asks for, in the order that is safe: the adapter and charging first, then sleep, then
    /// the limit that macOS enforces.
    public static func steps(for marker: BatteryMarker) -> [BatteryRecoveryStep] {
        let marker = marker.normalized
        var steps: [BatteryRecoveryStep] = []
        if marker.sessionOpen { steps.append(.restoreHardware) }
        if marker.sleepDisabledByUs { steps.append(.allowSleep) }
        if let limit = marker.limitToRestore { steps.append(.setAppleLimit(limit)) }
        return steps
    }

    /// Checks for a marker first, and only then asks the helper or builds anything. On a Mac that has never
    /// changed the battery this reads one path and returns.
    ///
    /// Whatever starts to change the battery must wait for this to finish.
    @discardableResult
    public static func runAtLaunch(store: BatteryMarkerStore = BatteryMarkerStore()) async -> Bool {
        guard let marker = store.load() else { return true }
        // Battery control that is on leaves only the original limit behind, which is nothing to undo.
        if marker.normalized.originalLimit != nil, steps(for: marker).isEmpty { return true }
        return await run(
            store: store,
            helper: await FanHelperInstaller.helperState(),
            limiter: AppleChargeLimit(),
            session: BatterySessionClient(),
            restoreHardware: { await restoreHardware() }
        )
    }

    /// Does each step the marker asks for and takes it out of the marker as soon as it has worked. A step
    /// that failed stays for the next launch, and the others still run. True when nothing is left to do.
    ///
    /// Without a current helper the steps that need it are kept: an older one does not know the commands,
    /// and none is installed to send them to. The limit needs no helper.
    public static func run(
        store: BatteryMarkerStore, helper: HelperState, limiter: ChargeLimiting,
        session: BatterySessionControlling, restoreHardware: () async -> Bool
    ) async -> Bool {
        guard var marker = store.load()?.normalized else { return true }
        let planned = steps(for: marker)
        // A marker that remembers nothing at all is still a file to remove, which saving it does.
        guard !planned.isEmpty else { return (try? store.save(marker)) != nil }
        var isDone = true
        for step in planned {
            if helper != .current, step.needsHelper {
                isDone = false
                continue
            }
            let worked: Bool
            switch step {
            case .restoreHardware:
                worked = await restoreHardware()
            case .allowSleep:
                worked = await allowSleep(session)
            case .setAppleLimit(let limit):
                worked = (try? await limiter.setLimit(limit)) != nil
            }
            guard worked else {
                isDone = false
                continue
            }
            switch step {
            case .restoreHardware: marker.sessionOpen = false
            case .allowSleep: marker.sleepDisabledByUs = false
            case .setAppleLimit: marker.limitToRestore = nil
            }
            do {
                try store.save(marker)
            } catch {
                isDone = false
            }
        }
        return isDone
    }

    /// Turns the clamshell sleep prevention off, which is the only command sent. The session is stopped
    /// afterwards, also after an error, so the helper restores whatever else it holds. It worked only if
    /// the helper also says that it ended well.
    private static func allowSleep(_ session: BatterySessionControlling) async -> Bool {
        let answered: Bool
        do {
            try await session.send(.clamshellSleep(false), in: try await session.open())
            answered = true
        } catch {
            answered = false
        }
        let restored = await session.stop()
        return answered && restored
    }

    /// Runs `command`, which is `sudo -n <helper> battery-restore` unless a test says otherwise, and
    /// returns whether it exited with 0 within `timeout` seconds. The wait does not hold a thread of the
    /// caller or the main actor.
    ///
    /// The command is never stopped, not even when it takes too long: it runs as root, so this app could
    /// not, and it is putting the machine back. Its output goes nowhere, so it cannot block on a pipe.
    public static func restoreHardware(
        command: [String] = ["/usr/bin/sudo", "-n", FanHelperInstaller.helperPath, "battery-restore"],
        timeout: TimeInterval = 15
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runToCompletion(command, timeout: timeout))
            }
        }
    }

    private final class ExitStatus: @unchecked Sendable {
        private let lock = NSLock()
        private var status: Int32?

        func set(_ value: Int32) { lock.withLock { status = value } }
        var isSuccess: Bool { lock.withLock { status == 0 } }
    }

    private static func runToCompletion(_ command: [String], timeout: TimeInterval) -> Bool {
        guard let path = command.first else { return false }
        let nullInput = open("/dev/null", O_RDONLY)
        let nullOutput = open("/dev/null", O_WRONLY)
        defer { for descriptor in [nullInput, nullOutput] where descriptor >= 0 { close(descriptor) } }
        guard nullInput >= 0, nullOutput >= 0 else { return false }
        // A session of its own, so that it is not stopped with the app.
        guard let child = try? ChildProcessSpawn.start(
            path: path, arguments: Array(command.dropFirst()),
            input: nullInput, output: nullOutput, errors: nullOutput,
            separation: .session
        ) else { return false }
        // The child is collected on its own thread, however long it takes, so a late one is no zombie.
        let exit = ExitStatus()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(child, &status, 0) } while result < 0 && errno == EINTR
            // Exit code 0 is a status of 0: a signal sets the low bits.
            if result == child { exit.set(status) }
            finished.signal()
        }
        guard finished.wait(timeout: .now() + max(0, timeout)) == .success else { return false }
        return exit.isSuccess
    }
}
