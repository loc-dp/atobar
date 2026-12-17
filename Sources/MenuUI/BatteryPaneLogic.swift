import Foundation
import AtoCore
import RulesKit
import SettingsKit
#if os(macOS)

/// The groups of the pane, in order. The helper is inside Advanced, and has its own value for where an install
/// failure is shown.
enum BatteryPaneSection {
    case control, charging, protection, automation, advanced, helper
}

/// What happens when the limit is reached. One choice, so that Sailing and Run on the charger can never both be on.
enum BatteryChargeMode: CaseIterable {
    case hold, sailing, runOnCharger
}

/// What a change has to go through first.
enum BatteryPaneStep {
    case perform, askAboutLid, installHelper
    /// Not possible now.
    case none
}

struct BatteryPaneRow: Equatable {
    var isOn: Bool
    var isEnabled: Bool
    /// Stands below the title.
    var note: String?
    /// Why it is disabled, where that passes by itself.
    var hint: String?
}

struct BatteryPaneLight: Equatable {
    var mode: BatteryLEDMode
    var isEnabled: Bool
    var note: String?
    var hint: String?
    /// What Automatic does, while it is chosen.
    var footer: String?
}

/// What the pane shows and allows, apart from the views so it can be tested. What the battery is doing comes from
/// `ChargingCardLogic`, so that the pane and the card never disagree. Texts are localized here.
struct BatteryPaneLogic {
    let state: BatteryControlState
    let settings: BatteryPreferences
    var isHelperBusy = false
    /// False in a build without the helper, which is then installed from Terminal.
    var canInstallHelper = true

    private static let dropStep = 5

    var sections: [BatteryPaneSection] {
        guard state.availability != .checking, state.availability != .unsupported, state.capabilities != nil else {
            return [.control]
        }
        return [.control, .charging, .protection, .automation, .advanced]
    }

    /// Whether the MagSafe light is offered, in the charging group.
    var showsLight: Bool { sections.contains(.charging) && state.capabilities?.hardware.hasLED == true }

    /// The switches of Advanced, apart from the helper, which it always shows.
    var advancedSwitches: [BatteryPaneSwitch] {
        guard sections.contains(.advanced), let hardware = state.capabilities?.hardware else { return [] }
        var switches: [BatteryPaneSwitch] = []
        if hardware.canDischarge { switches += [.automaticDischarge, .lidClosed] }
        if offersDisconnectWhenHot { switches.append(.disconnectWhenHot) }
        // Where macOS holds the limit it goes on doing so, and the 80% hold is never used.
        if isDirect, hardware.hasHardware80 { switches.append(.hold80) }
        return switches
    }

    /// Whether the settings below the switch take effect. They are disabled otherwise.
    var isActive: Bool { settings.enabled && state.availability == .on }

    private var isDirect: Bool { state.capabilities?.backend == .direct }
    private var isHelperMissing: Bool { state.helper == .notInstalled || state.helper == .outdated }

    // MARK: Changes

    func step(for change: BatteryPaneChange, isConfirmed: Bool = false) -> BatteryPaneStep {
        switch change {
        case .mode(.hold): return isActive ? .perform : .none
        case .mode(.sailing): return step(for: .turn(.sailing, true), isConfirmed: isConfirmed)
        case .mode(.runOnCharger): return step(for: .turn(.runOnCharger, true), isConfirmed: isConfirmed)
        case .heat(nil): return .perform
        case .heat(.some):
            return settings.heatProtection
                ? (isActive ? .perform : .none) : step(for: .turn(.heatProtection, true), isConfirmed: isConfirmed)
        case .turn(_, false), .light(.system): return .perform
        case .turn(.control, true): guard state.availability == .off else { return .none }
        case .turn(.sailing, true): guard isActive, sailingLowerBound != nil else { return .none }
        case .turn(.disconnectWhenHot, true): guard isActive, settings.heatProtection else { return .none }
        case .turn, .light: guard isActive else { return .none }
        }
        let helper = needsHelper(change) ? helperStep : .perform
        if helper != .none, change == .turn(.lidClosed, true), !isConfirmed { return .askAboutLid }
        return helper
    }

    private var helperStep: BatteryPaneStep {
        if isHelperBusy { return .none }
        switch state.helper {
        case nil: return .none
        case .current: return .perform
        case .notInstalled, .outdated: return canInstallHelper ? .installHelper : .none
        }
    }

    /// Only for a change that turns something on.
    private func needsHelper(_ change: BatteryPaneChange) -> Bool {
        switch change {
        case .turn(let item, _): return usesHelper(item)
        case .mode(.hold), .heat(nil): return false
        case .mode(.sailing): return usesHelper(.sailing)
        case .mode(.runOnCharger): return usesHelper(.runOnCharger)
        case .heat(.some): return !settings.heatProtection && usesHelper(.heatProtection)
        case .light: return true
        }
    }

    /// With its own keys a Mac needs the helper for everything.
    private func usesHelper(_ item: BatteryPaneSwitch) -> Bool {
        switch item {
        case .control, .sailing, .runOnCharger, .heatProtection: return isDirect
        case .controlLinks: return false
        case .disconnectWhenHot, .automaticDischarge, .lidClosed, .hold80: return true
        }
    }

    // MARK: Switches

    func row(_ item: BatteryPaneSwitch) -> BatteryPaneRow {
        if item == .control { return controlRow }
        let isOn = settings[keyPath: item.setting]
        var row = BatteryPaneRow(isOn: isOn, isEnabled: isActive && step(for: .turn(item, !isOn)) != .none)
        if item == .disconnectWhenHot, !settings.heatProtection { row.isEnabled = false }
        row.note = note(item, isOn: isOn)
        if isActive, !isOn, usesHelper(item) { row.hint = helperHint }
        // Why the switch is not available, which it no longer stands next to.
        if item == .disconnectWhenHot, isActive, !settings.heatProtection {
            row.hint = L("Choose a temperature under Protection first.")
        }
        return row
    }

    private var controlRow: BatteryPaneRow {
        let isOn = settings.enabled || state.isTurningOn
        var row = BatteryPaneRow(isOn: isOn, isEnabled: step(for: .turn(.control, !isOn)) != .none)
        switch state.availability {
        case .checking, .on: break
        case .unsupported: row.note = ChargingCardLogic.detail(state)
        case .off where state.isTurningOn: row.note = L("Turning on…")
        case .off:
            row.note = isDirect && isHelperMissing ? needsHelperNote : ChargingCardLogic.detail(state)
            if needsHelper(.turn(.control, true)) { row.hint = helperHint }
        }
        return row
    }

    private func note(_ item: BatteryPaneSwitch, isOn: Bool) -> String? {
        if item == .sailing, sailingLowerBound == nil { return sailingNeedsMore }
        guard isActive, item != .disconnectWhenHot || settings.heatProtection else { return nil }
        if usesHelper(item), isHelperMissing { return isOn ? noEffectNote : needsHelperNote }
        if item == .automaticDischarge, limit >= 100 { return L("Set a limit below 100% first") }
        return nil
    }

    /// Before the click, because a password prompt must not come as a surprise.
    private var needsHelperNote: String {
        let text = L("Needs the AtoBar helper")
        return canInstallHelper ? text + ". " + L("macOS asks for your password once.") : text
    }

    private var noEffectNote: String {
        state.helper == .outdated
            ? L("Has no effect until the AtoBar helper is updated.")
            : L("Has no effect until the AtoBar helper is installed.")
    }

    private var helperHint: String? {
        if isHelperBusy { return L("Waiting for the AtoBar helper…") }
        return state.helper == nil ? L("Checking the AtoBar helper…") : nil
    }

    var light: BatteryPaneLight {
        BatteryPaneLight(
            // Without the helper the light is the system's, whatever was chosen before.
            mode: isHelperMissing ? .system : settings.led,
            isEnabled: step(for: .light(.green)) != .none,
            note: isActive && isHelperMissing ? needsHelperNote : nil,
            hint: isActive ? helperHint : nil,
            footer: !isHelperMissing && settings.led == .automatic
                ? L("Amber while charging, green while holding, off while discharging.") : nil
        )
    }

    // MARK: Charge mode and heat choice

    /// Run on the charger wins where an older configuration has both flags.
    var chargeMode: BatteryChargeMode {
        if settings.runOnCharger { return .runOnCharger }
        return settings.sailing ? .sailing : .hold
    }

    /// One option of the radio group. Disabled for the same reasons as the switch it replaces, and the chosen one
    /// stays enabled so that it can always be read.
    func modeOption(_ mode: BatteryChargeMode) -> BatteryPaneRow {
        let isOn = chargeMode == mode
        var row = BatteryPaneRow(isOn: isOn, isEnabled: isActive && (isOn || step(for: .mode(mode)) != .none))
        let item: BatteryPaneSwitch
        switch mode {
        case .hold: return row
        case .sailing: item = .sailing
        case .runOnCharger: item = .runOnCharger
        }
        row.note = note(item, isOn: isOn)
        if isActive, !isOn, usesHelper(item) { row.hint = helperHint }
        return row
    }

    /// Off, then every threshold.
    var heatChoices: [Int?] { [nil] + BatteryPreferences.heatRange.map { Optional($0) } }

    /// The chosen threshold, nil while heat protection is off. Off keeps the threshold stored for the next time.
    var heatChoice: Int? { settings.heatProtection ? settings.heatThresholdCelsius : nil }

    /// The picker as one row: its note and hint are the ones of the switch it replaces.
    var heatRow: BatteryPaneRow {
        var row = row(.heatProtection)
        // Where choosing a value would go nowhere, as with the helper unknown, busy or not offered, it waits like
        // the switch did.
        row.isEnabled = isActive && (settings.heatProtection || step(for: .heat(settings.heatThresholdCelsius)) != .none)
        return row
    }

    /// What `change` makes of the preferences, for a change that sets more than one field. Both flags of the mode
    /// change together, so that Sailing and Run on the charger are never both on. nil for any other change.
    static func applying(_ change: BatteryPaneChange, to preferences: BatteryPreferences) -> BatteryPreferences? {
        var result = preferences
        switch change {
        case .mode(let mode):
            result.sailing = false
            result.runOnCharger = false
            switch mode {
            case .hold: break
            case .sailing: result.setSailing(true)
            case .runOnCharger: result.setRunOnCharger(true)
            }
        case .heat(let choice):
            result.heatProtection = choice != nil
            if let choice { result.heatThresholdCelsius = choice }
        case .turn, .light:
            return nil
        }
        return result
    }

    // MARK: Control and limit

    /// nil while control is off, where the switch says it.
    var status: (text: String, details: [String])? {
        guard state.availability == .on, let headline = ChargingCardLogic.headline(state) else { return nil }
        return (headline, [ChargingCardLogic.step(state), ChargingCardLogic.detail(state)].compactMap { $0 })
    }

    var failure: String? { ChargingCardLogic.failure(state) }

    var limitNeedsHelper: Bool { ChargingCardLogic.limitNeedsHelper(state) }

    /// From the settings, so that a control follows its own change at once.
    var limit: Int { state.capabilities?.nearestLimit(to: settings.limit) ?? settings.limit }

    var limitChoices: [Int] {
        switch state.capabilities?.backend {
        case .apple(let limits): return limits.sorted()
        case .direct: return Array(BatteryPreferences.limitRange)
        case .some(.none), nil: return []
        }
    }

    var limitRange: String? {
        guard let lowest = limitChoices.first, let highest = limitChoices.last else { return nil }
        return isDirect
            ? LF("Limits from %d%% to %d%%", lowest, highest)
            : LF("Limits from %d%% to %d%%, set by macOS", lowest, highest)
    }

    /// For the question before something that installs the helper.
    var installNote: String? { canInstallHelper ? ChargingCardLogic.installNote(helper: state.helper) : nil }

    // MARK: Run on the charger

    /// What it does, in general terms: the level it holds depends on the Mac and on the battery. A Mac with its
    /// own keys holds the percentage itself, so it has no next level, and it says where to change what waits.
    var runOnChargerHint: String {
        let what = isDirect
            ? L("Holds the battery where it is so the Mac runs on the charger. The limit and Sailing wait while it is on.")
            : L("Holds the battery where it is, or at the next level macOS offers above it, so the Mac runs on the charger. The limit and Sailing wait while it is on.")
        return what + " " + L("Choose another option to change them.")
    }

    // MARK: Sailing

    /// nil where Sailing cannot run.
    var sailingLowerBound: Int? { sailingLowerBound() }

    private func sailingLowerBound(limit: Int? = nil, drop: Int? = nil) -> Int? {
        guard let capabilities = state.capabilities else { return nil }
        var settings = settings
        settings.limit = limit ?? settings.limit
        settings.sailingDrop = drop ?? settings.sailingDrop
        return BatteryPlanner.sailingLowerBound(settings, capabilities)
    }

    private var sailingNeedsMore: String? {
        state.capabilities.flatMap { BatteryPlanner.lowestLimitForSailing(settings, $0) }
            .map { LF("Sailing needs a limit of %d%% or more on this Mac.", $0) }
    }

    /// What it comes to at this limit, which can be less than what was chosen.
    var sailingDrop: Int? { sailingLowerBound.map { limit - $0 } }

    /// The drops that this limit leaves room for.
    var sailingDrops: [Int] {
        let range = BatteryPreferences.sailingDropRange
        return stride(from: range.lowerBound, through: range.upperBound, by: Self.dropStep)
            .filter { sailingLowerBound(drop: $0) == limit - $0 }
    }

    var canSetSailingDrop: Bool { isActive && settings.sailing }
    var canStepSailingDrop: Bool { nextSailingDrop(up: true) != nil || nextSailingDrop(up: false) != nil }

    /// The next choice that changes what the drop comes to at this limit, nil when a step that way would change
    /// nothing. Storing one anyway would lose what was chosen for a higher limit. Near the bottom of the range
    /// the drop that comes to the most can be one that is cut short, as 10 at a limit of 27 on a Mac that stops
    /// at 20.
    func nextSailingDrop(up: Bool) -> Int? {
        guard canSetSailingDrop, let drop = sailingDrop else { return nil }
        let range = BatteryPreferences.sailingDropRange
        let choices = stride(from: range.lowerBound, through: range.upperBound, by: Self.dropStep)
            .compactMap { choice in sailingLowerBound(drop: choice).map { (choice, limit - $0) } }
        return up
            ? choices.first { $0.1 > drop }?.0
            : choices.last { $0.1 < drop }?.0
    }

    // MARK: Heat

    /// With its own keys a Mac pauses the charge at any level, so it never has to cut the power.
    var offersDisconnectWhenHot: Bool { !isDirect && state.capabilities?.hardware.canDischarge == true }

    /// "Off", or the threshold in the user's unit.
    func heatText(_ choice: Int?, in unit: TemperatureUnit) -> String {
        guard let choice else { return L("Off") }
        return StatUnitFormatter.formatTemperature(Double(choice), unit: unit)
    }

    var heatFooter: String {
        guard !isDirect, let lowest = limitChoices.first else {
            return L("Charging starts again once the battery has cooled down.")
        }
        guard offersDisconnectWhenHot else {
            return LF("This Mac can pause charging from %d%% up. Below that it keeps charging.", lowest)
        }
        return LF(
            "This Mac can pause charging from %d%% up. Below that, “Disconnect power when hot”, under Advanced, runs it on the battery until it cools down or has lost %d points, never below %d%%.",
            lowest, BatteryPlanner.heatCutPoints, BatteryPlanner.heatCutLowestPercent
        )
    }

    // MARK: Lid and hold

    /// With the lid closed the heat cut waits as well, where there is one.
    var dischargeFooter: String {
        offersDisconnectWhenHot
            ? L("Automatic discharge runs your Mac on the battery until it is back at the limit, even with the charger connected. Discharge, calibration and “Disconnect power when hot” wait while the lid is closed, unless you allow it here.")
            : L("Automatic discharge runs your Mac on the battery until it is back at the limit, even with the charger connected. Discharge and calibration wait while the lid is closed, unless you allow it here.")
    }

    /// macOS's Optimized Battery Charging switch, shown in Advanced as it really is. nil where this macOS has no calls
    /// to read or change it, and where Advanced is not shown.
    var optimizedChargingSwitch: Bool? {
        sections.contains(.advanced) ? state.optimizedChargingEnabled : nil
    }

    static var optimizedChargingTitle: String { L("Let macOS optimize charging") }

    var optimizedChargingFooter: String {
        L("macOS holds the battery at 80% when it expects you to stay plugged in. With an AtoBar limit you can leave this off.")
    }

    /// At 100% AtoBar holds nothing, so the Mac holds nothing after it quits either.
    var hold80Footer: String {
        let text = L("AtoBar holds your limit only while it runs. With this on, the Mac itself stops charging at 80% after AtoBar quits.")
        return limit >= 100 ? text + " " + L("At a limit of 100% nothing is held.") : text
    }

    var lidQuestion: String {
        [L("The Mac stays awake with the lid closed and can get hot. Do not put it in a bag."), installNote]
            .compactMap { $0 }.joined(separator: " ")
    }

    // MARK: Schedules

    /// "None", "2 on", "2 on, 1 off".
    var scheduleSummary: String {
        let schedules = settings.schedules
        guard !schedules.isEmpty else { return L("None") }
        let on = schedules.filter(\.isEnabled).count
        let off = schedules.count - on
        return off == 0 ? LF("%d on", on) : LF("%d on, %d off", on, off)
    }

    /// Monday first, as a week is read at a glance. Calendar weekday numbers, 1 is Sunday.
    private static let weekdayOrder = [2, 3, 4, 5, 6, 7, 1]

    /// What changing the list needs, Add and Edit. Turning one off or removing it never does.
    var canEditSchedules: Bool { isActive }

    /// A calibration discharges the battery, which not every Mac can.
    var canScheduleCalibration: Bool { state.capabilities?.hardware.canDischarge == true }

    /// Whether the schedule's switch can be turned on.
    func canEnable(_ schedule: BatterySchedule) -> Bool {
        isActive && (schedule.action != .calibrate || canScheduleCalibration)
    }

    /// The action kinds the editor offers. Calibration only where the Mac can discharge.
    var scheduleKinds: [BatteryScheduleDraft.Kind] {
        canScheduleCalibration ? BatteryScheduleDraft.Kind.allCases : [.topUp, .setLimit]
    }

    /// The kinds for a schedule that already has one: a stored calibration stays a choice on a Mac that cannot
    /// discharge, or its picker would show nothing.
    func scheduleKinds(including current: BatteryScheduleDraft.Kind) -> [BatteryScheduleDraft.Kind] {
        BatteryScheduleDraft.Kind.allCases.filter { scheduleKinds.contains($0) || $0 == current }
    }

    /// The sheet can outlive the control that was on when it opened.
    func canSave(_ draft: BatteryScheduleDraft) -> Bool { canEditSchedules && draft.isValid }

    /// A limit this Mac takes, for a new schedule and for one that was written for another Mac.
    func scheduleLimit(near limit: Int) -> Int { state.capabilities?.nearestLimit(to: limit) ?? limit }

    /// A schedule that starts being a calibration asks the Calibrate button's question first, once. One that
    /// already was does not ask again for a change of day or time.
    static func asksAboutCalibration(replacing old: BatterySchedule?, with new: BatterySchedule) -> Bool {
        guard new.isEnabled, new.action == .calibrate else { return false }
        return !(old?.isEnabled == true && old?.action == .calibrate)
    }

    var calibrationQuestion: String { ChargingCardLogic.calibrationQuestion }

    /// `list` with `schedule` in the place of the one with its id, or at the end.
    static func schedules(_ list: [BatterySchedule], saving schedule: BatterySchedule) -> [BatterySchedule] {
        var list = list
        if let index = list.firstIndex(where: { $0.id == schedule.id }) {
            list[index] = schedule
        } else {
            list.append(schedule)
        }
        return list
    }

    /// "Every day at 07:00: Top Up", "Mon, Wed, Fri at 22:30: Set limit to 80%".
    static func scheduleText(_ schedule: BatterySchedule, twelveHour: Bool) -> String {
        LF(
            "%@ at %@: %@", daysText(schedule.weekdays),
            timeText(hour: schedule.hour, minute: schedule.minute, twelveHour: twelveHour), actionText(schedule.action)
        )
    }

    static func daysText(_ weekdays: [Int]) -> String {
        let chosen = Set(weekdays)
        guard !chosen.isEmpty, chosen.count < 7 else { return L("Every day") }
        return weekdayOrder.filter(chosen.contains).map(dayName).joined(separator: ", ")
    }

    /// The short name of a `Calendar` weekday number.
    static func dayName(_ weekday: Int) -> String {
        switch weekday {
        case 2: return L("Mon")
        case 3: return L("Tue")
        case 4: return L("Wed")
        case 5: return L("Thu")
        case 6: return L("Fri")
        case 7: return L("Sat")
        default: return L("Sun")
        }
    }

    static var weekdaysInOrder: [Int] { weekdayOrder }

    static func timeText(hour: Int, minute: Int, twelveHour: Bool) -> String {
        guard twelveHour else { return String(format: "%02d:%02d", hour, minute) }
        return String(format: "%d:%02d %@", hour % 12 == 0 ? 12 : hour % 12, minute, meridiem(hour))
    }

    /// The clock time of a date, in AtoBar's own time format, as the schedules show theirs.
    static func timeText(of date: Date, twelveHour: Bool) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return timeText(hour: parts.hour ?? 0, minute: parts.minute ?? 0, twelveHour: twelveHour)
    }

    /// For the hour menu, which has no minutes.
    static func hourText(_ hour: Int, twelveHour: Bool) -> String {
        guard twelveHour else { return String(format: "%02d", hour) }
        return String(format: "%d %@", hour % 12 == 0 ? 12 : hour % 12, meridiem(hour))
    }

    /// Through the app's language, as every other word of the row is, and not the system's locale.
    private static func meridiem(_ hour: Int) -> String { hour < 12 ? L("AM") : L("PM") }

    /// What VoiceOver says for the Edit and Remove buttons of a row, which would otherwise be the same for every
    /// schedule.
    static func editLabel(_ schedule: BatterySchedule, twelveHour: Bool) -> String {
        LF("Edit %@", scheduleText(schedule, twelveHour: twelveHour))
    }

    static func removeLabel(_ schedule: BatterySchedule, twelveHour: Bool) -> String {
        LF("Remove %@", scheduleText(schedule, twelveHour: twelveHour))
    }

    static func actionText(_ action: BatterySchedule.Action) -> String {
        switch action {
        case .topUp: return L("Top Up")
        case .setLimit(let limit): return LF("Set limit to %d%%", limit)
        case .calibrate: return L("Calibrate")
        }
    }

    var schedulesFooter: String {
        L("A run that was missed by up to 10 minutes, for example during sleep, still happens. A calibration that comes due while the Mac is unplugged is skipped.")
    }

    // MARK: Links

    var linksFooter: String {
        L("Lets other apps and web pages run battery actions through atobar:// links. Discharge and calibration still ask first.")
    }

    // MARK: Helper

    var helperText: String {
        switch state.helper {
        case nil: return L("Checking…")
        case .notInstalled: return L("Not installed")
        case .outdated: return L("Update available")
        case .current: return L("Installed")
        }
    }

    /// nil when there is nothing to install, or nothing to install it from.
    var helperButton: String? {
        guard canInstallHelper, isHelperMissing else { return nil }
        return state.helper == .outdated ? L("Update Helper…") : L("Install Helper…")
    }

    var showsHelperCommand: Bool { !canInstallHelper && isHelperMissing }
    var canRemoveHelper: Bool { state.helper == .current || state.helper == .outdated }

    var helperFooter: String {
        [LF("Needed for: %@.", helperUses), limitWithoutHelper].compactMap { $0 }.joined(separator: " ")
    }

    /// For Sensors & Fans, which asks the same.
    static func removalQuestion(_ state: BatteryControlState) -> String {
        BatteryPaneLogic(state: state, settings: BatteryPreferences()).removalQuestion
    }

    /// Removing or replacing the helper ends what runs before macOS asks for the password, which cannot come
    /// first. So the question says so.
    static func activityEnds(_ activity: BatteryActivity) -> String? {
        switch activity {
        case .none: return nil
        case .topUp: return L("The Top Up that runs now stops.")
        case .discharge: return L("The discharge that runs now stops.")
        case .calibration: return L("The calibration that runs now stops.")
        }
    }

    var removalQuestion: String {
        let hasBattery = state.capabilities.map { $0.backend != .none } ?? false
        return [
            Self.activityEnds(state.activity), LF("This stops working: %@.", helperUses), limitWithoutHelper,
            hasBattery ? L("If charging cannot be put back to normal first, the helper stays and AtoBar says why.") : nil
        ].compactMap { $0 }.joined(separator: " ")
    }

    private var helperUses: String {
        var uses = [L("fan control")]
        if isDirect {
            uses.append(L("battery control"))
        } else if let hardware = state.capabilities?.hardware {
            if hardware.canDischarge { uses += [L("discharge"), L("calibration"), L("disconnecting power when hot")] }
            if hardware.hasLED { uses.append(L("the MagSafe light")) }
        }
        return uses.joined(separator: ", ")
    }

    private var limitWithoutHelper: String? {
        guard case .apple = state.capabilities?.backend else { return nil }
        return L("The charge limit works without the helper on this Mac.")
    }
}
#endif
