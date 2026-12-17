import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI

/// What a process row acts on: an app (or lone process) group, or a single process.
enum ProcessActionSubject {
    case group(ProcessGroup)
    case process(ProcessStat)

    var name: String {
        switch self {
        case .group(let g): return g.displayName
        case .process(let p): return p.name
        }
    }

    var pid: Int32 {
        switch self {
        case .group(let g): return g.primaryPID
        case .process(let p): return p.pid
        }
    }

    /// The app bundle for an app group, otherwise the executable.
    var revealPath: String? {
        switch self {
        case .group(let g):
            return g.bundlePath ?? g.children.first(where: { $0.pid == g.primaryPID })?.executablePath
        case .process(let p):
            return p.executablePath
        }
    }
}

/// Quit, Force Quit, Reveal and Copy for process rows. Everything that signals runs off the main
/// actor; this object holds only the inline failure line each row shows for a few seconds.
@MainActor
final class ProcessActionsUI: ObservableObject {
    struct Failure {
        let message: String
        let token: UUID
    }

    /// Row id to the one-line failure it shows.
    @Published private(set) var failures: [String: Failure] = [:]

    private let signaller = ProcessSignaller()

    // MARK: Planning

    /// The running app behind an app group, only while it is still that app: PID reuse by an
    /// unrelated app would have another bundle.
    private func runningApp(for group: ProcessGroup) -> NSRunningApplication? {
        guard group.isApp, let app = NSRunningApplication(processIdentifier: group.primaryPID),
              !app.isTerminated else { return nil }
        if let path = group.bundlePath, app.bundleURL?.standardizedFileURL.path == path { return app }
        if let id = group.bundleIdentifier, app.bundleIdentifier == id { return app }
        return nil
    }

    /// A single PID that is a running regular (Dock) app, which Quit asks to terminate like Cmd-Q.
    private func regularApp(pid: Int32) -> NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.activationPolicy == .regular else { return nil }
        return app
    }

    /// Whether Quit and Force Quit are offered for a row, from what the row shows. Cheap: no
    /// process scan. The real plan is rebuilt at action time.
    func canQuit(_ subject: ProcessActionSubject) -> Bool {
        switch subject {
        case .group(let g):
            return QuitPlanner.plan(for: g, hasRunningApp: runningApp(for: g) != nil,
                                    members: g.children.map(\.actionTarget)) != nil
        case .process(let p):
            return QuitPlanner.plan(for: p, executablePath: p.executablePath) != nil
        }
    }

    /// The plan at action time. An app's members come from a fresh scan (off the main actor);
    /// anything else is aimed at the scan-time identity the row carries. Whether the primary is
    /// still the process the row showed is decided in AtoCore (`QuitPlanner.resolve`).
    private func resolve(_ subject: ProcessActionSubject, force: Bool) async -> QuitResolution {
        switch subject {
        case .group(let g):
            if let process = QuitPlanner.standaloneProcess(of: g) {
                return await resolve(process, force: force)
            }
            let hasApp = runningApp(for: g) != nil
            var members = g.children.map(\.actionTarget)
            if let bundle = g.bundlePath {
                members = await Task.detached { ProcessGroupMembers.live(bundlePath: bundle) }.value
            }
            return QuitPlanner.resolve(for: g, hasRunningApp: hasApp, members: members)
        case .process(let p):
            return await resolve(p, force: force)
        }
    }

    /// One PID. When it is a regular app, its start time is read now (off the main actor) so the
    /// planner can refuse a PID that has been reused since the scan.
    private func resolve(_ process: ProcessStat, force: Bool) async -> QuitResolution {
        let isApp = !force && regularApp(pid: process.pid) != nil
        var live: UInt64?
        if isApp {
            let pid = process.pid
            live = await Task.detached { ProcessIdentityReader.startTime(pid: pid) }.value
        }
        return QuitPlanner.resolve(for: process, executablePath: process.executablePath,
                                   isRegularApp: isApp, liveStartTime: live, force: force)
    }

    // MARK: Quit

    // The confirmed action holds this object strongly until it finishes. The popover is transient:
    // it can close while the alert is up and free the view that owns this object, and a weak
    // capture would then drop an action the user already confirmed. The object holds no view.

    func quit(_ subject: ProcessActionSubject, rowID: String) {
        Task { await perform(subject, rowID: rowID, force: false) }
    }

    func forceQuit(_ subject: ProcessActionSubject, rowID: String) {
        guard Self.confirmForce(name: subject.name) else { return }
        Task { await perform(subject, rowID: rowID, force: true) }
    }

    private func perform(_ subject: ProcessActionSubject, rowID: String, force: Bool) async {
        switch await resolve(subject, force: force) {
        case .refused:
            fail(rowID, L("Cannot quit this process"))
        case .gone:
            fail(rowID, L("Process already exited"))
        case .plan(.terminateApp(let primaryPID, let survivors)):
            // An app group re-checks its bundle; a single PID re-checks that it is still a
            // regular app (its start time was just matched by the planner).
            let app: NSRunningApplication?
            if case .group(let group) = subject, group.isApp {
                app = runningApp(for: group)
            } else {
                app = regularApp(pid: primaryPID)
            }
            guard let app, app.processIdentifier == primaryPID else {
                fail(rowID, L("Process already exited"))
                return
            }
            if force {
                // Survivors are signalled even when forceTerminate() reports failure: each is
                // guarded by its own start time.
                let terminated = app.forceTerminate()
                let outcomes = await signal(SIGKILL, survivors)
                if terminated {
                    reportFailure(rowID, outcomes, ignoringGone: true)
                } else {
                    fail(rowID, L("Could not quit"))
                }
            } else if !app.terminate() {
                fail(rowID, L("Could not quit"))
            }
        case .plan(.signalEach(let targets)):
            let outcomes = await signal(force ? SIGKILL : SIGTERM, targets)
            reportFailure(rowID, outcomes, ignoringGone: false)
        }
    }

    private func signal(_ signal: Int32, _ targets: [ProcessTarget]) async -> [SignalOutcome] {
        let signaller = signaller
        return await Task.detached { targets.map { signaller.signal(signal, to: $0) } }.value
    }

    /// One line for the row: the first hard failure, or "already exited" when nothing was reached.
    private func reportFailure(_ rowID: String, _ outcomes: [SignalOutcome], ignoringGone: Bool) {
        for outcome in outcomes {
            if case .failed(let code) = outcome {
                fail(rowID, LF("Could not quit (error %d)", code))
                return
            }
        }
        if !ignoringGone, !outcomes.isEmpty, !outcomes.contains(.sent) {
            fail(rowID, L("Process already exited"))
        }
    }

    private static func confirmForce(name: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = LF("Force quit %@? Unsaved changes will be lost.", name)
        alert.addButton(withTitle: L("Force Quit"))
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: Reveal and copy

    func reveal(_ subject: ProcessActionSubject, rowID: String) {
        guard let path = subject.revealPath else { return }
        guard FileManager.default.fileExists(atPath: path) else {
            fail(rowID, L("File not found"))
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    // MARK: Failure line

    private func fail(_ rowID: String, _ message: String) {
        let token = UUID()
        failures[rowID] = Failure(message: message, token: token)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            // A newer failure on the same row owns the line now.
            if self?.failures[rowID]?.token == token { self?.failures[rowID] = nil }
        }
    }
}

/// The items shared by a row's context menu and its hover "…" menu. Quit and Force Quit are
/// left out, not disabled, when the planner refuses the row.
struct ProcessActionMenuItems: View {
    let subject: ProcessActionSubject
    let rowID: String
    @ObservedObject var actions: ProcessActionsUI

    var body: some View {
        if actions.canQuit(subject) {
            Button("Quit") { actions.quit(subject, rowID: rowID) }
            Button("Force Quit…") { actions.forceQuit(subject, rowID: rowID) }
            Divider()
        }
        if subject.revealPath != nil {
            Button("Reveal in Finder") { actions.reveal(subject, rowID: rowID) }
        }
        Button("Copy Name") { actions.copy(subject.name) }
        Button("Copy PID") { actions.copy(String(subject.pid)) }
    }
}
#endif
