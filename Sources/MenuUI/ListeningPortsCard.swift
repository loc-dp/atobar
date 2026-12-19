import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI

/// The port rows' text and state rules, apart from the views so they can be tested.
enum PortRowLogic {
    static func scopeText(_ scope: BindScope) -> String {
        switch scope {
        case .localhost: return L("localhost")
        case .all: return L("all interfaces")
        case .specific(let address): return address
        }
    }

    /// A container shows its engine; anything else the stack it looks like.
    static func badgeText(for row: ListeningPort) -> String? {
        if let runtime = row.container?.runtime { return runtime.displayName }
        if row.container == nil, let stack = row.stack { return stack.displayName }
        return nil
    }

    /// The project folder's name, then the container's status line, when there are any.
    static func detailLine(projectFolder: String?, containerStatus: String?) -> String? {
        let folder = projectFolder.map { ($0 as NSString).lastPathComponent }
        let parts = [folder, containerStatus].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func stopFailure(for row: ListeningPort) -> String {
        LF("%@ could not stop the container", row.container?.runtime?.displayName ?? "Docker")
    }

    static func phase(for outcome: SignalOutcome) -> PortStopState.Phase {
        switch outcome {
        case .sent: return .stopped
        case .gone, .replaced: return .failed(L("Process already exited"), canForce: false)
        case .failed(let code): return .failed(LF("Could not stop (error %d)", code), canForce: false)
        }
    }
}

/// Where each Stop is, keyed by row id (`pid:port`). Every signal and Docker call runs off the
/// main actor; this object only holds what the rows show.
@MainActor
final class PortStopState: ObservableObject {
    enum Phase: Equatable {
        case stopping
        /// SIGTERM did not end the process within 3 s.
        case forceable
        case stopped
        case failed(String, canForce: Bool)
    }

    struct Entry {
        /// What Stop was aimed at, captured from the row at click time. Force reuses it, so a
        /// recycled PID is never signalled: its start time differs from the one captured here.
        let kind: StopKind
        var phase: Phase
        let token: UUID
    }

    @Published private(set) var entries: [String: Entry] = [:]

    private let signaller = ProcessSignaller()
    private let docker: DockerClient

    init(docker: DockerClient) {
        self.docker = docker
    }

    /// The entry for a row, only while it still describes the same process or container.
    func entry(for id: String, kind: StopKind?) -> Entry? {
        guard let entry = entries[id], entry.kind == kind else { return nil }
        return entry
    }

    /// Drops state for rows that went away or are now a different process.
    func prune(rows: [ListeningPort]) {
        var live: [String: StopKind?] = [:]
        for row in rows { live[row.id] = ListeningPortPolicy.stopKind(for: row) }
        let stale = entries.filter { id, entry in live[id].flatMap { $0 } != entry.kind }.map(\.key)
        for id in stale { entries[id] = nil }
    }

    func stop(row: ListeningPort, kind: StopKind) {
        let id = row.id
        let token = UUID()
        entries[id] = Entry(kind: kind, phase: .stopping, token: token)
        switch kind {
        case .process(let target):
            let signaller = signaller
            Task { [weak self] in
                let outcome = await Task.detached { signaller.signal(SIGTERM, to: target) }.value
                guard case .sent = outcome else {
                    self?.finish(id, token, PortRowLogic.phase(for: outcome))
                    return
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                let alive = await Task.detached { signaller.isAlive(target) }.value
                self?.finish(id, token, alive ? .forceable : .stopped)
            }
        case .container(let containerID):
            let docker = docker
            let failure = PortRowLogic.stopFailure(for: row)
            Task { [weak self] in
                let ok = await docker.stop(containerID: containerID)
                self?.finish(id, token, ok ? .stopped : .failed(failure, canForce: true))
            }
        }
    }

    /// Asks first, then escalates the Stop that is already on this row.
    func force(row: ListeningPort, name: String) {
        let id = row.id
        guard let entry = entries[id] else { return }
        guard Self.confirmForce(name: name) else { return }
        // The alert is modal: the row may have changed while it was up.
        guard let current = entries[id], current.token == entry.token else { return }
        let token = UUID()
        entries[id] = Entry(kind: entry.kind, phase: .stopping, token: token)
        switch entry.kind {
        case .process(let target):
            let signaller = signaller
            Task { [weak self] in
                let outcome = await Task.detached { signaller.signal(SIGKILL, to: target) }.value
                self?.finish(id, token, PortRowLogic.phase(for: outcome))
            }
        case .container(let containerID):
            let docker = docker
            let failure = PortRowLogic.stopFailure(for: row)
            Task { [weak self] in
                let ok = await docker.kill(containerID: containerID)
                self?.finish(id, token, ok ? .stopped : .failed(failure, canForce: true))
            }
        }
    }

    private func finish(_ id: String, _ token: UUID, _ phase: Phase) {
        // A newer action, or a pruned row, owns the state now.
        guard var entry = entries[id], entry.token == token else { return }
        entry.phase = phase
        entries[id] = entry
    }

    static func confirmForce(name: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = LF("Force stop %@? Unsaved work in it will be lost.", name)
        alert.addButton(withTitle: L("Force Stop"))
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Ports on this Mac that something is listening on, with Open, Copy and Stop per row. Pinned
/// ports come first and stay listed while nothing listens on them.
///
/// With projects found it offers a second view that groups them; see `ProjectsList`.
struct ListeningPortsCard: View {
    let ports: [ListeningPort]
    let projects: ProjectList?
    let pinned: [UInt16]
    let capacity: CapacityBase
    @Binding var view: PortsView
    let togglePin: (UInt16) -> Void
    @StateObject private var stopState: PortStopState
    @StateObject private var projectState: ProjectStopState

    init(
        ports: [ListeningPort], projects: ProjectList?, pinned: [UInt16], capacity: CapacityBase,
        view: Binding<PortsView>, togglePin: @escaping (UInt16) -> Void, docker: DockerClient
    ) {
        self.ports = ports
        self.projects = projects
        self.pinned = pinned
        self.capacity = capacity
        _view = view
        self.togglePin = togglePin
        _stopState = StateObject(wrappedValue: PortStopState(docker: docker))
        _projectState = StateObject(wrappedValue: ProjectStopState(stopper: ProjectStopper(docker: docker)))
    }

    /// nil when there is nothing to group: the card is then the plain list of ports. The result of
    /// the last project stopped still counts.
    private var grouped: ProjectList? {
        guard let projects, !projects.projects.isEmpty || !projectState.entries.isEmpty else { return nil }
        return projects
    }

    var body: some View {
        PopoverCard(title: grouped == nil ? "Listening ports" : nil) {
            if let grouped {
                header
                if view == .projects {
                    ProjectsList(list: grouped, capacity: capacity, state: projectState) { view = .ports }
                } else {
                    portList
                }
            } else {
                portList
            }
        }
        .onAppear { stopState.prune(rows: ports) }
        .onChange(of: ports) { stopState.prune(rows: $0) }
    }

    private var header: some View {
        HStack {
            Text(L("Running").uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Picker("", selection: $view) {
                Text("Projects").tag(PortsView.projects)
                Text("Ports").tag(PortsView.ports)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.mini)
            .fixedSize()
            .accessibilityLabel(L("Running"))
        }
    }

    @ViewBuilder
    private var portList: some View {
        VStack(spacing: 4) {
            ForEach(PinnedPorts.merge(scan: ports, pinned: pinned)) { entry in
                if let row = entry.row {
                    PortRow(row: row, isPinned: entry.isPinned, state: stopState) { togglePin(entry.port) }
                } else {
                    IdlePinnedRow(port: entry.port) { togglePin(entry.port) }
                }
            }
        }
        Text("Shows ports opened by your user account.")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
    }
}

func portBadge(_ text: String) -> some View {
    Text(verbatim: text)
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .lineLimit(1)
}

private func pinButton(isPinned: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: isPinned ? "pin.fill" : "pin")
    }
    .help(isPinned ? L("Unpin port") : L("Pin port"))
}

/// The full folder path as a tooltip; no tooltip at all when there is no folder.
private struct FolderTooltip: ViewModifier {
    let path: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let path { content.help(path) } else { content }
    }
}

/// A pinned port with no listener: grey dot, the port, and Unpin.
private struct IdlePinnedRow: View {
    let port: UInt16
    let unpin: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Color.secondary.opacity(0.5)).frame(width: 6, height: 6)
            Text(":\(String(port))")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
            Text("Not listening")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            pinButton(isPinned: true, action: unpin)
        }
        .buttonStyle(.borderless)
    }
}

private struct PortRow: View {
    let row: ListeningPort
    let isPinned: Bool
    @ObservedObject var state: PortStopState
    let togglePin: () -> Void
    @StateObject private var copyFeedback = CopyFeedback()

    private var name: String { row.container?.name ?? row.processName }
    private var kind: StopKind? { ListeningPortPolicy.stopKind(for: row) }

    private var scopeText: String { PortRowLogic.scopeText(row.scope) }

    private var icon: NSImage {
        if let path = row.appBundlePath { return ProcessIconCache.icon(forBundle: path) }
        return ProcessIconCache.icon(for: row.pid)
    }

    var body: some View {
        let entry = state.entry(for: row.id, kind: kind)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isPinned {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                }
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 16, height: 16)
                if copyFeedback.isCopied {
                    CopiedCapsule()
                } else {
                    Text(":\(String(row.port))")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
                Text(name)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let badge = PortRowLogic.badgeText(for: row) {
                    portBadge(badge)
                }
                portBadge(scopeText)
                Spacer(minLength: 4)
                Button {
                    if let url = URL(string: "http://localhost:\(row.port)") { NSWorkspace.shared.open(url) }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .help(L("Open in browser"))
                Button {
                    copyFeedback.copy("\(row.port)")
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help(L("Copy port"))
                pinButton(isPinned: isPinned, action: togglePin)
                if let folder = row.projectFolder {
                    Menu {
                        Button(L("Reveal Folder in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
                stopControl(entry: entry)
            }
            .buttonStyle(.borderless)
            if let detail = detailLine {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(FolderTooltip(path: row.projectFolder))
            }
            if case .failed(let message, _)? = entry?.phase {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    /// The project folder's name, then the container's status line, when there are any.
    private var detailLine: String? {
        PortRowLogic.detailLine(projectFolder: row.projectFolder, containerStatus: row.container?.status)
    }

    @ViewBuilder
    private func stopControl(entry: PortStopState.Entry?) -> some View {
        switch entry?.phase {
        case .stopping?:
            Text("Stopping…").font(.system(size: 10)).foregroundStyle(.secondary)
        case .stopped?:
            Text("Stopped").font(.system(size: 10)).foregroundStyle(.secondary)
        case .forceable?, .failed(_, canForce: true)?:
            Button("Force") { state.force(row: row, name: name) }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.red)
        case .failed(_, canForce: false)?:
            EmptyView()
        case nil:
            if let kind {
                Button("Stop") { state.stop(row: row, kind: kind) }
                    .font(.system(size: 10, weight: .medium))
            }
        }
    }
}
#endif
