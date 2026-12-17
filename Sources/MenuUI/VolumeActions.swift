import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI

/// Where each Eject is, keyed by volume id. The unmount runs off the main actor; this object only
/// holds what the rows show.
@MainActor
final class VolumeEjectState: ObservableObject {
    enum Phase: Equatable {
        case ejecting
        /// Unmounted. The row goes away on the next volume refresh.
        case ejected
        case failed
    }

    private struct Entry {
        var phase: Phase
        let token: UUID
    }

    @Published private var entries: [String: Entry] = [:]

    static let errorSeconds: UInt64 = 4
    static let ejectTimeoutSeconds: UInt64 = 30

    func phase(for id: String) -> Phase? { entries[id]?.phase }

    /// Drops state for volumes that are no longer mounted.
    func prune(volumes: [DiskVolumeStat]) {
        let live = Set(volumes.map(\.id))
        for id in entries.keys where !live.contains(id) { entries[id] = nil }
    }

    func eject(_ volume: DiskVolumeStat) {
        let id = volume.id
        guard entries[id]?.phase != .ejecting else { return }
        let token = UUID()
        entries[id] = Entry(phase: .ejecting, token: token)
        let url = URL(fileURLWithPath: volume.mountPath)
        Task { [weak self] in
            let ok = await Task.detached {
                do {
                    try NSWorkspace.shared.unmountAndEjectDevice(at: url)
                    return true
                } catch {
                    return false
                }
            }.value
            self?.finish(id, token, ok)
        }
        // The unmount cannot be cancelled and may keep running; the row just stops waiting for it.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.ejectTimeoutSeconds * 1_000_000_000)
            guard let self, self.entries[id]?.token == token, self.entries[id]?.phase == .ejecting else { return }
            self.finish(id, token, false)
        }
    }

    private func finish(_ id: String, _ token: UUID, _ ok: Bool) {
        guard var entry = entries[id], entry.token == token else { return }
        entry.phase = ok ? .ejected : .failed
        entries[id] = entry
        guard !ok else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.errorSeconds * 1_000_000_000)
            guard let self, self.entries[id]?.token == token else { return }
            self.entries[id] = nil
        }
    }
}

/// Open in Finder, and Eject for external media, at the trailing edge of a volume row.
struct VolumeActionButtons: View {
    let volume: DiskVolumeStat
    @ObservedObject var state: VolumeEjectState

    var body: some View {
        HStack(spacing: 6) {
            Button {
                // Only ever a Finder window: open(_:) would let LaunchServices run a bundle-like mount.
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: volume.mountPath)
            } label: {
                Image(systemName: "folder")
            }
            .help(L("Open in Finder"))
            if volume.canEject {
                switch state.phase(for: volume.id) {
                case .ejecting?:
                    ProgressView().controlSize(.mini)
                case .ejected?:
                    Text("Ejected").font(.system(size: 10)).foregroundStyle(.secondary)
                case .failed?, nil:
                    Button { state.eject(volume) } label: {
                        Image(systemName: "eject")
                    }
                    .help(L("Eject"))
                }
            }
        }
        .buttonStyle(.borderless)
    }
}
#endif
