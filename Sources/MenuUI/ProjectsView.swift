import AtoCore
import Foundation
import SettingsKit
#if os(macOS)
import AppKit
import SwiftUI

/// The project rows' text and order, apart from the views so they can be tested.
enum ProjectRowLogic {
    static func portText(_ ports: [UInt16], limit: Int = 4) -> String {
        let shown = ports.prefix(limit).map { ":\($0)" }.joined(separator: " ")
        return ports.count > limit ? "\(shown) +\(ports.count - limit)" : shown
    }

    /// ":3000 :5432 · 1 in background"
    static func summary(_ project: ProjectUsage) -> String {
        var parts: [String] = []
        if !project.ports.isEmpty { parts.append(portText(project.ports, limit: 3)) }
        if project.backgroundCount > 0 { parts.append(LF("%d in background", project.backgroundCount)) }
        return parts.joined(separator: " · ")
    }

    /// "3 processes and 2 containers"
    static func counts(processes: Int, containers: Int) -> String {
        let p = processes == 1 ? L("1 process") : LF("%d processes", processes)
        let c = containers == 1 ? L("1 container") : LF("%d containers", containers)
        if containers == 0 { return p }
        return processes == 0 ? c : LF("%@ and %@", p, c)
    }

    static func question(_ project: ProjectUsage) -> String {
        LF("Stop %@ of %@?", counts(processes: project.processCount, containers: project.containerCount), project.name)
    }

    /// What really happened: the ports that are free again, or what is still running.
    static func resultDetail(_ outcome: ProjectStopOutcome) -> String {
        guard outcome.remaining.isEmpty else {
            return LF("Still running: %@", outcome.remaining.map(\.name).joined(separator: ", "))
        }
        let ports = Array(Set(outcome.stopped.flatMap(\.ports))).sorted()
        return ports.isEmpty ? "" : LF("Free again: %@", portText(ports))
    }

    /// The only port with its program's name, or the ports alone.
    static func otherText(_ rows: [ListeningPort]) -> String {
        guard rows.count == 1, let row = rows.first else { return portText(Array(Set(rows.map(\.port))).sorted()) }
        return ":\(row.port) \(row.container?.name ?? row.processName)"
    }

    static func cpuText(_ percent: Double?) -> String {
        percent.map { String(format: "CPU %.0f%%", $0) } ?? "CPU –"
    }

    /// Most memory first when a project is first seen. After that rows keep their place, so one never
    /// moves from under the pointer while the popover is open.
    static func order(previous: [String], projects: [ProjectUsage]) -> [String] {
        let present = Set(projects.map(\.id))
        let kept = previous.filter(present.contains)
        let new = projects.filter { !kept.contains($0.id) }
            .sorted { ($0.memoryBytes ?? 0, $1.name) > ($1.memoryBytes ?? 0, $0.name) }
        return kept + new.map(\.id)
    }
}

/// Where each Stop Project is, by project folder.
@MainActor
final class ProjectStopState: ObservableObject {
    enum Phase: Equatable {
        case asking
        case stopping
        case done(ProjectStopOutcome)
    }

    struct Entry: Equatable {
        /// The project as it was when the question appeared. Only these items are ever stopped.
        let project: ProjectUsage
        var phase: Phase
        /// The project left the list after the stop, so seeing it again means it was started again.
        var wasGone = false
    }

    @Published private(set) var entries: [String: Entry] = [:]
    private let stopper: ProjectStopper

    init(stopper: ProjectStopper) {
        self.stopper = stopper
    }

    func ask(_ project: ProjectUsage) {
        guard entries[project.id]?.phase != .stopping else { return }
        entries[project.id] = Entry(project: project, phase: .asking)
    }

    /// Cancels the question, or closes the result.
    func dismiss(_ id: String) {
        guard entries[id]?.phase != .stopping else { return }
        entries[id] = nil
    }

    func confirm(_ id: String) {
        guard let entry = entries[id], entry.phase == .asking else { return }
        entries[id]?.phase = .stopping
        Task { [stopper, weak self] in
            let outcome = await stopper.stop(entry.project.items)
            self?.entries[id]?.phase = .done(outcome)
        }
    }

    /// Asks first, then kills what the stop left.
    func force(_ id: String) {
        guard case .done(let first)? = entries[id]?.phase, !first.remaining.isEmpty,
              PortStopState.confirmForce(name: first.remaining.map(\.name).joined(separator: ", ")),
              // The alert is modal: the row may have changed while it was up.
              entries[id]?.phase == .done(first) else { return }
        entries[id]?.phase = .stopping
        Task { [stopper, weak self] in
            let second = await stopper.force(first.remaining)
            self?.entries[id]?.phase = .done(
                ProjectStopOutcome(stopped: first.stopped + second.stopped, remaining: second.remaining)
            )
        }
    }

    /// Drops the question or the result of a project that was started again. A result stays while its project is missing
    /// from the list, and while a list read before the stop still shows it.
    func prune(projects: [ProjectUsage]) {
        let pruned = Self.pruned(entries, projects: projects, hasEnded: stopper.hasEnded)
        if pruned != entries { entries = pruned }
    }

    nonisolated static func pruned(
        _ entries: [String: Entry], projects: [ProjectUsage], hasEnded: (ProjectItem) -> Bool = { _ in false }
    ) -> [String: Entry] {
        let live = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [String: Entry] = [:]
        for (id, entry) in entries {
            var entry = entry
            // The project restarted while the question was up: it would stop nothing that still runs.
            if entry.phase == .asking, let project = live[id],
               !project.items.contains(where: { item in entry.project.items.contains { $0.id == item.id } }) { continue }
            if case .done(var outcome) = entry.phase {
                // Asked of the process itself: one that lost its listener is no longer in the list.
                let ended = outcome.remaining.filter(hasEnded)
                if !ended.isEmpty {
                    outcome.remaining.removeAll { item in ended.contains { $0.id == item.id } }
                    outcome.stopped += ended
                    entry.phase = .done(outcome)
                }
                if let project = live[id] {
                    let known = Set(entry.project.items.map(\.id))
                    if entry.wasGone || project.items.contains(where: { !known.contains($0.id) }) { continue }
                } else {
                    entry.wasGone = true
                }
            }
            out[id] = entry
        }
        return out
    }
}

/// The ports card's Projects view: one row per project, opened to see and stop what it runs.
struct ProjectsList: View {
    let list: ProjectList
    let capacity: CapacityBase
    @ObservedObject var state: ProjectStopState
    let showPorts: () -> Void
    @State private var order: [String] = []
    @State private var expanded: Set<String> = []

    /// The live projects and those only a question or a result still shows, each in its kept place.
    private var shown: [ProjectUsage] {
        let all = withEntries(list.projects)
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ProjectRowLogic.order(previous: order, projects: all).compactMap { byID[$0] }
    }

    private func withEntries(_ projects: [ProjectUsage]) -> [ProjectUsage] {
        let live = Set(projects.map(\.id))
        return projects + state.entries.filter { !live.contains($0.key) }.map(\.value.project).sorted { $0.id < $1.id }
    }

    var body: some View {
        VStack(spacing: 6) {
            ForEach(shown) { project in
                let entry = state.entries[project.id]
                if case .done(let outcome)? = entry?.phase {
                    ProjectResultRow(project: project, outcome: outcome, state: state)
                } else {
                    ProjectRow(
                        // Frozen while asking, so the list matches the question.
                        project: entry?.project ?? project, phase: entry?.phase, capacity: capacity, state: state,
                        isExpanded: expanded.contains(project.id) || entry != nil,
                        toggle: {
                            if expanded.remove(project.id) == nil { expanded.insert(project.id) }
                        }
                    )
                }
            }
            if !list.other.isEmpty { otherRow }
        }
        .onAppear {
            update(list.projects)
            if list.projects.count == 1 { expanded.insert(list.projects[0].id) }
        }
        .onChange(of: list.projects) { update($0) }
    }

    private func update(_ projects: [ProjectUsage]) {
        state.prune(projects: projects)
        // Without a memory reading yet the order would be kept from names alone.
        let all = withEntries(projects)
        guard all.contains(where: { $0.memoryBytes != nil }) else { return }
        let next = ProjectRowLogic.order(previous: order, projects: all)
        if next != order { order = next }
    }

    private var otherRow: some View {
        Button(action: showPorts) {
            HStack(spacing: 6) {
                Text("Not in a project")
                Spacer(minLength: 4)
                Text(verbatim: ProjectRowLogic.otherText(list.other)).monospacedDigit().lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .help(L("Show all ports"))
    }
}

private extension View {
    func projectBox() -> some View {
        padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}

private struct ProjectRow: View {
    let project: ProjectUsage
    let phase: ProjectStopState.Phase?
    let capacity: CapacityBase
    @ObservedObject var state: ProjectStopState
    let isExpanded: Bool
    let toggle: () -> Void

    private func memory(_ bytes: UInt64?) -> String {
        bytes.map { StatUnitFormatter.formatBytes($0, base: capacity) } ?? "–"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) { header }
                .buttonStyle(.plain)
                .help(project.id)
                .accessibilityValue(L(isExpanded ? "Expanded" : "Collapsed"))
            if isExpanded {
                VStack(spacing: 4) {
                    ForEach(project.items) { itemRow($0) }
                }
                footer
            }
        }
        .projectBox()
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 10)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: project.name)
                    .font(.system(size: 12, weight: .semibold))
                    .truncationMode(.middle)
                Text(verbatim: ProjectRowLogic.summary(project))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(verbatim: memory(project.memoryBytes))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                Text(verbatim: ProjectRowLogic.cpuText(project.cpuPercent))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(L("CPU of its processes, 100% is one core. Containers are not included."))
            }
            .lineLimit(1)
            .fixedSize()
        }
        .contentShape(Rectangle())
    }

    private func itemRow(_ item: ProjectItem) -> some View {
        HStack(spacing: 6) {
            Group {
                if let port = item.ports.first {
                    Text(verbatim: ":\(port)" + (item.ports.count > 1 ? " +\(item.ports.count - 1)" : ""))
                        .fontWeight(.semibold)
                        .help(item.ports.map { ":\($0)" }.joined(separator: " "))
                } else {
                    Text(verbatim: "–").foregroundStyle(.secondary).help(L("Runs in the background, without a port"))
                }
            }
            .frame(minWidth: 40, alignment: .leading)
            Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
            if let badge = item.badge { portBadge(badge) }
            Spacer(minLength: 4)
            Text(verbatim: memory(item.memoryBytes)).foregroundStyle(.secondary).fixedSize()
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.leading, 16)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var footer: some View {
        switch phase {
        case .asking?:
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: ProjectRowLogic.question(project))
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { state.dismiss(project.id) }
                    Button("Stop All") { state.confirm(project.id) }
                        .foregroundStyle(.red)
                }
                .controlSize(.small)
            }
            .padding(.leading, 16)
        case .stopping?:
            Text("Stopping…")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .done?, nil:
            HStack(spacing: 10) {
                if let port = project.browserPort {
                    Button {
                        if let url = URL(string: "http://localhost:\(port)") { NSWorkspace.shared.open(url) }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .help(L("Open in browser"))
                    .accessibilityLabel(L("Open in browser"))
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.id)])
                } label: {
                    Image(systemName: "folder")
                }
                .help(L("Reveal Folder in Finder"))
                .accessibilityLabel(L("Reveal Folder in Finder"))
                Spacer()
                Button("Stop Project") { state.ask(project) }
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .padding(.leading, 16)
        }
    }
}

private struct ProjectResultRow: View {
    let project: ProjectUsage
    let outcome: ProjectStopOutcome
    @ObservedObject var state: ProjectStopState

    var body: some View {
        let isDone = outcome.remaining.isEmpty
        let detail = ProjectRowLogic.resultDetail(outcome)
        HStack(spacing: 8) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isDone ? Color.green : Color.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: LF(isDone ? "Stopped %@" : "%@ did not stop completely", project.name))
                    .font(.system(size: 12, weight: .semibold))
                if !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if !isDone {
                Button("Force") { state.force(project.id) }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.red)
            }
            Button { state.dismiss(project.id) } label: { Image(systemName: "xmark") }
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .help(L("Close"))
                .accessibilityLabel(L("Close"))
        }
        .buttonStyle(.borderless)
        .projectBox()
    }
}
#endif
