import AppIntents
import MenuUI
import RulesKit
import SettingsKit

// Battery actions for Shortcuts. They run inside AtoBar and go through the same `BatteryRequests` as links and
// schedules, so an action while battery control is off, or before AtoBar has made its first battery check, does
// nothing and says why. No action turns battery control on. `Scripts/build-app.sh` writes the metadata that
// lists these in Shortcuts. A build signed ad hoc has no team identifier, and linkd then refuses to run them
// ("Unable to get teamId"): they show in Shortcuts but fail, so the README sends such builds to control links.

/// What a Shortcut shows when an action did not happen.
struct BatteryIntentError: Error, CustomLocalizedStringResourceConvertible {
    let text: String

    init(_ failure: BatteryRequestFailure) {
        text = failure.text(reason: BatteryShortcutText.reason)
    }

    /// The text is already localized, so no key is looked up.
    var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: text) }
}

/// The one way the actions below reach battery control.
@MainActor
private enum BatteryShortcut {
    /// Waits for AtoBar to be ready, then carries out `request` as a button would. Returns the limit in force
    /// after a limit request.
    static func perform(_ request: BatteryRequest) async throws -> Int? {
        do {
            return try await BatteryRequests.ready().performForShortcut(request)
        } catch let failure as BatteryRequestFailure {
            throw BatteryIntentError(failure)
        }
    }

    /// For an action that reads only. `requiringReading` waits for the first reading too, within the same 10 s.
    static func state(requiringReading: Bool = false) async throws -> BatteryControlState {
        do {
            return try await BatteryRequests.readyState(requiringReading: requiringReading).1
        } catch let failure as BatteryRequestFailure {
            throw BatteryIntentError(failure)
        }
    }

    /// Whether to ask before `request`, checked before the user is asked anything, so that a question is never
    /// followed by a refusal: control must be on, the Mac able, nothing blocking, and the activity not running
    /// already.
    static func needsQuestion(before request: BatteryRequest) async throws -> Bool {
        do {
            return try await BatteryRequests.ready().needsQuestion(before: request)
        } catch let failure as BatteryRequestFailure {
            throw BatteryIntentError(failure)
        }
    }
}

/// Top Up, discharge and calibrate share one shape: start, or stop what is running.
private func ask(_ request: BatteryRequest, _ intent: some AppIntent) async throws {
    guard let text = BatteryShortcutText.confirmation(for: request),
          try await BatteryShortcut.needsQuestion(before: request) else { return }
    if #available(macOS 15.0, *) {
        try await intent.requestConfirmation(actionName: .continue, dialog: IntentDialog(LocalizedStringResource(stringLiteral: text)))
    } else {
        // Before macOS 15 a confirmation cannot carry a text; the action's own name is what the person sees.
        try await intent.requestConfirmation()
    }
}

struct SetChargeLimitIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Charge Limit"
    static var description = IntentDescription("Sets the battery charge limit. A Mac that offers only some limits uses the nearest one.")
    static var openAppWhenRun = false

    @Parameter(title: "Limit", description: "The charge limit in percent.", default: 80, inclusiveRange: (20, 100))
    var percent: Int

    static var parameterSummary: some ParameterSummary { Summary("Set the charge limit to \(\.$percent)%") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        let limit = try await BatteryShortcut.perform(.setLimit(percent))
        return .result(value: limit ?? percent)
    }
}

struct GetChargeLimitIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Charge Limit"
    static var description = IntentDescription("Returns the battery charge limit in percent.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        // The limit in force, which a Mac with the Apple limit rounds to a value it offers.
        let (requests, state) = try await BatteryRequests.readyState()
        return .result(value: requests.limitInForce(state))
    }
}

struct TopUpIntent: AppIntent {
    static var title: LocalizedStringResource = "Top Up Battery"
    static var description = IntentDescription("Charges the battery to 100% once, past the limit, then returns to the limit.")
    static var openAppWhenRun = false

    @Parameter(title: "Stop", description: "Stop a Top Up that is running instead of starting one.", default: false)
    var stop: Bool

    static var parameterSummary: some ParameterSummary { Summary("Top Up the battery, stop: \(\.$stop)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try await BatteryShortcut.perform(stop ? .stopTopUp : .topUp)
        return .result()
    }
}

struct DischargeIntent: AppIntent {
    static var title: LocalizedStringResource = "Discharge Battery"
    static var description = IntentDescription("Runs the Mac on the battery until it is back at the limit, even with the charger connected. Asks first.")
    static var openAppWhenRun = false

    @Parameter(title: "Stop", description: "Stop a discharge that is running instead of starting one.", default: false)
    var stop: Bool

    static var parameterSummary: some ParameterSummary { Summary("Discharge the battery, stop: \(\.$stop)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        if !stop { try await ask(.discharge, self) }
        _ = try await BatteryShortcut.perform(stop ? .stopDischarge : .discharge)
        return .result()
    }
}

struct CalibrateIntent: AppIntent {
    static var title: LocalizedStringResource = "Calibrate Battery"
    static var description = IntentDescription("Charges to 100%, runs down, charges to 100% again, and takes about 8 hours or more. Asks first.")
    static var openAppWhenRun = false

    @Parameter(title: "Stop", description: "Stop a calibration that is running instead of starting one.", default: false)
    var stop: Bool

    static var parameterSummary: some ParameterSummary { Summary("Calibrate the battery, stop: \(\.$stop)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        if !stop { try await ask(.calibrate, self) }
        _ = try await BatteryShortcut.perform(stop ? .stopCalibration : .calibrate)
        return .result()
    }
}

struct SetSailingIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Sailing"
    static var description = IntentDescription("Turns Sailing on or off: the battery drops a little below the limit before charging again.")
    static var openAppWhenRun = false

    @Parameter(title: "On", description: "Whether Sailing is on.", default: true)
    var on: Bool

    static var parameterSummary: some ParameterSummary { Summary("Set Sailing on: \(\.$on)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try await BatteryShortcut.perform(.sailing(on))
        return .result()
    }
}

/// The states of the MagSafe light that AtoBar can set.
enum MagSafeLightEntity: String, AppEnum {
    case system, off, green, amber, automatic

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "MagSafe Light"
    static var caseDisplayRepresentations: [MagSafeLightEntity: DisplayRepresentation] = [
        .system: "System",
        .off: "Off",
        .green: "Green",
        .amber: "Amber",
        .automatic: "Automatic"
    ]

    var mode: BatteryLEDMode {
        switch self {
        case .system: return .system
        case .off: return .off
        case .green: return .green
        case .amber: return .amber
        case .automatic: return .automatic
        }
    }
}

struct SetMagSafeLightIntent: AppIntent {
    static var title: LocalizedStringResource = "Set MagSafe Light"
    static var description = IntentDescription("Sets the color of the MagSafe light, or leaves it to the system or to AtoBar.")
    static var openAppWhenRun = false

    @Parameter(title: "Light Mode", description: "What the light shows.", default: .system)
    var mode: MagSafeLightEntity

    static var parameterSummary: some ParameterSummary { Summary("Set the MagSafe light to \(\.$mode)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try await BatteryShortcut.perform(.light(mode.mode))
        return .result()
    }
}

struct GetBatteryStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Battery Status"
    static var description = IntentDescription("Returns the charge and what battery control is doing, for example \"76%, holding at 80%\".")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        // Without a reading the status would only say that the battery is being read.
        let state = try await BatteryShortcut.state(requiringReading: true)
        return .result(value: BatteryShortcutText.status(state))
    }
}
