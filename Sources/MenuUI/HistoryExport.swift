import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import UniformTypeIdentifiers

/// The save-panel flow for CSV exports. The menu bar popover is closed first: a transient
/// popover would dismiss itself (and the panel with it) when focus moves.
@MainActor
public enum HistoryExport {
    public static func save(csv: String, suggestedName: String) {
        NotificationCenter.default.post(name: .atobarClosePopover, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // A few thousand rows at most (tens of KB), but still no disk write on the main thread.
        Task.detached(priority: .userInitiated) {
            do {
                try Data(csv.utf8).write(to: url, options: .atomic)
            } catch {
                let message = error.localizedDescription
                await MainActor.run { showWriteFailure(message) }
            }
        }
    }

    private static func showWriteFailure(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Could not save the CSV file")
        alert.informativeText = message
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }

    /// Confirms with the owner, then drops every stored sample.
    public static func confirmAndDeleteAll(recorder: HistoryRecorder) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Delete all history?")
        alert.informativeText = L("This removes every stored sample. Charts start empty.")
        let delete = alert.addButton(withTitle: L("Delete"))
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await recorder.deleteAll() }
    }

    /// Reads the stored rows of `range` (the recorder's store is an actor, so the read is off the
    /// main thread), then offers the file.
    public static func exportStored(recorder: HistoryRecorder, range: HistoryRange, metrics: [HistoryMetric]) {
        Task {
            let rows = await recorder.exportRows(range: range)
            let zone = TimeZone.current
            save(
                csv: HistoryCSV.make(rows: rows, metrics: metrics, timeZone: zone),
                suggestedName: HistoryCSV.suggestedFileName(range: range, date: Date(), timeZone: zone)
            )
        }
    }
}
#endif
