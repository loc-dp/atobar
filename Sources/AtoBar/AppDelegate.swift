import Combine
import Foundation
import MenubarKit
import MenuUI
import RulesKit
import SettingsKit
import AtoCore
import TimeWeatherKit
import UserNotifications
#if os(macOS)
import AppKit
import SwiftUI

@MainActor
public final class AtoBarAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var settingsStore: SettingsStore!
    private var telemetry: TelemetryCoordinator!
    private var weatherService: WeatherService!
    private var timeCalendar: TimeCalendarService!
    private var ruleCoordinator: RuleCoordinator!
    private var fanMode: FanModeController!
    private var battery: BatteryController!
    private var batteryRequests: BatteryRequests!
    private var batterySchedules: BatteryScheduleRunner!
    private let quitSequence = QuitSequence()
    private var hotkeyMonitor: HotkeyMonitor!
    private var statusItemManager: StatusItemManager!
    private var hudController: FloatingHUDController!

    private var preferencesWindow: NSWindow?
    private var preferencesNavigation = PreferencesNavigation()
    private var wizardWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []
    private var didCheckLeftoverManualFans = false
    /// Undoing what a crashed battery session left. Whatever starts to change the battery waits for this.
    private var batteryRecovery: Task<Void, Never>?
    private var lastAccessibilityTrusted = AXIsProcessTrusted()
    /// Profile files opened from Finder. Kept until the settings store exists (a file that
    /// launches the app arrives before `applicationDidFinishLaunching`) and while an alert is up.
    private var pendingProfileURLs: [URL] = []
    private var isConfirmingProfile = false
    /// Control links opened from outside. Kept until the battery has been checked for the first time (a link that
    /// launches the app arrives before the controller exists) and while a confirmation is up.
    private var pendingLinks = BatteryLinkQueue()
    private var isProcessingLinks = false
    private var didSayControlIsOff = false
    /// Lock, screen and sleep observers, removed on terminate.
    private var systemObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Before anything reads or changes the battery, the fans or the settings.
        waitForTurn()
    }

    /// Starts at once unless an older copy runs. While that one may still be quitting, this looks again four times
    /// a second and keeps the main thread free.
    private func waitForTurn() {
        let replaces = LaunchTurn.replacedCopy(in: ProcessInfo.processInfo.arguments)
        let began = Date()
        // True once decided.
        let decide: () -> Bool = { [weak self] in
            switch Self.launchTurn(replaces: replaces, waited: Date().timeIntervalSince(began)) {
            case .wait:
                return false
            case .start:
                self?.startUp()
            case .giveWay(let pid):
                NSRunningApplication(processIdentifier: pid)?.activate(options: [])
                NSApp.terminate(nil)
            }
            return true
        }
        guard !decide() else { return }
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            MainActor.assumeIsolated {
                if decide() { timer.invalidate() }
            }
        }
    }

    /// Without a bundle identifier, as under `swift run`, there are no other copies to find.
    private static func launchTurn(replaces: Int32?, waited: TimeInterval) -> LaunchTurn.Decision {
        guard let identifier = Bundle.main.bundleIdentifier,
              let me = ProcessIdentityReader.read(pid: getpid()) else { return .start }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { !$0.isTerminated }
            .compactMap { ProcessIdentityReader.read(pid: $0.processIdentifier) }
        return LaunchTurn.decide(me: me, others: others, replaces: replaces, waited: waited)
    }

    private func startUp() {
        // Bring over config and menu bar positions from the app's old name (StatBar).
        let migrated = LegacyMigration.runIfNeeded()
        batteryRecovery = Task.detached(priority: .userInitiated) { await BatteryRecovery.runAtLaunch() }
        AtoBrand.registerFonts()
        NSApp.mainMenu = MainMenu.make(settingsTarget: self, settingsAction: #selector(openSettingsFromMenu))
        let store = SettingsStore()
        if migrated, store.settings.openAtLogin {
            // The login item belonged to the old bundle id; register the new app.
            store.setOpenAtLogin(true)
        }
        let coord = TelemetryCoordinator(settingsStore: store)
        let weather = WeatherService()
        let cal = TimeCalendarService()
        let rules = RuleCoordinator()
        let fans = FanModeController(
            fanControl: coord.fanControl,
            initialPreset: store.settings.fanPreset,
            onPresetChosen: { store.settings.fanPreset = $0 }
        )
        let battery = BatteryController(dependencies: .live(), settingsStore: store)
        let hotkeys = HotkeyMonitor()
        let manager = StatusItemManager(settingsStore: store, telemetry: coord, weatherService: weather)

        self.settingsStore = store
        self.telemetry = coord
        self.weatherService = weather
        self.timeCalendar = cal
        self.ruleCoordinator = rules
        self.fanMode = fans
        self.battery = battery
        let requests = BatteryRequests(controller: battery, settingsStore: store)
        self.batteryRequests = requests
        // Shortcuts run outside the views and reach battery control through this.
        BatteryRequests.shared = requests
        self.batterySchedules = BatteryScheduleRunner(
            requests: requests, settingsStore: store, now: Date.init,
            notify: { [weak self] in self?.postNotice($0.message) }
        )
        self.hotkeyMonitor = hotkeys
        self.statusItemManager = manager

        manager.popoverContentBuilder = { [weak self] moduleID in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(
                ModulePopoverRoot(
                    moduleID: moduleID,
                    telemetry: self.telemetry,
                    settingsStore: self.settingsStore,
                    timeCalendar: self.timeCalendar,
                    weatherService: self.weatherService,
                    fanMode: self.fanMode,
                    battery: self.battery,
                    onOpenPreferences: { [weak self] in self?.showPreferences() },
                    onOpenBatterySettings: { [weak self] in self?.showPreferences(pane: "battery") }
                )
            )
        }
        manager.onOpenPreferences = { [weak self] in self?.showPreferences() }
        manager.onQuit = { NSApplication.shared.terminate(nil) }

        let hud = FloatingHUDController(telemetry: coord, settingsStore: store)
        self.hudController = hud
        manager.hudMenuState = { [weak self] in
            guard let self else { return (false, false) }
            let hud = self.settingsStore.settings.hud
            return (hud.enabled, hud.clickThrough)
        }
        hud.onOpenModule = { [weak self] mod in self?.statusItemManager.openPopover(for: mod) }
        manager.onToggleHUD = { [weak self] in self?.settingsStore.settings.hud.enabled.toggle() }
        manager.onToggleHUDClickThrough = { [weak self] in self?.settingsStore.settings.hud.clickThrough.toggle() }
        // Applied now, before `coord.start()` below, so the first tick already samples the HUD's modules.
        applyHUD(store.settings.hud)
        store.$settings
            .map(\.hud)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] prefs in self?.applyHUD(prefs) }
            .store(in: &cancellables)

        rules.onOpenModuleMenu = { [weak self] mod in
            self?.statusItemManager.openPopover(for: mod)
        }
        rules.requestNotificationPermissions()
        if let notice = store.startupNotice {
            postNotice(notice)
        }

        // Not `state.isAdapterPaused`: macOS can report battery power before the helper has answered, and that
        // would look like an unplugged charger.
        battery.onAdapterPause = { [weak self] in self?.telemetry.adapterPausedByAtoBar = $0 }
        battery.onNotice = { [weak self] in self?.postNotice($0.message) }
        // The limit goes into history and charts only while the charger is known to hold it.
        battery.$state
            .map(\.recordedChargeLimit)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.telemetry.chargeLimit = $0 }
            .store(in: &cancellables)
        // A link that arrived before the first battery check is looked at again once it is done.
        battery.$state
            .map(\.availability)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.processPendingLinks() }
            .store(in: &cancellables)
        FanHelperInstallController.shared.follow(battery)
        battery.start(after: batteryRecovery)
        batterySchedules.start()

        // The main dispatch queue, not RunLoop.main: the run loop's default mode pauses while a
        // menu is open or a window is dragged, and fan curves must keep running then.
        coord.$snapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snap in
                guard let self else { return }
                // A snapshot delivered after willSleep, or while quitting waits for the battery, must not
                // let the fan controller take the fans back right after they were released.
                guard self.telemetry.samplingMode != .stopped, !self.quitSequence.hasBegun else { return }
                self.restoreLeftoverManualFans(snapshot: snap)
                self.ruleCoordinator.processTick(
                    rules: self.settingsStore.settings.rules,
                    snapshot: snap,
                    temperatureUnit: self.settingsStore.settings.units.temperature
                )
                // Every tick, so the Fans card status leaves "unavailable" even when Automatic.
                self.fanMode.tick(snapshot: snap, ruleDemandPercent: self.ruleCoordinator.fanDemandPercent)
            }
            .store(in: &cancellables)

        // The global key monitor runs for every keystroke system-wide, so it is installed only
        // while an enabled rule listens for a hotkey.
        updateHotkeyMonitoring(rules: store.settings.rules)
        store.$settings
            .map(\.rules)
            .map(HotkeyRules.hasActiveRule)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateHotkeyMonitoring(rules: self.settingsStore.settings.rules)
            }
            .store(in: &cancellables)

        // A global monitor installed before Accessibility was granted stays deaf after the grant,
        // so reinstall it when the user returns from System Settings with access newly allowed.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                let trusted = AXIsProcessTrusted()
                defer { self.lastAccessibilityTrusted = trusted }
                guard trusted, !self.lastAccessibilityTrusted else { return }
                self.hotkeyMonitor.stop()
                self.updateHotkeyMonitoring(rules: self.settingsStore.settings.rules)
            }
            .store(in: &cancellables)

        coord.onSamplingModeChange = { [weak self] from, to in
            self?.ruleCoordinator.samplingModeChanged(from: from, to: to)
        }
        updateRuleSampling(rules: store.settings.rules)
        store.$settings
            .map(\.rules)
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] rules in self?.updateRuleSampling(rules: rules) }
            .store(in: &cancellables)
        // Delivered on the next run loop pass, after `mode` has changed, so needsSensors is current.
        fans.$mode
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateRuleSampling(rules: self.settingsStore.settings.rules)
            }
            .store(in: &cancellables)
        observeSystemState()

        // Inert unless Info.plist names an update repository and the user turned weekly checks on.
        UpdateController.shared.onUpdateFound = { [weak self] version in
            self?.postNotice(LF("AtoBar %@ is available. Open Settings > About to see the release page.", version))
        }
        UpdateController.shared.start(settingsStore: store)

        coord.start()
        if let raw = UserDefaults.standard.string(forKey: "AtoBarOpenPopover"), let id = ModuleID(rawValue: raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { manager.openPopover(id) }
        }
        store.$settings
            .map(\.sampleIntervalSeconds)
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.telemetry.start() }
            .store(in: &cancellables)
        // Not dropping the first value: it starts the service at launch, and later changes
        // (enable, city, refresh interval) take effect without a relaunch.
        store.$settings
            .map(WeatherRunConfig.init(settings:))
            .removeDuplicates()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] config in self?.applyWeather(config) }
            .store(in: &cancellables)

        if !store.settings.hasCompletedSetup {
            showSetupWizard()
        }
        processPendingProfiles()
        processPendingLinks()
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        pendingProfileURLs.append(contentsOf: ProfileFile.profiles(in: urls))
        for request in urls.compactMap(BatteryLink.request(for:)) {
            pendingLinks.enqueue(request, now: Date())
        }
        processPendingProfiles()
        processPendingLinks()
    }

    /// Carries out the queued control links in turn, if the user turned links on and battery control is on. A
    /// link never turns either on. Does nothing before launch has finished, and while the first battery check is
    /// pending; both call this again.
    private func processPendingLinks() {
        guard settingsStore != nil, battery != nil, !isProcessingLinks else { return }
        isProcessingLinks = true
        defer { isProcessingLinks = false }
        // The confirmation's modal loop can receive more open events, which append to the queue.
        while let request = pendingLinks.first(now: Date()) {
            switch linkAdmission() {
            case .wait:
                return
            case .ignore:
                pendingLinks.removeFirst()
            case .controlOff:
                pendingLinks.removeFirst()
                // Once per launch, so that a page opening links cannot fill the notification centre.
                if !didSayControlIsOff {
                    didSayControlIsOff = true
                    postNotice(L("Battery control is off in AtoBar."))
                }
            case .run:
                pendingLinks.removeFirst()
                if BatteryLink.needsConfirmation(request) {
                    // No question that the answer cannot lead to anything: on a Mac that cannot, while unplugged
                    // or blocked, or while another activity runs, the link is dropped without a word.
                    guard batteryRequests.refusal(to: request, replacing: false) == nil else { continue }
                    guard confirmLink(request) else {
                        pendingLinks.cancelled(now: Date())
                        continue
                    }
                    pendingLinks.confirmed(request)
                    // Settings cannot change while the alert is up, but its answer is only a click: ask again.
                    guard linkAdmission() == .run else { continue }
                }
                // A link never ends an activity that runs: a page must not cost the user a calibration. Any
                // result but done is left silent; the state in Settings > Battery says why.
                _ = batteryRequests.perform(request, replacing: false)
            }
        }
    }

    private func linkAdmission() -> BatteryLink.Admission {
        let preferences = settingsStore.settings.battery
        return BatteryLink.admission(
            controlLinks: preferences.controlLinks,
            availability: battery.state.availability,
            controlEnabled: preferences.enabled
        )
    }

    /// Discharging and calibrating use up charge for hours, and any web page can open a link.
    private func confirmLink(_ request: BatteryRequest) -> Bool {
        let alert = NSAlert()
        if request == .calibrate {
            alert.messageText = L("Start calibrating from a link?")
            alert.informativeText = L("A link asked AtoBar to calibrate the battery. It charges to 100%, runs down, charges to 100% again and takes about 8 hours or more. Start only if you opened the link yourself.")
        } else {
            alert.messageText = L("Start discharging from a link?")
            alert.informativeText = L("A link asked AtoBar to discharge the battery until it is back at your limit, even with the charger connected. Start only if you opened the link yourself.")
        }
        // Cancel answers Return: a page can open a link while the user is typing, and a key press must not start
        // a discharge. Start is reached only by clicking it.
        let cancel = alert.addButton(withTitle: L("Cancel"))
        cancel.keyEquivalent = "\r"
        let start = alert.addButton(withTitle: L("Start"))
        start.keyEquivalent = ""
        return presentInFront(alert) == .alertSecondButtonReturn
    }

    /// Runs `alert` above the windows of every other app. AtoBar is an agent app, so activating it is not enough:
    /// an alert opened by a link or a file came up behind the front app, and a link queue waited for an answer
    /// that nobody could see. Every alert that something outside the app can open goes through here.
    @discardableResult
    private func presentInFront(_ alert: NSAlert) -> NSApplication.ModalResponse {
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        alert.window.level = .floating
        alert.window.orderFrontRegardless()
        return alert.runModal()
    }

    /// Asks about each queued profile in turn. Does nothing before launch has finished: the
    /// store does not exist yet, and `applicationDidFinishLaunching` calls this again.
    private func processPendingProfiles() {
        guard settingsStore != nil, !isConfirmingProfile else { return }
        isConfirmingProfile = true
        defer { isConfirmingProfile = false }
        // The alert's modal loop can receive more open events, which append to the queue.
        while !pendingProfileURLs.isEmpty {
            confirmProfileImport(pendingProfileURLs.removeFirst())
        }
    }

    private func confirmProfileImport(_ url: URL) {
        let name = url.lastPathComponent
        do {
            try SettingsStore.validateProfile(at: url)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = LF("Could not import %@", name)
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L("OK"))
            presentInFront(alert)
            return
        }
        let alert = NSAlert()
        alert.messageText = LF("Import settings from %@?", name)
        alert.informativeText = L("Your current settings are replaced, as with Settings > Backup > Open Profile, except battery control, control links and battery schedules, which stay as they are. A copy of the current settings file is kept next to it first.")
        alert.addButton(withTitle: L("Import"))
        alert.addButton(withTitle: L("Cancel"))
        guard presentInFront(alert) == .alertFirstButtonReturn else { return }
        let result = Result { try settingsStore.importProfile(from: url) }
        let done = NSAlert()
        switch result {
        case .success(let skipped):
            done.messageText = skipped
                ? LF("Imported %@. Some invalid entries were skipped.", name)
                : LF("Imported %@.", name)
        case .failure(let error):
            done.alertStyle = .warning
            done.messageText = LF("Could not import %@", name)
            done.informativeText = error.localizedDescription
        }
        done.addButton(withTitle: L("OK"))
        presentInFront(done)
    }

    /// Forwards lock, screen sleep and system sleep into the telemetry sampling mode.
    private func observeSystemState() {
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { $0.systemWillSleep() }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.systemDidWake() }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.telemetry.setCondition(.screensAsleep, active: true) }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.telemetry.setCondition(.screensAsleep, active: false) }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.telemetry.setCondition(.sessionLocked, active: true) }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.telemetry.setCondition(.sessionLocked, active: false) }

        // A menu bar app is almost always inactive, and AppKit holds distributed
        // notifications for inactive apps unless they ask for immediate delivery.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock(_:)),
                                name: Self.screenIsLocked, object: nil, suspensionBehavior: .deliverImmediately)
        distributed.addObserver(self, selector: #selector(screenDidUnlock(_:)),
                                name: Self.screenIsUnlocked, object: nil, suspensionBehavior: .deliverImmediately)
    }

    private static let screenIsLocked = Notification.Name("com.apple.screenIsLocked")
    private static let screenIsUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    // Delivered on the main thread (registered from it).
    @objc private func screenDidLock(_ notification: Notification) {
        telemetry.setCondition(.sessionLocked, active: true)
    }

    @objc private func screenDidUnlock(_ notification: Notification) {
        telemetry.setCondition(.sessionLocked, active: false)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping (AtoBarAppDelegate) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self)
            }
        }
        systemObservers.append((center, token))
    }

    /// Order matters: fans go back to automatic first, then the battery is made ready, which can block for
    /// 3 s. Weather stops before the telemetry timer is cancelled. All of it happens before this handler
    /// returns and the system sleeps.
    private func systemWillSleep() {
        let anyFanManual = telemetry.snapshot.sensors.fans.contains(where: \.isManual)
        fanMode.releaseForSleep(anyFanManual: anyFanManual)
        battery.willSleep()
        weatherService.stop()
        telemetry.setCondition(.systemSleeping, active: true)
    }

    private func systemDidWake() {
        telemetry.setCondition(.systemSleeping, active: false)
        battery.didWake()
        // A run that came due during sleep happens once the battery has checked again, within its grace.
        batterySchedules.didWake()
        // If the release before sleep failed, the first snapshot after wake shows manual fans again.
        didCheckLeftoverManualFans = false
        applyWeather(WeatherRunConfig(settings: settingsStore.settings))
    }

    /// The one place weather is started or stopped from settings (launch, edits, wake).
    private func applyWeather(_ config: WeatherRunConfig) {
        if config.enabled {
            weatherService.start(location: config.location, refreshMinutes: config.refreshMinutes)
        } else {
            weatherService.stop()
        }
    }

    /// Shows a notification, when they are allowed. A config that could not be read also has a banner in
    /// Settings, and what went wrong with the battery stays in the controller's state.
    private func postNotice(_ message: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "AtoBar"
            content.body = message
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// Starts the key monitor when a rule needs it and stops it when none does.
    private func updateHotkeyMonitoring(rules: [RuleDefinition]) {
        guard let hotkeyMonitor else { return }
        if HotkeyRules.hasActiveRule(rules) {
            guard !hotkeyMonitor.isRunning else { return }
            hotkeyMonitor.start { [weak self] keyCode in
                guard let self else { return }
                for mod in HotkeyRules.targetModules(forKeyCode: keyCode, in: self.settingsStore.settings.rules) {
                    Task { @MainActor in
                        self.statusItemManager.openPopover(for: mod)
                    }
                }
            }
        } else {
            hotkeyMonitor.stop()
        }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Before anything else: a schedule must not write a limit while the quit sequence puts the old one back.
        batterySchedules?.stop()
        guard let battery else { return .terminateNow }
        let answer = quitSequence.begin(
            needsTime: battery.needsTimeToQuit,
            releaseFans: releaseFansForQuit,
            prepare: { isReady in
                Task {
                    await battery.prepareForQuit()
                    isReady()
                }
            },
            reply: { sender.reply(toApplicationShouldTerminate: true) }
        )
        return answer == .now ? .terminateNow : .terminateLater
    }

    private func releaseFansForQuit() {
        guard let telemetry, let fanMode else { return }
        fanMode.releaseForQuit(anyFanManual: telemetry.snapshot.sensors.fans.contains(where: \.isManual))
    }

    public func applicationWillTerminate(_ notification: Notification) {
        for observer in systemObservers {
            observer.center.removeObserver(observer.token)
        }
        systemObservers.removeAll()
        let distributed = DistributedNotificationCenter.default()
        distributed.removeObserver(self, name: Self.screenIsLocked, object: nil)
        distributed.removeObserver(self, name: Self.screenIsUnlocked, object: nil)
        telemetry?.stop()
        hotkeyMonitor?.stop()
        // First, so a tight logout deadline can never leave fans pinned at a manual speed. Already done when
        // quitting has waited for the battery.
        if !quitSequence.hasBegun { releaseFansForQuit() }
        if let battery {
            quitSequence.waitOutTheRest { !battery.needsTimeToQuit }
            battery.stopForQuit()
        }
        // The HUD's last move may still be waiting for its debounce; it goes into the settings first.
        hudController?.flush()
        // A settings change may still be waiting for its delayed write.
        settingsStore?.flush()
        // Last: it may wait up to 2 s, and a tight logout deadline must never leave fans manual.
        telemetry?.longHistory.flushForQuit()
    }

    /// If a previous run crashed while fans were manual, or the release before sleep failed, hand
    /// them back to the firmware once fan control is confirmed usable. Runs once per launch and
    /// once after each wake, before the fan controller's tick, so an active preset or rule takes
    /// them again on that same tick; fans the controller owns are left alone.
    private func restoreLeftoverManualFans(snapshot: TelemetrySnapshot) {
        guard !didCheckLeftoverManualFans, snapshot.sensors.fanControlAvailable else { return }
        didCheckLeftoverManualFans = true
        fanMode.checkLeftover(snapshot: snapshot)
    }

    /// The one place the HUD is shown, hidden or changed from settings (launch, menu, Settings).
    private func applyHUD(_ prefs: HUDPreferences) {
        telemetry.hudModules = prefs.enabled ? Set(prefs.tiles.map(\.module)) : []
        hudController.apply(prefs)
    }

    /// Modules and extras sampled for the rules, plus sensors while a fan preset or manual
    /// speed needs temperatures.
    private func updateRuleSampling(rules: [RuleDefinition]) {
        var modules = RuleCoordinator.modules(for: rules)
        if fanMode.needsSensors { modules.insert(.sensors) }
        telemetry.ruleModules = modules
        telemetry.ruleExtras = RuleCoordinator.extras(for: rules)
    }

    /// A closed window must not keep its SwiftUI tree alive: it observes telemetry and would
    /// re-render on every tick. The reference is dropped at once so the next open builds a fresh
    /// window. The content controller is released on the next run-loop turn, because the close can
    /// come from an action inside that very view (the wizard's Done button).
    public func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === preferencesWindow {
            preferencesWindow = nil
        } else if window === wizardWindow {
            wizardWindow = nil
        } else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            window.contentViewController = nil
            self?.updateDockPresence()
        }
    }

    /// AtoBar lives in the menu bar only, but a window behind other apps could then not be found
    /// again. While Settings or the setup window is open, the app is also in the Dock and in ⌘Tab.
    private func updateDockPresence() {
        let policy: NSApplication.ActivationPolicy =
            preferencesWindow == nil && wizardWindow == nil ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    private func bringToFront(_ window: NSWindow) {
        // First, so that the app is activated as the Dock app it now is.
        updateDockPresence()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func openSettingsFromMenu() {
        showPreferences()
    }

    /// `pane` is a pane's raw value: a new window starts on it and an open one switches to it.
    private func showPreferences(pane: String? = nil) {
        if preferencesWindow == nil {
            // A new one, so that a window never replays what an earlier one was asked.
            preferencesNavigation = PreferencesNavigation()
            let view = PreferencesView(
                settingsStore: settingsStore,
                telemetry: telemetry,
                initialPane: pane,
                fanMode: fanMode,
                battery: battery,
                navigation: preferencesNavigation,
                onRunSetup: { [weak self] in self?.showSetupWizard() }
            )
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.title = L("AtoBar Settings")
            win.toolbarStyle = .unified
            win.contentViewController = NSHostingController(rootView: view)
            win.setContentSize(NSSize(width: 820, height: 600))
            win.center()
            win.isReleasedWhenClosed = false
            win.delegate = self
            preferencesWindow = win
        } else if let pane {
            preferencesNavigation.show(pane)
        }
        if let preferencesWindow { bringToFront(preferencesWindow) }
    }

    private func showSetupWizard() {
        if let existing = wizardWindow {
            bringToFront(existing)
            return
        }
        let view = SetupWizardView(settingsStore: settingsStore, telemetry: telemetry) { [weak self] in
            // windowWillClose releases the wizard's content and window reference.
            self?.wizardWindow?.close()
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = L("Welcome to AtoBar")
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isReleasedWhenClosed = false
        win.contentViewController = NSHostingController(rootView: view)
        win.delegate = self
        win.center()
        wizardWindow = win
        bringToFront(win)
    }
}
#endif
