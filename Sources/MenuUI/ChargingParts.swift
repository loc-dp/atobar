import Foundation
import AtoCore
import RulesKit
import SettingsKit
#if os(macOS)
import SwiftUI

// What the Charging card and Settings > Battery have in common.

extension BatteryLEDMode {
    /// An English key.
    var title: String {
        switch self {
        case .system: return "System"
        case .off: return "Off"
        case .green: return "Green"
        case .amber: return "Amber"
        case .automatic: return "Automatic"
        }
    }
}

extension ChargingCardLogic {
    /// nil when there is no failure, and where the offer of the helper says why the limit is not set.
    static func failure(_ state: BatteryControlState) -> String? {
        guard let failure = state.failure, !(failure == .limitNotSet && limitNeedsHelper(state)) else { return nil }
        return failureText(
            failure, isDirect: state.capabilities?.backend == .direct, isHelperMissing: state.helper == .notInstalled,
            isHelperOutdated: state.helper == .outdated
        )
    }

    /// Once the helper is current, an earlier failure to install it is over.
    static func showsInstallError(_ state: BatteryControlState) -> Bool {
        state.availability == .on && state.helper != .current
    }

    /// For a question whose answer installs the helper. nil when that is not needed, or not known yet.
    static func installNote(helper: HelperState?) -> String? {
        let text: String
        switch helper {
        case .notInstalled: text = L("The AtoBar helper is installed first.")
        case .outdated: text = L("The AtoBar helper is updated first.")
        case .current, nil: return nil
        }
        return text + " " + L("macOS asks for your password once.")
    }
}

/// `battery-restore` to run in Terminal, selectable and with a button that copies it. The card and Settings show
/// the same.
struct RestoreCommand: View {
    var size: CGFloat = 11

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: ChargingCardLogic.restoreCommand)
                .font(.system(size: size, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ChargingCardLogic.restoreCommand, forType: .string)
            }
            .controlSize(.small)
        }
    }
}

extension View {
    /// The same words for the pointer and for VoiceOver.
    @ViewBuilder func hint(_ text: String?) -> some View {
        if let text { help(text).accessibilityHint(text) } else { self }
    }
}
#endif
