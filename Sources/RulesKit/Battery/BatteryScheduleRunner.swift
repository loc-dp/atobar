import Foundation
import SettingsKit

/// Starts the schedules that come due. It checks every 30 s and after a wake, and remembers when it last
/// looked only in memory, so a run missed while AtoBar was not running is never made up.
@MainActor
public final class BatteryScheduleRunner {
    private let requests: BatteryRequests
    private let settingsStore: SettingsStore
    private let now: () -> Date
    let calendar: Calendar
    private let notify: (BatteryNotice) -> Void
    private let wakeDelay: TimeInterval
    var lastCheck: Date?
    /// When each schedule last ran, in memory only.
    private var lastRun: [UUID: Date] = [:]
    private var timer: Timer?
    private(set) var wakeTask: Task<Void, Never>?
    private var isStopped = false

    /// A schedule that ran less than this long ago does not run again. The repeated hour of a clock change is at
    /// most an hour, and no schedule comes due twice in 90 minutes otherwise, so this holds even where the
    /// calendar does not say which of two equal wall times is the first.
    private static let minimumGap: TimeInterval = 90 * 60

    public init(
        requests: BatteryRequests, settingsStore: SettingsStore, now: @escaping () -> Date,
        calendar: Calendar = .autoupdatingCurrent, wakeDelay: TimeInterval = 15, notify: @escaping (BatteryNotice) -> Void
    ) {
        self.requests = requests
        self.settingsStore = settingsStore
        self.now = now
        self.calendar = calendar
        self.notify = notify
        self.wakeDelay = wakeDelay
    }

    public func start() {
        guard timer == nil else { return }
        isStopped = false
        lastCheck = lastCheck ?? now()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                self.timerFired()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// What the controller knew before sleep is stale until its first check after the wake, so the timer stays
    /// quiet while the wake wait is pending.
    func timerFired() {
        if wakeTask == nil { tick() }
    }

    /// Nothing runs from here on: AtoBar is quitting, and a limit or Sailing written now would differ from the
    /// one the quit sequence has just put back.
    public func stop() {
        isStopped = true
        timer?.invalidate()
        timer = nil
        wakeTask?.cancel()
        wakeTask = nil
    }

    /// The Mac woke. The controller's blockers are from before sleep until it has checked again, so what came
    /// due during sleep waits `wakeDelay`, which is still well inside the grace period. The timer stays quiet
    /// meanwhile.
    public func didWake() {
        guard !isStopped else { return }
        wakeTask?.cancel()
        wakeTask = Task { [weak self, wakeDelay] in
            try? await Task.sleep(nanoseconds: UInt64(wakeDelay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.wakeTask = nil
            self.tick()
        }
    }

    /// Runs what came due since the last check, within the grace period.
    public func tick() {
        guard !isStopped else { return }
        let current = now()
        // The first check has nothing before it: what was due before AtoBar began is not run.
        let last = lastCheck ?? current
        // A clock set back does not take the memory back with it, so no run happens twice.
        lastCheck = max(last, current)
        let due = BatteryScheduleClock.due(
            settingsStore.settings.battery.schedules, after: last, upTo: current, calendar: calendar
        )
        // A schedule never ends what is running, and a run that cannot start is skipped without a word, except
        // a calibration that found the Mac unplugged.
        for schedule in due {
            if let ran = lastRun[schedule.id], current.timeIntervalSince(ran) < Self.minimumGap { continue }
            lastRun[schedule.id] = current
            switch schedule.action {
            case .topUp:
                _ = requests.perform(.topUp, replacing: false)
            case .setLimit(let percent):
                _ = requests.perform(.setLimit(percent), replacing: false)
            case .calibrate:
                if requests.perform(.calibrate, replacing: false) == .blocked(.unplugged) {
                    notify(.scheduledCalibrationSkipped)
                }
            }
        }
    }
}
