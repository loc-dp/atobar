import Combine
import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import AppKit
import SwiftUI

/// The HUD's window. It floats above other apps and never takes focus.
final class HUDPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 44),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// SwiftUI's hit-testing hands the mouse-down to an inner view that does not start a window drag,
/// so the hosting view takes every press itself. Moving more than a few points starts a window
/// drag; a press released without moving is a click and goes to `onClick`, in the card's
/// top-left-origin coordinates. `performDrag` returns at once and the Window Server then owns the
/// drag, so a click can only be told apart by watching the movement here.
private final class HUDHostingView<Content: View>: NSHostingView<Content> {
    var onClick: ((CGPoint) -> Void)?
    private var press = HUDPressTracker()
    private var downEvent: NSEvent?

    // False, so AppKit delivers mouseDown, mouseDragged and mouseUp here instead of dragging the
    // window itself; `mouseDragged` starts the drag.
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // `point` is in the superview's coordinates, so compare with `frame`.
        frame.contains(point) ? self : nil
    }

    private func local(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    override func mouseDown(with event: NSEvent) {
        downEvent = event
        press.down(at: local(event))
    }

    override func mouseDragged(with event: NSEvent) {
        guard press.moved(to: local(event)), let downEvent else { return }
        window?.performDrag(with: downEvent)
    }

    override func mouseUp(with event: NSEvent) {
        downEvent = nil
        guard let click = press.up(at: local(event), in: bounds) else { return }
        onClick?(isFlipped ? click : CGPoint(x: click.x, y: bounds.height - click.y))
    }
}

/// Shows and hides the HUD panel from `HUDPreferences`. The panel is ordered front without
/// activating the app. It listens to telemetry only while shown, so a hidden HUD costs nothing.
@MainActor
public final class FloatingHUDController {
    private let telemetry: TelemetryCoordinator
    private let settingsStore: SettingsStore
    private let model = HUDViewModel()

    private var panel: HUDPanel?
    private var hostingView: HUDHostingView<HUDView>?
    private var prefs = HUDPreferences()
    private var feedCancellables: Set<AnyCancellable> = []
    private var screenObserver: NSObjectProtocol?
    private var occlusionObserver: NSObjectProtocol?
    private var moveObserver: NSObjectProtocol?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var saveTask: Task<Void, Never>?
    /// The origin of the user's latest move, waiting for the debounce.
    private var pendingOrigin: CGPoint?
    /// Where this controller last put the panel. A move to anywhere else came from the user.
    private var placedOrigin: CGPoint?

    public private(set) var isShown = false

    /// Opens a module's popover. Called when a tile is clicked while click-through is off.
    public var onOpenModule: ((ModuleID) -> Void)?

    public init(telemetry: TelemetryCoordinator, settingsStore: SettingsStore) {
        self.telemetry = telemetry
        self.settingsStore = settingsStore
    }

    /// Shows or hides the panel and brings tiles, opacity and click-through up to date.
    public func apply(_ prefs: HUDPreferences) {
        let previous = self.prefs
        self.prefs = prefs
        // An empty card is not worth showing.
        let visible = prefs.enabled && !prefs.tiles.isEmpty

        if visible {
            if model.tiles != prefs.tiles { model.tiles = prefs.tiles }
            if model.opacity != prefs.opacity { model.opacity = prefs.opacity }
            if model.layout != prefs.layout { model.layout = prefs.layout }
            if model.textSize != prefs.textSize { model.textSize = prefs.textSize }
            if model.showsSparklines != prefs.showSparklines { model.showsSparklines = prefs.showSparklines }
            if !isShown {
                show()
            } else {
                // New tiles or units need their texts now; a tick may be a while away.
                refreshValues(snapshot: telemetry.snapshot)
                if previous.tiles != prefs.tiles || previous.layout != prefs.layout
                    || previous.textSize != prefs.textSize || previous.showSparklines != prefs.showSparklines {
                    resizeToFitSoon()
                }
            }
            invalidateShadowSoon()
        } else if isShown {
            hide()
        }
        updateClickThrough()
    }

    // MARK: Show and hide

    private func show() {
        let panel = makePanelIfNeeded()
        // Not gated: the panel is not on screen yet, so its occlusion state is not known.
        refreshValues(snapshot: telemetry.snapshot)
        setStale(telemetry.samplingMode != .normal)
        startFeeding()

        hostingView?.layoutSubtreeIfNeeded()
        place(panel, size: fittingSize())
        panel.orderFrontRegardless()
        isShown = true
        observeScreensAndMoves(panel)
    }

    private func hide() {
        isShown = false
        feedCancellables.removeAll()
        stopObservingScreensAndMoves()
        // A move still waiting for its debounce is kept.
        flush()
        panel?.orderOut(nil)
    }

    /// Writes a move that is still waiting for its debounce into the settings now. The settings
    /// store has its own delayed write, so call `settingsStore.flush()` after this one.
    public func flush() {
        saveTask?.cancel()
        saveTask = nil
        if let origin = pendingOrigin { saveOrigin(origin) }
    }

    private func makePanelIfNeeded() -> HUDPanel {
        if let panel { return panel }
        let panel = HUDPanel()
        let host = HUDHostingView(rootView: HUDView(model: model))
        host.onClick = { [weak self] point in self?.handleClick(at: point) }
        panel.contentView = host
        hostingView = host
        self.panel = panel
        return panel
    }

    // MARK: Live values

    /// Follows the telemetry publish rate; there is no timer of its own. Ticks are dropped while
    /// sampling is not normal or the panel cannot be seen; the card refreshes once when either
    /// condition ends.
    private func startFeeding() {
        feedCancellables.removeAll()
        telemetry.$snapshot
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in
                guard let self, self.canFeed(mode: self.telemetry.samplingMode) else { return }
                self.refreshValues(snapshot: snapshot)
            }
            .store(in: &feedCancellables)
        telemetry.$samplingMode
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                guard let self else { return }
                self.setStale(mode != .normal)
                if self.canFeed(mode: mode) { self.refreshValues(snapshot: self.telemetry.snapshot) }
            }
            .store(in: &feedCancellables)
    }

    private func canFeed(mode: SamplingMode) -> Bool {
        mode == .normal && (panel?.occlusionState.contains(.visible) ?? false)
    }

    /// Assigns the tile texts only when they differ, so an unchanged card does not re-render.
    private func refreshValues(snapshot: TelemetrySnapshot) {
        let texts = HUDTile.valueTexts(for: model.tiles, snapshot: snapshot, units: settingsStore.settings.units)
        if model.values != texts { model.values = texts }
        // The sparklines read the history the app already keeps; nothing is sampled for them.
        let series: [HUDTile: [Double]] = model.showsSparklines
            ? Dictionary(model.tiles.map { ($0, $0.sparklineSeries(from: telemetry.history)) }, uniquingKeysWith: { first, _ in first })
            : [:]
        if model.series != series { model.series = series }
    }

    private func handleClick(at point: CGPoint) {
        // With click-through on, a press only gets here while Option is held to move the HUD.
        guard isShown, !prefs.clickThrough else { return }
        guard let tile = HUDHitTest.tile(at: point, frames: model.tileFrames) else { return }
        onOpenModule?(tile.module)
    }

    private func setStale(_ stale: Bool) {
        if model.isStale != stale { model.isStale = stale }
    }

    // MARK: Placement

    private var savedOrigin: CGPoint? {
        // Half a saved origin counts as none.
        guard let x = prefs.originX, let y = prefs.originY else { return nil }
        return CGPoint(x: x, y: y)
    }

    private func fittingSize() -> CGSize {
        let size = hostingView?.fittingSize ?? .zero
        return size.width > 0 && size.height > 0 ? size : CGSize(width: 200, height: 44)
    }

    private func place(_ panel: HUDPanel, size: CGSize) {
        // A move still waiting for its debounce is the newest position; keep it, not the old one.
        flush()
        let screens = NSScreen.screens.map(\.visibleFrame)
        guard let main = screens.first else { return }
        let frame = HUDPlacement.frame(savedOrigin: savedOrigin, size: size, screens: screens, main: main)
        setFrame(frame, on: panel)
    }

    private func setFrame(_ frame: CGRect, on panel: HUDPanel) {
        placedOrigin = frame.origin
        panel.setFrame(frame, display: true)
        // The move notification may be delivered after setFrame returns; the origin check
        // in `panelDidMove` is what tells our own moves apart.
        placedOrigin = panel.frame.origin
    }

    /// Resizes to the content, keeping the top-left corner where it is.
    private func resizeToFit() {
        guard let panel, isShown else { return }
        hostingView?.layoutSubtreeIfNeeded()
        let size = fittingSize()
        let current = panel.frame
        guard abs(size.width - current.width) > 0.5 || abs(size.height - current.height) > 0.5 else { return }
        // Top-left fixed, then pulled back onto the screen if the new size spills over an edge.
        var frame = CGRect(x: current.minX, y: current.maxY - size.height, width: size.width, height: size.height)
        let screens = NSScreen.screens.map(\.visibleFrame)
        if let main = screens.first {
            frame = HUDPlacement.frame(savedOrigin: frame.origin, size: size, screens: screens, main: main)
        }
        setFrame(frame, on: panel)
        panel.invalidateShadow()
    }

    /// The shadow of a non-opaque window is not recomputed on its own.
    private func invalidateShadowSoon() {
        DispatchQueue.main.async { [weak self] in self?.panel?.invalidateShadow() }
    }

    /// SwiftUI lays the new values out on its next pass, so measure after it.
    private func resizeToFitSoon() {
        DispatchQueue.main.async { [weak self] in self?.resizeToFit() }
    }

    private func observeScreensAndMoves(_ panel: HUDPanel) {
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isShown, let panel = self.panel else { return }
                    self.place(panel, size: panel.frame.size)
                }
            }
        }
        if occlusionObserver == nil {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isShown else { return }
                    // Ticks were dropped while hidden; catch up once.
                    if self.canFeed(mode: self.telemetry.samplingMode) {
                        self.refreshValues(snapshot: self.telemetry.snapshot)
                    }
                }
            }
        }
        if moveObserver == nil {
            moveObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: panel, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.panelDidMove() }
            }
        }
    }

    private func stopObservingScreensAndMoves() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        screenObserver = nil
        occlusionObserver = nil
        moveObserver = nil
    }

    // MARK: Saving the position

    private func panelDidMove() {
        guard isShown, let panel else { return }
        let origin = panel.frame.origin
        if let placedOrigin, abs(placedOrigin.x - origin.x) < 0.5, abs(placedOrigin.y - origin.y) < 0.5 {
            return
        }
        // The value is taken now, not when the debounce fires.
        pendingOrigin = origin
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self, let origin = self.pendingOrigin else { return }
            self.saveOrigin(origin)
        }
    }

    /// One settings write for both coordinates.
    private func saveOrigin(_ origin: CGPoint) {
        pendingOrigin = nil
        placedOrigin = origin
        var hud = settingsStore.settings.hud
        hud.originX = Double(origin.x)
        hud.originY = Double(origin.y)
        settingsStore.settings.hud = hud
        // `apply` reaches this controller later; `place` must not use the old origin until then.
        prefs.originX = hud.originX
        prefs.originY = hud.originY
    }

    // MARK: Click-through

    /// Mouse events pass through the HUD while click-through is on; holding Option brings them
    /// back so the HUD can be moved. The monitors exist only while shown and click-through.
    private func updateClickThrough() {
        let active = isShown && prefs.clickThrough
        if active {
            panel?.ignoresMouseEvents = !Self.optionHeld
            if globalFlagsMonitor == nil {
                // Handles the key press while another app is active.
                globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    let held = event.modifierFlags.contains(.option)
                    MainActor.assumeIsolated { self?.panel?.ignoresMouseEvents = !held }
                }
            }
            if localFlagsMonitor == nil {
                localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                    let held = event.modifierFlags.contains(.option)
                    MainActor.assumeIsolated { self?.panel?.ignoresMouseEvents = !held }
                    return event
                }
            }
        } else {
            if let globalFlagsMonitor { NSEvent.removeMonitor(globalFlagsMonitor) }
            if let localFlagsMonitor { NSEvent.removeMonitor(localFlagsMonitor) }
            globalFlagsMonitor = nil
            localFlagsMonitor = nil
            panel?.ignoresMouseEvents = false
        }
    }

    private static var optionHeld: Bool { NSEvent.modifierFlags.contains(.option) }
}
#endif
