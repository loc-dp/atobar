import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI

/// First-run assistant: welcome, pick what goes in the menu bar (with a live
/// preview), a few options, done.
public struct SetupWizardView: View {
    @ObservedObject public var settingsStore: SettingsStore
    @ObservedObject public var telemetry: TelemetryCoordinator
    @ObservedObject private var helperInstaller = FanHelperInstallController.shared
    public var onComplete: () -> Void
    @State private var step = 0

    private let lastStep = 3

    public init(settingsStore: SettingsStore, telemetry: TelemetryCoordinator, initialStep: Int = 0, onComplete: @escaping () -> Void) {
        self.settingsStore = settingsStore
        self._telemetry = ObservedObject(wrappedValue: telemetry)
        self.onComplete = onComplete
        _step = State(initialValue: initialStep)
    }

    public var body: some View {
        unbranded.tint(AtoBrand.accent)
    }

    @ViewBuilder private var unbranded: some View {
        VStack(spacing: 0) {
            Group {
                switch step {
                case 0: welcome
                case 1: chooseStats
                case 2: options
                default: done
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 36)
            .padding(.top, 28)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
            .id(step)

            Divider()
            HStack {
                HStack(spacing: 6) {
                    ForEach(0...lastStep, id: \.self) { i in
                        Circle()
                            .fill(i == step ? Color.accentColor : Color.primary.opacity(0.2))
                            .frame(width: 7, height: 7)
                    }
                }
                Spacer()
                if step > 0 && step < lastStep {
                    Button("Back") { withAnimation(.easeOut(duration: 0.2)) { step -= 1 } }
                }
                if step < lastStep {
                    Button(L(step == 0 ? "Get Started" : "Continue")) {
                        withAnimation(.easeOut(duration: 0.2)) { step += 1 }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Start Using AtoBar") {
                        settingsStore.settings.hasCompletedSetup = true
                        onComplete()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 600, height: 500)
    }

    // MARK: Steps

    private var welcome: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 104, height: 104)
                .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
            VStack(spacing: 6) {
                Text("Welcome to AtoBar").font(AtoBrand.heading(26))
                Text("Your Mac's vital signs, always one glance away.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 14) {
                feature("menubar.rectangle", .blue, "Live stats in the menu bar",
                        "CPU, memory, disk and temperature update every second.")
                feature("chart.xyaxis.line", .purple, "Details on click",
                        "History charts, top processes, sensors and network quality.")
                feature("lock.shield.fill", .green, "Private by design",
                        "Your stats stay on this Mac. No account, no tracking. Network use: a latency ping (1.1.1.1 by default; you can change the target in Settings), Weather (Open-Meteo) when that module is on, and Public IP when you turn it on.",
                        extra: UpdateController.shared.isConfigured
                            ? "Update checks contact GitHub only when you ask or turn on weekly checks." : nil)
            }
            .padding(.top, 8)
        }
    }

    private var chooseStats: some View {
        VStack(alignment: .leading, spacing: 16) {
            header("Choose your menu bar", "Pick what to see at a glance. Everything stays available in the popover.")
            MenubarLivePreview(settingsStore: settingsStore, telemetry: telemetry)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach([ModuleID.cpu, .memory, .disks, .network, .sensors, .gpu, .power, .time, .weather]) { id in
                    moduleTile(id)
                }
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 16) {
            header("A few options", "You can change these any time in Settings.")
            VStack(spacing: 0) {
                optionRow("power", .green, "Open at login", "Start AtoBar automatically when you log in.") {
                    Toggle("", isOn: Binding(
                        get: { settingsStore.settings.openAtLogin },
                        set: { settingsStore.setOpenAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
                Divider().padding(.leading, 46)
                optionRow("square.stack.3d.up.fill", .blue, "One combined item", "Keeps the menu bar compact beside the notch.") {
                    Toggle("", isOn: $settingsStore.settings.theme.combinedMode)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                Divider().padding(.leading, 46)
                optionRow("fanblades.fill", .orange, "Fan control",
                          telemetry.snapshot.sensors.fanControlAvailable
                            ? (offersInstall
                                ? "Discharge and calibration need the newer helper. The fans keep working with the old one until you update."
                                : "Helper installed. Use the Sensors popover to set speeds.")
                            : (helperInstaller.canInstallInApp
                                ? "Optional. Asks for your Mac password once — no Terminal needed."
                                : "Optional. Fan control is not set up, so fan speeds are read-only.")) {
                    if offersInstall {
                        if helperInstaller.isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Button(FanHelperInstallController.buttonTitle(for: helperInstaller.helper, isShort: true)) {
                                helperInstaller.install(telemetry: telemetry)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    } else if telemetry.snapshot.sensors.fanControlAvailable {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(AtoBrand.good)
                            .font(.title3)
                    } else {
                        Image(systemName: "minus.circle")
                            .foregroundStyle(Color.secondary)
                            .font(.title3)
                    }
                }
                if let error = helperInstaller.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 48)
                        .padding(.trailing, 12)
                        .padding(.bottom, 8)
                }
                if !telemetry.snapshot.sensors.fanControlAvailable && !helperInstaller.canInstallInApp {
                    FanHelperAdvancedDisclosure()
                        .font(.caption)
                        .padding(.leading, 48)
                        .padding(.trailing, 12)
                        .padding(.bottom, 9)
                }
            }
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
        .onAppear { helperInstaller.askHelper() }
    }

    /// The button beside "Fan control" has something to do.
    private var offersInstall: Bool {
        helperInstaller.canInstallInApp && FanHelperInstallController.offersInstall(
            for: helperInstaller.helper, fanControlWorks: telemetry.snapshot.sensors.fanControlAvailable
        )
    }

    private var done: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(AtoBrand.good)
                .padding(.top, 20)
            Text("You're all set").font(AtoBrand.heading(24))
            VStack(alignment: .leading, spacing: 12) {
                feature("cursorarrow.click.2", .blue, "Click any stat", "Opens its details, with a switcher for the other modules.")
                feature("command", .gray, "⌘-drag to move", "Hold Command and drag the item to place it anywhere in the menu bar.")
                feature("gearshape.fill", .purple, "Settings", "Right-click the item, or use the button at the bottom of any popover.")
            }
            .padding(.top, 6)
        }
    }

    // MARK: Pieces

    private func header(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(title)).font(AtoBrand.heading(22))
            Text(L(subtitle)).foregroundStyle(.secondary)
        }
    }

    private func feature(_ symbol: String, _ tint: Color, _ title: String, _ detail: String, extra: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 12) {
            SettingsIcon(symbol: symbol, tint: tint, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title)).font(.headline)
                Text(L(detail)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let extra {
                    Text(L(extra)).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: 420, alignment: .leading)
    }

    private func optionRow<Control: View>(
        _ symbol: String, _ tint: Color, _ title: String, _ detail: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: symbol, tint: tint, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(L(title))
                Text(L(detail)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            control()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func isInMenubar(_ id: ModuleID) -> Bool {
        guard let m = settingsStore.settings.modules.first(where: { $0.id == id }) else { return false }
        return m.enabled && (!settingsStore.settings.theme.combinedMode || m.showInCombined)
    }

    private func moduleTile(_ id: ModuleID) -> some View {
        let on = isInMenubar(id)
        let tint = ModuleStyle.tint(for: id)
        return Button {
            guard let i = settingsStore.settings.modules.firstIndex(where: { $0.id == id }) else { return }
            if on {
                // Keep the module in the popover; just take it out of the menu bar.
                settingsStore.settings.modules[i].showInCombined = false
                if !settingsStore.settings.theme.combinedMode { settingsStore.settings.modules[i].enabled = false }
            } else {
                settingsStore.settings.modules[i].enabled = true
                settingsStore.settings.modules[i].showInCombined = true
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: ModuleStyle.symbol(for: id))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(on ? .white : tint)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(on ? tint : tint.opacity(0.14)))
                Text(id.displayName).font(.system(size: 12, weight: .medium))
                Spacer(minLength: 0)
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(on ? tint : Color.secondary.opacity(0.5))
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(on ? tint.opacity(0.1) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(on ? tint.opacity(0.5) : Color.primary.opacity(0.08), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
