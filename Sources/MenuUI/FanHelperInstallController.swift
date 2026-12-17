import Combine
import Foundation
import AtoCore
import RulesKit
import SettingsKit
#if os(macOS)
import SwiftUI

/// Drives in-app one-click install, update and removal of the bundled `atobar-fanctl` helper.
/// Shared across the Sensors and Power popovers, Settings (Sensors & Fans, Battery) and the Setup Wizard so
/// status and errors stay in sync everywhere.
@MainActor
public final class FanHelperInstallController: ObservableObject {
    public static let shared = FanHelperInstallController()

    /// What reaches outside the app, so tests ask for no password and run no helper.
    struct Operations {
        var install: (_ prompt: String) async -> FanHelperInstallOutcome = { await FanHelperInstaller.install(prompt: $0) }
        var uninstall: (_ prompt: String) async -> FanHelperInstallOutcome = { await FanHelperInstaller.uninstall(prompt: $0) }
        /// Whether there is a helper at all, whatever it can do.
        var isHelperPresent: () -> Bool = { FileManager.default.fileExists(atPath: FanHelperInstaller.helperPath) }
        var helperState: () async -> HelperState = { await FanHelperInstaller.helperState() }
        /// Whether fan control works now.
        var refreshFans: @MainActor (TelemetryCoordinator) async -> Bool = { telemetry in
            await withCheckedContinuation { continuation in
                telemetry.refreshFanControlAvailability { continuation.resume(returning: $0) }
            }
        }
        /// Asks whether to replace the helper although that ends what runs. True to go on.
        var confirmUpdate: @MainActor (_ question: String) -> Bool = { question in
            let alert = NSAlert()
            alert.messageText = L("Update the AtoBar helper?")
            alert.informativeText = question
            alert.addButton(withTitle: L("Update Helper"))
            alert.addButton(withTitle: L("Cancel"))
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertFirstButtonReturn
        }
    }

    @Published public private(set) var isBusy = false
    @Published public private(set) var errorMessage: String?
    /// What the battery controller last learned about the helper; `.notInstalled` while none is followed or the
    /// helper has not been asked yet.
    @Published public private(set) var helper: HelperState = .notInstalled

    private let operations: Operations
    private weak var battery: BatteryController?
    private var helperWatch: AnyCancellable?
    /// Who wants to know how the current install or removal ends.
    private var waiting: [(Bool) -> Void] = []

    public convenience init() {
        self.init(operations: Operations())
    }

    init(operations: Operations) {
        self.operations = operations
    }

    /// Whoever installs or removes the helper has to tell the battery controller. It is set once here, so that
    /// no button can forget it.
    public func follow(_ battery: BatteryController) {
        self.battery = battery
        helperWatch = battery.$state.map(\.helper).removeDuplicates().sink { [weak self] in self?.helper = $0 ?? .notInstalled }
    }

    /// For the places that show the helper's state, when they appear. Nothing else asks for it while battery
    /// control is off.
    func askHelper() { battery?.askHelper() }

    /// True when this build carries a bundled `atobar-fanctl` binary that can be installed in one click.
    public var canInstallInApp: Bool {
        FanHelperInstaller.isBundledHelperAvailable
    }

    /// Whether the install button has something to do. A helper that does not work is installed again whatever
    /// its version, which also renews its sudoers rule.
    static func offersInstall(for helper: HelperState, fanControlWorks: Bool) -> Bool {
        !fanControlWorks || helper == .outdated
    }

    /// What the install button says. `isShort` is for the places that already say "Fan control" beside it.
    static func buttonTitle(for helper: HelperState, isShort: Bool = false) -> String {
        switch helper {
        case .outdated: return L("Update Helper…")
        case .notInstalled, .current: return isShort ? L("Enable…") : L("Enable Fan Control…")
        }
    }

    /// Installs the helper, or replaces an older one. `onFinished` is called once and gets whether the helper is
    /// current afterwards. During another install or removal nothing new starts, and it is called at the end of
    /// that one.
    public func install(telemetry: TelemetryCoordinator, onFinished: ((Bool) -> Void)? = nil) {
        let replacesHelper = operations.isHelperPresent()
        // Replacing the helper ends what runs before the password prompt, so the user says yes to that first.
        // During another install or removal nothing new starts, so there is nothing to ask either.
        if replacesHelper, !isBusy, let ends = BatteryPaneLogic.activityEnds(battery?.state.activity ?? .none),
           !operations.confirmUpdate(ends + " " + L("macOS asks for your password next.")) {
            onFinished?(false)
            return
        }
        if let onFinished { waiting.append(onFinished) }
        let prompt = helper == .outdated
            ? L("AtoBar needs administrator access to update the AtoBar helper.")
            : L("AtoBar needs administrator access to install the AtoBar helper.")
        // Without a helper no session is open, and what runs without one, such as a Top Up, can go on.
        run(battery: battery, replacesHelper: replacesHelper, { [operations] in await operations.install(prompt) }) { [weak self, operations] in
            if await !operations.refreshFans(telemetry) {
                self?.errorMessage = L("Helper was installed, but AtoBar could not run it yet. Try restarting AtoBar.")
            }
        }
    }

    public func uninstall(telemetry: TelemetryCoordinator, fanMode: FanModeController?, battery: BatteryController?) {
        guard !isBusy else { return }
        fanMode?.selectPreset(.automatic)
        let prompt = L("AtoBar needs administrator access to remove the AtoBar helper.")
        run(battery: battery ?? self.battery, replacesHelper: true, { [operations] in await operations.uninstall(prompt) }) { [operations] in
            _ = await operations.refreshFans(telemetry)
        }
    }

    /// Looks again after a change made outside the app, as with the install script in Terminal.
    func checkAgain(telemetry: TelemetryCoordinator) {
        telemetry.refreshFanControlAvailability()
        // An install or removal tells the battery controller when it is over. Before that no session may open.
        if !isBusy { battery?.helperChanged() }
    }

    private func run(
        battery: BatteryController?,
        replacesHelper: Bool,
        _ operation: @escaping () async -> FanHelperInstallOutcome,
        onSuccess: @escaping () async -> Void
    ) {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        Task { @MainActor in
            // An open session would go on in the old helper, and nothing could undo it once that is gone.
            if replacesHelper { await battery?.prepareForHelperRemoval() }
            let outcome = await operation()
            // Also after a failure or a cancelled prompt: until then the battery controller stays away from the
            // helper.
            battery?.helperChanged()
            switch outcome {
            case .succeeded: await onSuccess()
            case .cancelled: break
            case .failed(let message): errorMessage = L(message)
            }
            await finish(battery)
        }
    }

    private func finish(_ battery: BatteryController?) async {
        // The battery controller must have seen the new helper before a button acts on it, or someone starts what
        // waited for it.
        await battery?.check()
        var isCurrent = false
        if !waiting.isEmpty { isCurrent = await operations.helperState() == .current }
        isBusy = false
        let due = waiting
        waiting = []
        due.forEach { $0(isCurrent) }
    }
}
#endif
