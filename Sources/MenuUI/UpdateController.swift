import Combine
import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit

/// Runs the GitHub release check, by hand from About or once a week when the user turned that on.
/// Everything is inert until `AtoBarUpdateRepository` in Info.plist names a repository: no request,
/// no timer, and `isConfigured` is false so the UI stays hidden.
@MainActor
public final class UpdateController: ObservableObject {
    public enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, releaseURL: URL)
        case failed(UpdateError)
    }

    public static let shared = UpdateController()

    @Published public private(set) var state: State = .idle
    /// `owner/repo`, nil when the build has no update repository.
    public let repository: String?
    /// Called when a weekly check finds a version it has not announced yet.
    public var onUpdateFound: ((String) -> Void)?

    private let currentVersion: String
    private let load: ((URLRequest) async throws -> (Data, URLResponse))?
    private weak var settingsStore: SettingsStore?
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var announcedVersion: String?
    /// Delay before a due weekly check, so it never competes with launch work.
    private let startupDelay: TimeInterval = 30

    public init(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        load: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) {
        self.repository = UpdateConfig.repository(from: infoDictionary?[UpdateConfig.repositoryKey])
        self.currentVersion = infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        self.load = load
    }

    public var isConfigured: Bool { repository != nil }

    /// Starts watching the weekly setting. Safe to call once at launch; does nothing when not configured.
    public func start(settingsStore: SettingsStore) {
        guard isConfigured, self.settingsStore == nil else { return }
        self.settingsStore = settingsStore
        settingsStore.$settings
            .map(\.checkUpdatesWeekly)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reschedule() }
            .store(in: &cancellables)
    }

    /// The "Check for Updates…" button.
    public func checkNow(settingsStore: SettingsStore) {
        self.settingsStore = self.settingsStore ?? settingsStore
        run(automatic: false)
    }

    private func reschedule() {
        timer?.invalidate()
        timer = nil
        guard let store = settingsStore, isConfigured, store.settings.checkUpdatesWeekly else { return }
        let now = Date()
        let next = UpdateSchedule.nextCheck(lastCheck: store.settings.lastUpdateCheck, now: now)
        let due = UpdateSchedule.isDue(lastCheck: store.settings.lastUpdateCheck, now: now)
        let delay = due ? startupDelay : max(next.timeIntervalSince(now), startupDelay)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.run(automatic: true) }
        }
        timer.tolerance = min(delay * 0.1, 3600)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func run(automatic: Bool) {
        guard isConfigured, state != .checking else { return }
        // The setting may have been turned off after the timer was set.
        if automatic, settingsStore?.settings.checkUpdatesWeekly != true { return }
        state = .checking
        let repository = self.repository
        let version = currentVersion
        let transport = load
        Task { @MainActor in
            let result: Result<UpdateOutcome, UpdateError>
            do {
                let outcome: UpdateOutcome
                if let transport {
                    outcome = try await UpdateChecker.check(repository: repository, current: version, load: transport)
                } else {
                    outcome = try await UpdateChecker.check(repository: repository, current: version)
                }
                result = .success(outcome)
            } catch {
                result = .failure(error as? UpdateError ?? .network)
            }
            finish(result, automatic: automatic)
        }
    }

    private func finish(_ result: Result<UpdateOutcome, UpdateError>, automatic: Bool) {
        // Failed attempts count too, so an offline Mac does not retry more than once a week.
        settingsStore?.settings.lastUpdateCheck = Date()
        switch result {
        case .success(.upToDate):
            state = .upToDate
        case .success(.available(let version, let url)):
            state = .available(version: version, releaseURL: url)
            if automatic, announcedVersion != version {
                announcedVersion = version
                onUpdateFound?(version)
            }
        case .failure(let error):
            state = .failed(error)
        }
        reschedule()
    }

    /// One-line text for a failed check.
    public static func message(for error: UpdateError) -> String {
        switch error {
        case .notConfigured: return L("Updates are not set up in this build.")
        case .network: return L("Couldn't reach GitHub.")
        case .noReleases: return L("No releases have been published yet.")
        case .rateLimited: return L("GitHub's request limit was reached. Try again later.")
        case .http(let status): return LF("GitHub answered with status %@.", String(status))
        case .badResponse, .unreadableVersion: return L("The release information could not be read.")
        }
    }
}
#endif
