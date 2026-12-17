import Foundation
import SettingsKit
#if os(macOS)
import SwiftUI

/// A schedule as it is being edited, so that a half-made change never reaches the settings.
struct BatteryScheduleDraft: Identifiable, Equatable {
    enum Kind: CaseIterable {
        case topUp, setLimit, calibrate

        var title: String {
            switch self {
            case .topUp: return L("Top Up")
            case .setLimit: return L("Set limit")
            case .calibrate: return L("Calibrate")
            }
        }
    }

    var id: UUID
    var isEnabled = true
    var isDaily = true
    /// `Calendar` weekday numbers. What was chosen stays while Every day is picked.
    var days: Set<Int> = [2, 3, 4, 5, 6]
    var hour = 7
    var minute = 0
    var kind = Kind.topUp
    var limit: Int

    /// A new schedule: every day at 07:00.
    init(limit: Int) {
        id = UUID()
        self.limit = limit
    }

    /// `limit` is what a limit action that this Mac cannot take becomes, and what the other actions offer.
    init(_ schedule: BatterySchedule, limit: Int) {
        id = schedule.id
        isEnabled = schedule.isEnabled
        isDaily = schedule.weekdays.isEmpty
        if !isDaily { days = Set(schedule.weekdays) }
        hour = schedule.hour
        minute = schedule.minute
        self.limit = limit
        switch schedule.action {
        case .topUp: kind = .topUp
        case .setLimit: kind = .setLimit
        case .calibrate: kind = .calibrate
        }
    }

    /// Without a day to run on it would never run.
    var isValid: Bool { isDaily || !days.isEmpty }

    var schedule: BatterySchedule {
        let action: BatterySchedule.Action
        switch kind {
        case .topUp: action = .topUp
        case .setLimit: action = .setLimit(limit)
        case .calibrate: action = .calibrate
        }
        return BatterySchedule(
            id: id, isEnabled: isEnabled, weekdays: isDaily ? [] : days.sorted(), hour: hour, minute: minute, action: action
        )
    }
}

/// The sheet that adds or changes one schedule.
struct BatteryScheduleEditor: View {
    let logic: BatteryPaneLogic
    let twelveHour: Bool
    /// What is stored now. nil for a new schedule.
    let original: BatterySchedule?
    let onSave: (BatterySchedule) -> Void
    @State private var draft: BatteryScheduleDraft
    @State private var isAskingToCalibrate = false
    @Environment(\.dismiss) private var dismiss

    init(
        logic: BatteryPaneLogic, twelveHour: Bool, draft: BatteryScheduleDraft, original: BatterySchedule?,
        onSave: @escaping (BatterySchedule) -> Void
    ) {
        self.logic = logic
        self.twelveHour = twelveHour
        self.original = original
        self.onSave = onSave
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Repeat", selection: $draft.isDaily) {
                        Text("Every day").tag(true)
                        Text("Chosen days").tag(false)
                    }
                    if !draft.isDaily { days }
                    LabeledContent("Time") { time }
                    Picker("Action", selection: $draft.kind) {
                        ForEach(logic.scheduleKinds(including: draft.kind), id: \.self) { Text($0.title).tag($0) }
                    }
                    if draft.kind == .setLimit { limit }
                } footer: {
                    if draft.kind == .calibrate { Text(logic.calibrationQuestion).settingsFooter() }
                }
            }
            .formStyle(.grouped)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!logic.canSave(draft))
                    .confirmationDialog("Calibrate the battery?", isPresented: $isAskingToCalibrate) {
                        Button("Schedule Calibration") { finish() }
                    } message: {
                        Text(logic.calibrationQuestion)
                    }
            }
            .padding(16)
        }
        .frame(width: 440)
    }

    private var days: some View {
        HStack(spacing: 6) {
            ForEach(BatteryPaneLogic.weekdaysInOrder, id: \.self) { day in
                Toggle(
                    BatteryPaneLogic.dayName(day),
                    isOn: Binding(
                        get: { draft.days.contains(day) },
                        set: { if $0 { draft.days.insert(day) } else { draft.days.remove(day) } }
                    )
                )
                .toggleStyle(.button)
                .controlSize(.small)
            }
        }
    }

    private var time: some View {
        HStack(spacing: 4) {
            Picker("Hour", selection: $draft.hour) {
                ForEach(BatterySchedule.hours, id: \.self) {
                    Text(verbatim: BatteryPaneLogic.hourText($0, twelveHour: twelveHour)).tag($0)
                }
            }
            Text(verbatim: ":")
            Picker("Minute", selection: $draft.minute) {
                ForEach(BatterySchedule.minutes, id: \.self) { Text(verbatim: String(format: "%02d", $0)).tag($0) }
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    /// Only what this Mac takes, which the draft's limit already is.
    private var limit: some View {
        Picker("Limit", selection: $draft.limit) {
            ForEach(logic.limitChoices, id: \.self) { Text(verbatim: "\($0)%").tag($0) }
        }
    }

    private func save() {
        if BatteryPaneLogic.asksAboutCalibration(replacing: original, with: draft.schedule) {
            isAskingToCalibrate = true
        } else {
            finish()
        }
    }

    private func finish() {
        onSave(draft.schedule)
        dismiss()
    }
}
#endif
