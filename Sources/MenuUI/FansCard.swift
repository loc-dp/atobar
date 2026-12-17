import Foundation
import RulesKit
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI

/// The Fans card in the Sensors popover. With a controller it shows the preset picker and, in
/// Manual, per-fan sliders; without one it is read-only.
struct FansCard: View {
    let sensors: SensorsSample
    let tint: Color
    let fanMode: FanModeController?
    let onCheckFanControl: () -> Void
    var onInstallFanControl: (() -> Void)? = nil
    var installTitle: String
    /// Fan control works, but with an old helper.
    var offersUpdate: Bool = false
    var isInstallingFanControl: Bool = false
    var installError: String? = nil

    var body: some View {
        if let fanMode {
            ControlledFansCard(
                sensors: sensors,
                tint: tint,
                fanMode: fanMode,
                onCheckFanControl: onCheckFanControl,
                onInstallFanControl: onInstallFanControl,
                installTitle: installTitle,
                offersUpdate: offersUpdate,
                isInstallingFanControl: isInstallingFanControl,
                installError: installError
            )
        } else {
            FansCardContent(
                sensors: sensors,
                tint: tint,
                mode: nil,
                status: nil,
                controller: nil,
                onCheckFanControl: onCheckFanControl,
                onInstallFanControl: onInstallFanControl,
                installTitle: installTitle,
                offersUpdate: offersUpdate,
                isInstallingFanControl: isInstallingFanControl,
                installError: installError
            )
        }
    }
}

/// Observes the controller so the picker and status follow it. Mode and status are passed by
/// value so the content view sees them change.
private struct ControlledFansCard: View {
    let sensors: SensorsSample
    let tint: Color
    @ObservedObject var fanMode: FanModeController
    let onCheckFanControl: () -> Void
    let onInstallFanControl: (() -> Void)?
    let installTitle: String
    let offersUpdate: Bool
    let isInstallingFanControl: Bool
    let installError: String?

    var body: some View {
        FansCardContent(
            sensors: sensors,
            tint: tint,
            mode: fanMode.mode,
            status: fanMode.status,
            controller: fanMode,
            onCheckFanControl: onCheckFanControl,
            onInstallFanControl: onInstallFanControl,
            installTitle: installTitle,
            offersUpdate: offersUpdate,
            isInstallingFanControl: isInstallingFanControl,
            installError: installError
        )
    }
}

/// A segment of the fan picker.
enum FanChoice: Hashable {
    case preset(FanPreset)
    case manual
}

/// The Fans card's branching logic, apart from the views so it can be tested.
enum FansCardLogic {
    /// The per-fan targets while in Manual; nil in a preset or read-only.
    static func manualTargets(_ mode: FanControlMode?) -> [Int: Double]? {
        if case .manual(let targets) = mode { return targets }
        return nil
    }

    /// True while the controller sets the fans' speed, so a helper error matters.
    static func isDriving(_ status: FanControlStatus?) -> Bool {
        switch status {
        case .preset, .presetWithRule, .rule, .manual, .thermalGuard: return true
        case .automatic, .unavailable, nil: return false
        }
    }

    /// The selected segment; a card without a controller reads as Automatic.
    static func choice(for mode: FanControlMode?) -> FanChoice {
        switch mode {
        case .manual: return .manual
        case .preset(let preset): return .preset(preset)
        case nil: return .preset(.automatic)
        }
    }

    /// The card's trailing status text (an English key; `L` is applied where it is drawn).
    static func statusText(_ status: FanControlStatus?) -> String {
        guard let status else { return "Read-only" }
        switch status {
        case .unavailable: return "Read-only"
        case .automatic: return "Automatic"
        case .preset(let preset): return name(preset)
        case .presetWithRule(let preset): return LF("%@ + rule", L(name(preset)))
        case .rule: return "Rule curve"
        case .manual: return "Manual"
        case .thermalGuard: return "Thermal guard"
        }
    }

    static func statusColor(_ status: FanControlStatus?, tint: Color) -> Color {
        switch status {
        case .thermalGuard: return .red
        case .manual: return .orange
        case .preset, .presetWithRule, .rule: return tint
        default: return .secondary
        }
    }

    static func name(_ preset: FanPreset) -> String {
        switch preset {
        case .automatic: return "Automatic"
        case .silent: return "Silent"
        case .balanced: return "Balanced"
        case .cool: return "Cool"
        case .fullBlast: return "Full Blast"
        }
    }

    /// Where each fan starts when the user enters Manual: its current speed, but never below its minimum.
    static func manualEntryTargets(_ fans: [FanReading]) -> [Int: Double] {
        Dictionary(fans.map { ($0.id, max($0.minRPM, $0.currentRPM)) }, uniquingKeysWith: { a, _ in a })
    }

    /// The slider's value for a fan: its target, else where Manual would start it.
    static func sliderValue(for fan: FanReading, targets: [Int: Double]) -> Double {
        targets[fan.id] ?? max(fan.minRPM, fan.currentRPM)
    }

    /// Apple silicon stops the fans while the Mac is cool.
    static func isOff(_ fan: FanReading) -> Bool { fan.currentRPM < 1 }

    /// The read-only bar's fill.
    static func speedFraction(_ fan: FanReading) -> Double { fan.currentRPM / max(1, fan.maxRPM) }
}

private struct FansCardContent: View {
    let sensors: SensorsSample
    let tint: Color
    let mode: FanControlMode?
    /// nil without a controller: the card is read-only.
    let status: FanControlStatus?
    /// Receives the user's choices.
    let controller: FanModeController?
    let onCheckFanControl: () -> Void
    let onInstallFanControl: (() -> Void)?
    let installTitle: String
    let offersUpdate: Bool
    let isInstallingFanControl: Bool
    let installError: String?
    @State private var syncFans = false

    private var manualTargets: [Int: Double]? { FansCardLogic.manualTargets(mode) }

    private var isManual: Bool { manualTargets != nil }

    /// True while the controller sets the fans' speed, so a helper error matters.
    private var isDriving: Bool { FansCardLogic.isDriving(status) }

    private var choice: Binding<FanChoice> {
        Binding(
            get: { FansCardLogic.choice(for: mode) },
            set: { newChoice in
                guard let controller else { return }
                switch newChoice {
                case .preset(let preset):
                    controller.selectPreset(preset)
                case .manual:
                    guard !isManual else { return }
                    controller.enterManual(currentRPMs: FansCardLogic.manualEntryTargets(sensors.fans))
                }
            }
        )
    }

    private var statusText: String { FansCardLogic.statusText(status) }

    private var statusColor: Color { FansCardLogic.statusColor(status, tint: tint) }

    static func name(_ preset: FanPreset) -> String { FansCardLogic.name(preset) }

    var body: some View {
        PopoverCard(title: "Fans", trailing: statusText, trailingColor: statusColor) {
            if controller != nil {
                FanChoiceBar(
                    options: FanPreset.allCases.map { (FanChoice.preset($0), L(Self.name($0))) }
                        + [(FanChoice.manual, L("Manual"))],
                    selection: choice,
                    tint: tint
                )
                .disabled(!sensors.fanControlAvailable)
            }
            ForEach(sensors.fans) { fan in
                fanRow(fan)
            }
            if let error = sensors.fanControlError, isDriving {
                Label(L(error), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if sensors.fanControlAvailable {
                if isManual && sensors.fans.count > 1 {
                    Toggle("Move all fans together", isOn: $syncFans)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                }
                if offersUpdate, onInstallFanControl != nil { installHint }
            } else {
                installHint
            }
        }
    }

    private func fanRow(_ fan: FanReading) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(L(fan.label)).font(.system(size: 11, weight: .medium))
                Spacer()
                if let target = manualTargets?[fan.id] {
                    Text(LF("target %@", String(Int(target))))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if FansCardLogic.isOff(fan) {
                    Text("Off")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .help("Apple silicon stops the fans while the Mac is cool.")
                } else {
                    Text(verbatim: "\(Int(fan.currentRPM))")
                        .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                    Text("rpm")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            if let controller, let targets = manualTargets, sensors.fanControlAvailable {
                Slider(
                    value: Binding(
                        get: { FansCardLogic.sliderValue(for: fan, targets: targets) },
                        set: { newRPM in
                            let affected = syncFans ? sensors.fans : [fan]
                            for target in affected {
                                controller.setManual(fanIndex: target.id, rpm: target.clampedTargetRPM(newRPM))
                            }
                        }
                    ),
                    in: fan.manualTargetRange,
                    step: 50
                ) {
                    EmptyView()
                } minimumValueLabel: {
                    Text(verbatim: "\(Int(fan.minRPM))").font(.system(size: 8).monospacedDigit()).foregroundStyle(.tertiary)
                } maximumValueLabel: {
                    Text(verbatim: "\(Int(fan.maxRPM))").font(.system(size: 8).monospacedDigit()).foregroundStyle(.tertiary)
                }
                .controlSize(.small)
            } else {
                CapacityBar(fraction: FansCardLogic.speedFraction(fan), color: tint)
            }
        }
    }

    /// Shown while the helper is missing: the preset picker is disabled, so offer one-click setup
    /// when the helper binary is bundled, or point to Settings > Sensors & Fans otherwise. Also offers
    /// the update of an old helper.
    private var installHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let onInstallFanControl {
                HStack(alignment: .center, spacing: 8) {
                    Text(L(sensors.fanControlAvailable
                        ? "Discharge and calibration need the newer helper. The fans keep working with the old one until you update."
                        : "Fan control is off. Enable it to set presets and speeds."))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if isInstallingFanControl {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button(installTitle, action: onInstallFanControl)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Fan control is not set up, so fan speeds are read-only. Source builds can set it up in Settings > Sensors & Fans.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(action: onCheckFanControl) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .help("Check again")
                }
            }
            if let installError {
                Label(installError, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif

/// A segmented control that always fits the card: six equal-width segments whose labels
/// shrink instead of pushing the popover wider (AppKit's segmented picker sizes to its
/// longest labels and overflows the 340 pt popover).
private struct FanChoiceBar: View {
    let options: [(FanChoice, String)]
    @Binding var selection: FanChoice
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { option in
                let selected = option.0 == selection
                Button {
                    selection = option.0
                } label: {
                    Text(option.1)
                        .font(.system(size: 10, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, minHeight: 20)
                        .contentShape(Rectangle())
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(selected ? tint : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.1)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
        .opacity(isEnabled ? 1 : 0.5)
    }
}
