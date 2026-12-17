import Foundation
import MenubarKit
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI

/// The real menubar renderer, fed with live telemetry, on a strip that looks
/// like the menu bar. Used in Preferences and the setup assistant so changes
/// are visible before closing the window.
struct MenubarLivePreview: View {
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var telemetry: TelemetryCoordinator

    private var modules: [ModuleConfig] {
        let settings = settingsStore.settings
        return settings.modules
            .filter { $0.enabled && (!settings.theme.combinedMode || $0.showInCombined) }
            .sorted { $0.order < $1.order }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.36, green: 0.47, blue: 0.78), Color(red: 0.62, green: 0.45, blue: 0.70)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    if modules.isEmpty {
                        Text("Nothing in the menu bar")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        MenubarStripView(
                            modules: modules,
                            settings: settingsStore.settings,
                            snapshot: telemetry.snapshot,
                            histories: Dictionary(uniqueKeysWithValues: modules.map { ($0.id, telemetry.menubarHistories(for: $0)) })
                        )
                        .fixedSize()
                    }
                    Image(systemName: "switch.2")
                        .font(.system(size: 12))
                    Text(AppClock.now, style: .time)
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(.regularMaterial)
                Spacer(minLength: 0)
            }
        }
        .frame(height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
        )
    }
}

/// Hosts `MetricRenderView`s in a horizontal stack, the same way the status item does.
private struct MenubarStripView: NSViewRepresentable {
    let modules: [ModuleConfig]
    let settings: AppSettings
    let snapshot: TelemetrySnapshot
    let histories: [ModuleID: (primary: [Double], secondary: [Double])]

    final class Coordinator {
        var layoutKey = ""
        var views: [ModuleID: MetricRenderView] = [:]
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 3
        stack.setHuggingPriority(.required, for: .horizontal)
        return stack
    }

    func updateNSView(_ stack: NSStackView, context: Context) {
        let combined = settings.theme.combinedMode
        let key = modules.map(\.id.rawValue).joined(separator: ",") + (combined ? "|c" : "|s")
        if key != context.coordinator.layoutKey {
            context.coordinator.layoutKey = key
            stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            context.coordinator.views.removeAll()
            stack.spacing = combined ? 3 : 10
            for (index, mod) in modules.enumerated() {
                if combined, index > 0 {
                    stack.addArrangedSubview(MenubarSeparatorView(frame: .zero))
                }
                let view = MetricRenderView(moduleID: mod.id, config: mod, theme: settings.theme, units: settings.units)
                context.coordinator.views[mod.id] = view
                stack.addArrangedSubview(view)
            }
        }
        for mod in modules {
            let history = histories[mod.id] ?? (primary: [], secondary: [])
            context.coordinator.views[mod.id]?.update(
                config: mod,
                theme: settings.theme,
                units: settings.units,
                snapshot: snapshot,
                primaryHistory: history.primary,
                secondaryHistory: history.secondary
            )
        }
    }
}
#endif
