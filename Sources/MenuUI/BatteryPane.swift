import Foundation
import AtoCore
import RulesKit
import SettingsKit
#if os(macOS)
import SwiftUI

/// Settings > Battery. Observes the controller, the installer and the settings, and hands the content what they
/// say.
struct BatteryPane: View {
    @ObservedObject var battery: BatteryController
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var installer: FanHelperInstallController
    let telemetry: TelemetryCoordinator
    let fanMode: FanModeController?

    var body: some View {
        BatteryPaneContent(
            logic: BatteryPaneLogic(
                state: battery.state, settings: settingsStore.settings.battery,
                isHelperBusy: installer.isBusy, canInstallHelper: installer.canInstallInApp
            ),
            unit: settingsStore.settings.units.temperature,
            twelveHour: settingsStore.settings.units.timeFormat == .twelveHour,
            installError: installer.errorMessage,
            actions: .live(
                battery: battery, settingsStore: settingsStore, installer: installer, telemetry: telemetry,
                fanMode: fanMode
            )
        )
        .onAppear {
            askHelper(battery.state.availability)
            // The switch is macOS's, and may have been changed in System Settings since.
            Task { await battery.refreshOptimizedChargingSwitch() }
        }
        .onChange(of: battery.state.availability) { askHelper($0) }
    }

    /// Only a Mac that shows the helper here has to ask for it.
    private func askHelper(_ availability: BatteryControlState.Availability) {
        if availability != .checking, availability != .unsupported { battery.askHelper() }
    }
}

// MARK: - Actions

enum BatteryPaneSwitch: CaseIterable {
    case control, sailing, runOnCharger, heatProtection, disconnectWhenHot, automaticDischarge, lidClosed, hold80, controlLinks

    var setting: WritableKeyPath<BatteryPreferences, Bool> {
        switch self {
        case .control: return \.enabled
        case .sailing: return \.sailing
        case .runOnCharger: return \.runOnCharger
        case .heatProtection: return \.heatProtection
        case .disconnectWhenHot: return \.disconnectWhenHot
        case .automaticDischarge: return \.automaticDischarge
        case .lidClosed: return \.allowLidClosed
        case .hold80: return \.hold80AfterQuit
        case .controlLinks: return \.controlLinks
        }
    }
}

extension BatteryPaneSwitch {
    /// The words of its row. Sailing, Run on the charger and heat protection are chosen as a mode and a picker, so
    /// these are also what VoiceOver and the helper question call them.
    var title: String {
        switch self {
        case .control: return L("Battery control")
        case .sailing: return L("Let the battery drop before charging again")
        case .runOnCharger: return L("Run on the charger")
        case .heatProtection: return L("Pause charging when hotter than")
        case .disconnectWhenHot: return L("Disconnect power when hot")
        case .automaticDischarge: return L("Discharge to the limit automatically")
        case .lidClosed: return L("Keep going with the lid closed")
        case .hold80: return L("Hold 80% after quitting")
        case .controlLinks: return L("Allow control links")
        }
    }
}

/// What may have to wait for a question or for the helper.
enum BatteryPaneChange: Equatable {
    case turn(BatteryPaneSwitch, Bool)
    case light(BatteryLEDMode)
    /// What happens when the limit is reached. Writes Sailing and Run on the charger together.
    case mode(BatteryChargeMode)
    /// The threshold of heat protection, nil for Off.
    case heat(Int?)
}

/// The pane's way out, so that the tests and previews can use it without the app.
struct BatteryPaneActions {
    var perform: (BatteryPaneChange) -> Void
    var setLimit: (Int) -> Void
    var setSailingDrop: (Int) -> Void
    /// The whole list, which is what the settings keep.
    var setSchedules: ([BatterySchedule]) -> Void
    /// Also updates an old helper. Afterwards it makes the change that needed the helper, if the helper is there
    /// and the change is still possible.
    var installHelper: (_ next: BatteryPaneChange?) -> Void
    var removeHelper: () -> Void
    var checkHelperAgain: () -> Void
    /// Turns macOS's Optimized Battery Charging on or off.
    var setOptimizedCharging: (Bool) -> Void

    @MainActor
    static func live(
        battery: BatteryController, settingsStore: SettingsStore, installer: FanHelperInstallController,
        telemetry: TelemetryCoordinator, fanMode: FanModeController?
    ) -> BatteryPaneActions {
        let perform = { (change: BatteryPaneChange) in
            switch change {
            case .mode, .heat:
                guard let result = BatteryPaneLogic.applying(change, to: settingsStore.settings.battery) else { return }
                let runsOnCharger = result.runOnCharger != settingsStore.settings.battery.runOnCharger
                // One write for both flags.
                settingsStore.settings.battery = result
                // The controller also lets what stopped try again, and checks at once.
                if runsOnCharger { battery.setRunOnCharger(result.runOnCharger) }
            case .turn(.control, let isOn): battery.setEnabled(isOn)
            case .turn(.runOnCharger, let isOn): battery.setRunOnCharger(isOn)
            case .turn(.sailing, let isOn): settingsStore.settings.battery.setSailing(isOn)
            case .turn(let item, let isOn): settingsStore.settings.battery[keyPath: item.setting] = isOn
            case .light(let mode): battery.setLED(mode)
            }
        }
        return BatteryPaneActions(
            perform: perform,
            setLimit: { battery.setLimit($0) },
            setSailingDrop: {
                let range = BatteryPreferences.sailingDropRange
                settingsStore.settings.battery.sailingDrop = min(max($0, range.lowerBound), range.upperBound)
            },
            setSchedules: { settingsStore.settings.battery.schedules = $0 },
            installHelper: { next in
                installer.install(telemetry: telemetry) { isCurrent in
                    guard isCurrent, let next else { return }
                    let logic = BatteryPaneLogic(state: battery.state, settings: settingsStore.settings.battery)
                    if logic.step(for: next, isConfirmed: true) == .perform { perform(next) }
                }
            },
            removeHelper: { installer.uninstall(telemetry: telemetry, fanMode: fanMode, battery: battery) },
            checkHelperAgain: { installer.checkAgain(telemetry: telemetry) },
            setOptimizedCharging: { isOn in Task { await battery.setOptimizedCharging(enabled: isOn) } }
        )
    }
}

// MARK: - Views

struct BatteryPaneContent: View {
    let logic: BatteryPaneLogic
    let unit: TemperatureUnit
    var twelveHour = false
    var installError: String?
    let actions: BatteryPaneActions

    @State private var isAskingAboutLid = false
    @State private var isAskingToRemove = false
    @State private var isEditingSchedules = false
    /// Not remembered: Advanced is closed whenever the pane is opened.
    @State private var isAdvancedOpen = false
    @State private var editing: BatteryScheduleDraft?
    /// The calibration schedule whose switch waits for the answer.
    @State private var enabling: BatterySchedule?
    /// Where the install was asked for, which is where its failure is shown.
    @State private var installedFrom = BatteryPaneSection.helper

    private var state: BatteryControlState { logic.state }

    var body: some View {
        Form {
            ForEach(logic.sections, id: \.self) { section in
                switch section {
                case .control: control
                case .charging: charging
                case .protection: protection
                case .automation: automation
                // The helper is inside Advanced, and is not a group of its own.
                case .advanced, .helper: advanced
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isEditingSchedules) { scheduleSheet }
        // A failure that belongs to Advanced, or that did not start in this pane, is shown inside it.
        .onAppear { openAdvancedForFailure() }
        .onChange(of: installError) { _ in openAdvancedForFailure() }
    }

    private func openAdvancedForFailure() {
        if installError != nil, installedFrom == .advanced || installedFrom == .helper { isAdvancedOpen = true }
    }

    // MARK: Control

    private var control: some View {
        Section {
            toggle(.control, from: .control)
            if let status = logic.status {
                LabeledContent {
                    Text(status.text)
                        .foregroundStyle(ChargingCardLogic.headlineColor(state, tint: ModuleStyle.tint(for: .power)))
                } label: {
                    title(L("Status"), status.details)
                }
            }
            if let failure = logic.failure {
                warning(failure)
                if ChargingCardLogic.showsRestoreCommand(state) { RestoreCommand() }
            }
            installFailure(.control)
        }
    }

    // MARK: When plugged in

    private var charging: some View {
        Section {
            if !logic.limitChoices.isEmpty { limit.disabled(!logic.isActive) }
            modeGroup
            if logic.chargeMode == .sailing, let drop = logic.sailingDrop, let lower = logic.sailingLowerBound {
                LabeledContent {
                    stepped("\(drop)%") {
                        // A direction without a step is disabled on its own.
                        Stepper(
                            "Drop",
                            onIncrement: logic.nextSailingDrop(up: true).map { next in { actions.setSailingDrop(next) } },
                            onDecrement: logic.nextSailingDrop(up: false).map { next in { actions.setSailingDrop(next) } }
                        )
                        .disabled(!logic.canStepSailingDrop)
                    }
                } label: {
                    title(L("Drop"), [LF("Charges again at %d%%", lower)])
                }
                .disabled(!logic.canSetSailingDrop)
            }
            if logic.showsLight { light }
            installFailure(.charging)
        } header: {
            Text("When plugged in")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                switch logic.chargeMode {
                case .hold: EmptyView()
                case .sailing:
                    Text("The battery moves between the limit and a lower level, so it charges less often. This mostly helps Macs that are often unplugged.")
                        .settingsFooter()
                case .runOnCharger: Text(logic.runOnChargerHint).settingsFooter()
                }
                if logic.showsLight, let footer = logic.light.footer { Text(footer).settingsFooter() }
            }
        }
    }

    @ViewBuilder private var limit: some View {
        let label = title(
            L("Charge limit"),
            [logic.limitRange, logic.limitNeedsHelper ? L("On this Mac the limit needs the AtoBar helper.") : nil]
                .compactMap { $0 }
        )
        if logic.limitChoices.count <= 10 {
            Picker(selection: Binding(get: { logic.limit }, set: actions.setLimit)) {
                ForEach(logic.limitChoices, id: \.self) { Text(verbatim: "\($0)%").tag($0) }
            } label: {
                label
            }
        } else {
            LabeledContent {
                LimitSlider(limit: logic.limit, choices: logic.limitChoices, onChange: actions.setLimit)
            } label: {
                label
            }
        }
    }

    /// Radio buttons of its own, because a radio group `Picker` cannot disable one option.
    private var modeGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The container carries the label for VoiceOver, so that it is not read twice.
            Text("When the limit is reached").fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            ForEach(Array(BatteryChargeMode.allCases.enumerated()), id: \.element) { index, mode in
                RadioOption(
                    row: logic.modeOption(mode), title: modeTitle(mode),
                    position: LF("%d of %d", index + 1, BatteryChargeMode.allCases.count)
                ) {
                    request(.mode(mode), from: .charging)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("When the limit is reached"))
    }

    private func modeTitle(_ mode: BatteryChargeMode) -> String {
        switch mode {
        case .hold: return L("Hold at the limit")
        case .sailing:
            return logic.sailingLowerBound.map { LF("Let it drop, charge again at %d%%", $0) }
                ?? L("Let the battery drop before charging again")
        case .runOnCharger: return L("Run on the charger")
        }
    }

    private var light: some View {
        let light = logic.light
        return Picker(selection: Binding(get: { light.mode }, set: { request(.light($0), from: .charging) })) {
            ForEach(BatteryLEDMode.allCases, id: \.self) { mode in Text(L(mode.title)).tag(mode) }
        } label: {
            title(L("MagSafe light"), [light.note].compactMap { $0 })
        }
        .disabled(!light.isEnabled)
        .hint(light.hint)
    }

    // MARK: Protection

    private var protection: some View {
        Section {
            let row = logic.heatRow
            Picker(selection: Binding(get: { logic.heatChoice }, set: { request(.heat($0), from: .protection) })) {
                ForEach(logic.heatChoices, id: \.self) { choice in
                    Text(logic.heatText(choice, in: unit)).tag(choice)
                }
            } label: {
                title(L("Pause charging when hotter than"), [row.note].compactMap { $0 })
            }
            .disabled(!row.isEnabled)
            .hint(row.hint)
            installFailure(.protection)
        } header: {
            Text("Protection")
        } footer: {
            Text(logic.heatFooter).settingsFooter()
        }
    }

    // MARK: Automation

    private var automation: some View {
        Section {
            LabeledContent {
                HStack(spacing: 8) {
                    Text(logic.scheduleSummary).foregroundStyle(.secondary)
                    Button("Edit…") { isEditingSchedules = true }
                }
            } label: {
                Text("Schedules")
            }
            toggle(.controlLinks, from: .automation)
        } header: {
            Text("Automation")
        } footer: {
            Text(logic.linksFooter).settingsFooter()
        }
    }

    /// Today's list and editor, in a sheet of its own.
    private var scheduleSheet: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(logic.settings.schedules) { schedule in scheduleRow(schedule) }
                    if logic.settings.schedules.isEmpty {
                        Text("No schedules").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Schedules")
                } footer: {
                    Text(logic.schedulesFooter).settingsFooter()
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Add Schedule…") { editing = BatteryScheduleDraft(limit: logic.limit) }
                    .disabled(!logic.canEditSchedules)
                Spacer()
                Button("Done") { isEditingSchedules = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 340)
        .onExitCommand { isEditingSchedules = false }
        .sheet(item: $editing) { draft in
            BatteryScheduleEditor(
                logic: logic, twelveHour: twelveHour, draft: draft,
                original: logic.settings.schedules.first { $0.id == draft.id }
            ) { saved in
                actions.setSchedules(BatteryPaneLogic.schedules(logic.settings.schedules, saving: saved))
            }
        }
        .confirmationDialog(
            "Calibrate the battery?",
            isPresented: Binding(get: { enabling != nil }, set: { if !$0 { enabling = nil } }),
            presenting: enabling
        ) { schedule in
            Button("Schedule Calibration") { setEnabled(schedule, true) }
        } message: { _ in
            Text(logic.calibrationQuestion)
        }
    }

    private func scheduleRow(_ schedule: BatterySchedule) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { schedule.isEnabled },
                set: { isOn in
                    if BatteryPaneLogic.asksAboutCalibration(replacing: schedule, with: enabled(schedule, isOn)) {
                        enabling = schedule
                    } else {
                        setEnabled(schedule, isOn)
                    }
                }
            )) {
                Text(BatteryPaneLogic.scheduleText(schedule, twelveHour: twelveHour))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!schedule.isEnabled && !logic.canEnable(schedule))
            Spacer(minLength: 0)
            Button("Edit") {
                let limit: Int
                if case .setLimit(let chosen) = schedule.action { limit = chosen } else { limit = logic.limit }
                editing = BatteryScheduleDraft(schedule, limit: logic.scheduleLimit(near: limit))
            }
            .disabled(!logic.canEditSchedules)
            .accessibilityLabel(BatteryPaneLogic.editLabel(schedule, twelveHour: twelveHour))
            Button("Remove", role: .destructive) {
                actions.setSchedules(logic.settings.schedules.filter { $0.id != schedule.id })
            }
            .accessibilityLabel(BatteryPaneLogic.removeLabel(schedule, twelveHour: twelveHour))
        }
    }

    private func enabled(_ schedule: BatterySchedule, _ isOn: Bool) -> BatterySchedule {
        var schedule = schedule
        schedule.isEnabled = isOn
        return schedule
    }

    private func setEnabled(_ schedule: BatterySchedule, _ isOn: Bool) {
        actions.setSchedules(BatteryPaneLogic.schedules(logic.settings.schedules, saving: enabled(schedule, isOn)))
    }

    // MARK: Advanced

    private var advanced: some View {
        Section {
            DisclosureGroup(L("Advanced"), isExpanded: $isAdvancedOpen) {
                ForEach(logic.advancedSwitches, id: \.self) { item in
                    toggle(item, from: .advanced)
                        // Only the lid switch asks.
                        .confirmationDialog(
                            "Keep going with the lid closed?",
                            isPresented: item == .lidClosed ? $isAskingAboutLid : .constant(false)
                        ) {
                            Button("Turn On") { request(.turn(.lidClosed, true), from: .advanced, isConfirmed: true) }
                        } message: {
                            Text(logic.lidQuestion)
                        }
                }
                if let isOn = logic.optimizedChargingSwitch {
                    Toggle(BatteryPaneLogic.optimizedChargingTitle, isOn: Binding(
                        get: { isOn }, set: { actions.setOptimizedCharging($0) }
                    ))
                    Text(logic.optimizedChargingFooter).settingsFooter()
                }
                installFailure(.advanced)
                if logic.advancedSwitches.contains(.automaticDischarge) {
                    Text(logic.dischargeFooter).settingsFooter()
                }
                if logic.advancedSwitches.contains(.hold80) { Text(logic.hold80Footer).settingsFooter() }
                helper
            }
        }
    }

    @ViewBuilder private var helper: some View {
        LabeledContent("AtoBar helper") {
            HStack(spacing: 6) {
                if let helper = state.helper {
                    Circle().fill(helper == .current ? AtoBrand.good : AtoBrand.warn).frame(width: 8, height: 8)
                }
                Text(logic.helperText)
            }
        }
        if let button = logic.helperButton {
            LabeledContent("Setup") {
                HStack(spacing: 8) {
                    if logic.isHelperBusy { ProgressView().controlSize(.small) }
                    Button(button) {
                        installedFrom = .helper
                        actions.installHelper(nil)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(logic.isHelperBusy)
                }
            }
        }
        if logic.showsHelperCommand {
            FanHelperAdvancedDisclosure()
            LabeledContent("Status") {
                Button("Check Again", action: actions.checkHelperAgain)
            }
        }
        if logic.canRemoveHelper {
            LabeledContent("Remove") {
                HStack(spacing: 8) {
                    if logic.isHelperBusy, logic.helperButton == nil { ProgressView().controlSize(.small) }
                    Button("Remove Helper…", role: .destructive) { isAskingToRemove = true }
                        .disabled(logic.isHelperBusy)
                        .confirmationDialog("Remove the AtoBar helper?", isPresented: $isAskingToRemove) {
                            Button("Remove Helper", role: .destructive) {
                                installedFrom = .helper
                                actions.removeHelper()
                            }
                        } message: {
                            Text(logic.removalQuestion)
                        }
                }
            }
        }
        installFailure(.helper)
        Text(logic.helperFooter).settingsFooter()
    }

    // MARK: Parts

    private func request(_ change: BatteryPaneChange, from section: BatteryPaneSection, isConfirmed: Bool = false) {
        switch logic.step(for: change, isConfirmed: isConfirmed) {
        case .perform:
            actions.perform(change)
        case .askAboutLid:
            isAskingAboutLid = true
        case .installHelper:
            installedFrom = section
            actions.installHelper(change)
        case .none:
            break
        }
    }

    private func toggle(_ item: BatteryPaneSwitch, from section: BatteryPaneSection) -> some View {
        let row = logic.row(item)
        return Toggle(isOn: Binding(
            get: { row.isOn },
            set: { request(.turn(item, $0), from: section) }
        )) {
            title(item.title, [row.note].compactMap { $0 })
        }
        .disabled(!row.isEnabled)
        .hint(row.hint)
    }

    private static func section(of item: BatteryPaneSwitch) -> BatteryPaneSection {
        switch item {
        case .control: return .control
        case .sailing, .runOnCharger: return .charging
        case .heatProtection: return .protection
        case .disconnectWhenHot, .automaticDischarge, .lidClosed, .hold80: return .advanced
        case .controlLinks: return .automation
        }
    }

    private func stepped(_ value: String, @ViewBuilder _ stepper: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(value).monospacedDigit()
            stepper().labelsHidden().accessibilityValue(value)
        }
    }

    private func title(_ text: String, _ notes: [String]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(text).fixedSize(horizontal: false, vertical: true)
            ForEach(notes, id: \.self) { Text($0).settingsFooter() }
        }
    }

    @ViewBuilder private func installFailure(_ section: BatteryPaneSection) -> some View {
        if let installError, installedFrom == section { warning(installError) }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            // It can contain a command to run.
            .textSelection(.enabled)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One option of a radio group, with the state, the reason and the VoiceOver traits that go with it.
private struct RadioOption: View {
    let row: BatteryPaneRow
    let title: String
    /// "2 of 3".
    let position: String
    let choose: () -> Void

    var body: some View {
        Button {
            if !row.isOn { choose() }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: row.isOn ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(row.isOn ? AtoBrand.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fixedSize(horizontal: false, vertical: true)
                    if let note = row.note { Text(note).settingsFooter() }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!row.isEnabled)
        .hint(row.hint)
        .accessibilityElement(children: .combine)
        // The system has no radio role before macOS 14, so the position is said as a value: "selected, 2 of 3".
        .accessibilityValue(position)
        .accessibilityAddTraits(row.isOn ? [.isButton, .isSelected] : .isButton)
    }
}

/// For a Mac that takes any limit. Only the value at the end of a drag is sent.
private struct LimitSlider: View {
    let limit: Int
    let choices: [Int]
    let onChange: (Int) -> Void
    @State private var dragged: Int?
    @State private var isDragging = false

    var body: some View {
        let shown = dragged ?? limit
        HStack(spacing: 8) {
            Slider(
                value: Binding(get: { Double(shown) }, set: move),
                in: Double(choices.first ?? 0)...Double(choices.last ?? 100)
            ) {
                Text("Charge limit")
            } onEditingChanged: { isDragging in
                self.isDragging = isDragging
                if !isDragging, let dragged {
                    onChange(dragged)
                    self.dragged = nil
                }
            }
            .labelsHidden()
            .frame(width: 180)
            .accessibilityValue(Text(verbatim: "\(shown)%"))
            Text(verbatim: "\(shown)%")
                .monospacedDigit()
                .frame(width: 42, alignment: .trailing)
        }
    }

    private func move(to value: Double) {
        guard let choice = ChargeLimitSteps.nearest(to: value, in: choices) else { return }
        // The keyboard moves it without a drag.
        if isDragging { dragged = choice } else if choice != limit { onChange(choice) }
    }
}
#endif
