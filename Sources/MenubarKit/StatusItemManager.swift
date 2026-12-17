import Combine
import Foundation
import SettingsKit
import AtoCore
import TimeWeatherKit
#if os(macOS)
import AppKit
import SwiftUI

@MainActor
public final class StatusItemManager: NSObject, ObservableObject {
    private let settingsStore: SettingsStore
    private let telemetry: TelemetryCoordinator
    private let weatherService: WeatherService

    private var statusItems: [ModuleID: NSStatusItem] = [:]
    private var moduleViews: [ModuleID: MetricRenderView] = [:]
    private var combinedStatusItem: NSStatusItem?
    private var combinedStackView: NSStackView?

    private var popover: NSPopover = NSPopover()
    private var activePopoverModule: ModuleID?
    private var lastClosedModule: ModuleID?
    private var lastCloseDate = Date.distantPast
    private var cancellables: Set<AnyCancellable> = []
    /// Describes what is currently in the menubar; items are rebuilt only when it changes.
    private var currentLayoutKey: String?

    public var popoverContentBuilder: ((ModuleID) -> AnyView)?
    public var onOpenPreferences: (() -> Void)?
    public var onQuit: (() -> Void)?
    /// Whether the floating HUD is shown and click-through is on, read each time the menu opens.
    public var hudMenuState: (() -> (shown: Bool, clickThrough: Bool))?
    public var onToggleHUD: (() -> Void)?
    public var onToggleHUDClickThrough: (() -> Void)?

    public init(
        settingsStore: SettingsStore,
        telemetry: TelemetryCoordinator,
        weatherService: WeatherService
    ) {
        self.settingsStore = settingsStore
        self.telemetry = telemetry
        self.weatherService = weatherService
        super.init()

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        bind()
        rebuildStatusItems()
    }

    private func bind() {
        // A save panel or alert needs the popover out of the way (it is transient and would dismiss itself).
        // Delivered synchronously on the posting (main) thread, so the popover is closing before the panel opens.
        NotificationCenter.default.publisher(for: .atobarClosePopover)
            .sink { [weak self] _ in
                guard let self, self.popover.isShown else { return }
                self.popover.performClose(nil)
            }
            .store(in: &cancellables)
        settingsStore.$settings
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.rebuildIfLayoutChanged()
                self?.refreshViews()
            }
            .store(in: &cancellables)

        telemetry.$snapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // VPN state can change which items are shown ("Only Show On VPN").
                self.rebuildIfLayoutChanged()
                // Locked, screens off or asleep: nobody sees the menu bar, so do not redraw it.
                guard self.telemetry.samplingMode == .normal else { return }
                self.refreshViews()
            }
            .store(in: &cancellables)

        // The clock keeps its own timer, which only runs while someone can see the menu bar.
        telemetry.$samplingMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                self?.moduleViews.values.forEach { $0.isClockActive = mode == .normal }
            }
            .store(in: &cancellables)

        // Back to normal: redraw once with what was skipped.
        telemetry.$samplingMode
            .removeDuplicates()
            .dropFirst()
            .filter { $0 == .normal }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshViews()
            }
            .store(in: &cancellables)

        weatherService.$current.map { _ in () }
            .merge(with: weatherService.$locationStatus.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.telemetry.samplingMode == .normal else { return }
                self.refreshViews()
            }
            .store(in: &cancellables)
    }

    /// Modules that should currently appear in the menubar, in display order.
    private func visibleModules() -> [ModuleConfig] {
        let settings = settingsStore.settings
        return settings.modules
            .filter { $0.enabled }
            .filter { !($0.id == .network && $0.onlyShowOnVPN && !telemetry.snapshot.network.isVPNConnected) }
            .filter { !settings.theme.combinedMode || $0.showInCombined }
            .sorted { $0.order < $1.order }
    }

    private func layoutKey() -> String {
        let mode = settingsStore.settings.theme.combinedMode ? "combined" : "separate"
        return mode + ":" + visibleModules().map(\.id.rawValue).joined(separator: ",")
    }

    /// Rebuilding removes and re-adds status items, which makes the menubar flicker
    /// and closes popovers, so it only happens when the set of items changes.
    /// Value changes (colors, units, labels...) are handled by refreshViews().
    private func rebuildIfLayoutChanged() {
        guard layoutKey() != currentLayoutKey else { return }
        rebuildStatusItems()
    }

    /// Creates a status item that macOS remembers by name, seeded to sit next to
    /// the system items.
    ///
    /// macOS stores each item's place as "NSStatusItem Preferred Position <name>"
    /// (points from the right screen edge). Without a stored place a new item lands
    /// at the far left of the status area, which on a notched Mac is the first spot
    /// to be moved into the system "<<" overflow menu. A small seed keeps AtoBar
    /// beside Control Center so other apps overflow first; a later ⌘-drag by the
    /// user overwrites the value and is kept.
    private static func makeStatusItem(autosaveName: String, preferredPosition: Double) -> NSStatusItem {
        let key = "NSStatusItem Preferred Position \(autosaveName)"
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(preferredPosition, forKey: key)
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = autosaveName
        item.isVisible = true
        return item
    }

    public func rebuildStatusItems() {
        clearAllItems()
        currentLayoutKey = layoutKey()

        let settings = settingsStore.settings
        let ordered = visibleModules()

        if settings.theme.combinedMode {
            let item = Self.makeStatusItem(autosaveName: "AtoBar", preferredPosition: 1)
            let stack = NSStackView()
            stack.orientation = .horizontal
            stack.spacing = 3
            stack.edgeInsets = NSEdgeInsets(top: 0, left: 1, bottom: 0, right: 1)

            for (index, mod) in ordered.enumerated() {
                if index > 0 {
                    stack.addArrangedSubview(MenubarSeparatorView(frame: .zero))
                }
                let view = makeView(for: mod)
                moduleViews[mod.id] = view
                stack.addArrangedSubview(view)
            }
            item.button?.addSubview(stack)
            stack.translatesAutoresizingMaskIntoConstraints = false
            if let btn = item.button {
                NSLayoutConstraint.activate([
                    stack.leadingAnchor.constraint(equalTo: btn.leadingAnchor),
                    stack.trailingAnchor.constraint(equalTo: btn.trailingAnchor),
                    stack.topAnchor.constraint(equalTo: btn.topAnchor),
                    stack.bottomAnchor.constraint(equalTo: btn.bottomAnchor)
                ])
            }
            item.button?.menu = nil
            // Fallback when the click reaches the button rather than a module view.
            item.button?.target = self
            item.button?.action = #selector(handleCombinedClick(_:))
            item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
            combinedStatusItem = item
            combinedStackView = stack
        } else {
            // macOS places each new status item to the left of the previous ones, so
            // create them last-to-first to get the configured left-to-right order.
            for (offset, mod) in ordered.reversed().enumerated() {
                let item = Self.makeStatusItem(
                    autosaveName: "AtoBar-\(mod.id.rawValue)",
                    preferredPosition: Double(1 + offset)
                )
                let view = makeView(for: mod)
                moduleViews[mod.id] = view
                if let btn = item.button {
                    btn.addSubview(view)
                    view.translatesAutoresizingMaskIntoConstraints = false
                    NSLayoutConstraint.activate([
                        view.leadingAnchor.constraint(equalTo: btn.leadingAnchor),
                        view.trailingAnchor.constraint(equalTo: btn.trailingAnchor),
                        view.topAnchor.constraint(equalTo: btn.topAnchor),
                        view.bottomAnchor.constraint(equalTo: btn.bottomAnchor)
                    ])
                }
                statusItems[mod.id] = item
            }
        }
    }

    /// Opens a module's popover. A module without its own menu bar view (for example Network in
    /// combined mode, or a disabled module opened from the HUD) anchors to the first available view.
    public func openPopover(for moduleID: ModuleID) {
        guard let view = moduleViews[moduleID] ?? moduleViews.values.first else { return }
        togglePopover(moduleID: moduleID, anchorView: view)
    }

    private func makeView(for config: ModuleConfig) -> MetricRenderView {
        let settings = settingsStore.settings
        let view = MetricRenderView(
            moduleID: config.id,
            config: config,
            theme: settings.theme,
            units: settings.units,
            onClick: { [weak self] id, anchor in
                guard let self else { return }
                // On recent macOS the menu bar shows a copy of the status item drawn by the
                // system, and a click is not always delivered to the view under the pointer.
                // Resolve the module from where the pointer is, measured per screen, and fall
                // back to the clicked view's own ID only when no segment can be matched.
                let target = self.moduleUnderPointer() ?? id
                let view: NSView = self.moduleViews[target].flatMap { $0.window != nil ? $0 : nil } ?? anchor
                if NSApp.currentEvent?.type == .rightMouseDown {
                    self.showContextMenu(anchor: view)
                } else {
                    self.togglePopover(moduleID: target, anchorView: view)
                }
            }
        )
        view.isClockActive = telemetry.samplingMode == .normal
        return view
    }

    private func refreshViews() {
        let settings = settingsStore.settings
        let snap = telemetry.snapshot

        for mod in settings.modules where mod.enabled {
            guard let view = moduleViews[mod.id] else { continue }
            let (primary, secondary) = telemetry.menubarHistories(for: mod)

            view.update(
                config: mod,
                theme: settings.theme,
                units: settings.units,
                snapshot: snap,
                primaryHistory: primary,
                secondaryHistory: secondary,
                weather: weatherService.current,
                weatherStatus: weatherService.locationStatus
            )
        }
    }

    /// Opens a module's popover from code (used by the `-AtoBarOpenPopover <module>`
    /// launch argument when measuring performance).
    public func openPopover(_ moduleID: ModuleID) {
        if popover.isShown { popover.performClose(nil) }
        openPopover(for: moduleID)
    }

    @objc private func handleCombinedClick(_ sender: NSStatusBarButton) {
        guard let id = moduleUnderPointer(), let view = moduleViews[id] else { return }
        if NSApp.currentEvent?.type == .rightMouseDown {
            showContextMenu(anchor: view)
        } else {
            togglePopover(moduleID: id, anchorView: view)
        }
    }

    /// The module whose menu bar segment is under (or nearest to) the pointer. It resolves the module
    /// for every status item click (macOS does not always deliver a click to the view under the pointer);
    /// the clicked view's own module is used only as a fallback when no segment matches.
    private func moduleUnderPointer() -> ModuleID? {
        let pointer = NSEvent.mouseLocation
        let frames = NSScreen.screens.map(\.frame)
        let pointerScreen = StatusItemPositionMatch.screenIndex(containing: pointer, in: frames).map { NSScreen.screens[$0] }
            ?? NSScreen.main
        guard let pointerScreen else { return nil }
        var segments: [StatusItemPositionMatch.Segment] = []
        for (id, view) in moduleViews {
            guard let window = view.window, !view.isHidden else { continue }
            let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
            guard rect.width > 0 else { continue }
            let screenMaxX = (window.screen ?? pointerScreen).frame.maxX
            segments.append(.init(id: id, minX: rect.minX, maxX: rect.maxX, screenMaxX: screenMaxX))
        }
        return StatusItemPositionMatch.nearest(
            pointerX: pointer.x, pointerScreenMaxX: pointerScreen.frame.maxX, segments: segments
        )
    }

    private func togglePopover(moduleID: ModuleID, anchorView: NSView) {
        if popover.isShown && activePopoverModule == moduleID {
            popover.performClose(nil)
            activePopoverModule = nil
            return
        }
        // A transient popover closes itself on the mouse-down that lands on the menu
        // bar, just before this runs. Clicking the same segment again should close it,
        // not reopen it.
        if !popover.isShown, lastClosedModule == moduleID, Date().timeIntervalSince(lastCloseDate) < 0.3 {
            return
        }
        guard let builder = popoverContentBuilder else { return }
        // Another module's popover is open: close it first and show the new one on the
        // next run-loop turn. Calling show() while the old one is still closing is
        // sometimes ignored, which looked like a click that did nothing.
        if popover.isShown {
            popover.performClose(nil)
            DispatchQueue.main.async { [weak self] in
                self?.showPopover(moduleID: moduleID, anchorView: anchorView, builder: builder)
            }
            return
        }
        showPopover(moduleID: moduleID, anchorView: anchorView, builder: builder)
    }

    private func showPopover(moduleID: ModuleID, anchorView: NSView, builder: (ModuleID) -> AnyView) {
        // NSPopover raises an exception for an anchor with no window; the status items may have
        // been rebuilt since the click (including between a module switch and its deferred show).
        guard anchorView.window != nil else { return }
        // A transient popover from an app that is not active can be dismissed right
        // after it opens. Menu bar apps activate themselves before showing it.
        NSApp.activate(ignoringOtherApps: true)
        let controller = NSHostingController(rootView: builder(moduleID))
        // Let the popover follow the SwiftUI content size (it changes when the
        // user switches module inside the popover).
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        activePopoverModule = moduleID
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
    }

    private func showContextMenu(anchor: NSView) {
        let menu = NSMenu()
        // Items are enabled or disabled below, not by whether the target responds.
        menu.autoenablesItems = false
        if let hudState = hudMenuState?() {
            menu.addItem(withTitle: L(hudState.shown ? "Hide HUD" : "Show HUD"), action: #selector(handleToggleHUD), keyEquivalent: "")
            let clickThrough = menu.addItem(withTitle: L("HUD Click-Through"), action: #selector(handleToggleHUDClickThrough), keyEquivalent: "")
            clickThrough.state = hudState.clickThrough ? .on : .off
            clickThrough.isEnabled = hudState.shown
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: L("Settings…"), action: #selector(handlePreferences), keyEquivalent: ",")
        menu.addItem(withTitle: L("Quit AtoBar"), action: #selector(handleQuit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        NSMenu.popUpContextMenu(menu, with: NSApp.currentEvent ?? NSEvent(), for: anchor)
    }

    @objc private func handlePreferences() {
        onOpenPreferences?()
    }

    @objc private func handleToggleHUD() {
        onToggleHUD?()
    }

    @objc private func handleToggleHUDClickThrough() {
        onToggleHUDClickThrough?()
    }

    @objc private func handleQuit() {
        onQuit?()
    }

    private func clearAllItems() {
        // The popover is anchored to a view that is about to be removed.
        if popover.isShown { popover.close() }
        // Out of their window, the views stop their clock timers.
        for view in moduleViews.values { view.removeFromSuperview() }
        for (_, item) in statusItems {
            NSStatusBar.system.removeStatusItem(item)
        }
        statusItems.removeAll()
        if let combined = combinedStatusItem {
            NSStatusBar.system.removeStatusItem(combined)
            combinedStatusItem = nil
        }
        combinedStackView = nil
        moduleViews.removeAll()
    }
}

extension StatusItemManager: NSPopoverDelegate {
    public func popoverDidShow(_ notification: Notification) {
        // Animate opening only. Later size changes (switching module) snap instead of
        // sliding, which looked like stutter while live values update.
        popover.animates = false
    }

    public func popoverDidClose(_ notification: Notification) {
        // A late close from a module switch can arrive after the new popover is already shown;
        // it must not clear that popover's content or state.
        guard !popover.isShown else { return }
        // The module on screen may differ from the one opened (the switcher).
        lastClosedModule = telemetry.focusedModule ?? activePopoverModule
        // Back to light sampling once no detail view is on screen.
        telemetry.focusedModule = nil
        popover.animates = true
        lastCloseDate = Date()
        activePopoverModule = nil
        // A closed popover keeps its hosting view alive, and SwiftUI keeps
        // re-rendering it on every telemetry tick (charts included). Release it;
        // showPopover builds a fresh controller on the next open.
        popover.contentViewController = nil
    }
}

/// Position matching for a click that carries no view-reported module ID.
///
/// Each display shows its own copy of the menu bar, and the status items sit at the same
/// distance from the right edge of every display. Comparing offsets from the right edge of
/// the screen each point is on stays correct across displays, where comparing raw global x
/// values only works on the display the status windows are on.
enum StatusItemPositionMatch {
    struct Segment {
        var id: ModuleID
        var minX: CGFloat
        var maxX: CGFloat
        /// Right edge of the screen the status window is on.
        var screenMaxX: CGFloat
    }

    /// Index of the first screen frame holding the point. The top edge counts as inside, because the
    /// menu bar sits against it and a pointer on the very top row has `y == frame.maxY`.
    static func screenIndex(containing point: CGPoint, in frames: [CGRect]) -> Int? {
        frames.firstIndex { NSMouseInRect(point, $0, false) }
    }

    /// The segment containing, or nearest to, the pointer. Ties go to the segment nearer the right
    /// edge of its screen, then to the smaller module name, so the result does not depend on the
    /// order of `segments` (which comes from a dictionary).
    static func nearest(pointerX: CGFloat, pointerScreenMaxX: CGFloat, segments: [Segment]) -> ModuleID? {
        let pointerOffset = pointerScreenMaxX - pointerX
        let ordered = segments.sorted {
            let (l, r) = ($0.screenMaxX - $0.maxX, $1.screenMaxX - $1.maxX)
            return l != r ? l < r : $0.id.rawValue < $1.id.rawValue
        }
        var best: (id: ModuleID, distance: CGFloat)?
        for segment in ordered {
            // Offsets from the right edge: the segment's right side is its smaller offset.
            let near = segment.screenMaxX - segment.maxX
            let far = segment.screenMaxX - segment.minX
            let distance = pointerOffset < near ? near - pointerOffset
                : (pointerOffset > far ? pointerOffset - far : 0)
            if best == nil || distance < best!.distance { best = (segment.id, distance) }
        }
        return best?.id
    }
}
#endif
