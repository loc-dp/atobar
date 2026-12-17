import AppKit
import SwiftUI

/// Fills its bounds with one color (`.clear` leaves the pixels transparent, alpha kept).
final class BackdropView: NSView {
    let color: NSColor
    init(frame: NSRect, color: NSColor) {
        self.color = color
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
    }
}

enum CaptureError: Error, CustomStringConvertible {
    case emptyView(String)
    case encode(String)
    case screencapture(String)
    case timeout(String)

    var description: String {
        switch self {
        case .emptyView(let path): return "nothing to draw for \(path)"
        case .encode(let path): return "could not encode \(path)"
        case .screencapture(let path): return "screencapture failed for \(path) (does the terminal have Screen Recording permission? --draw-windows needs none)"
        case .timeout(let what): return "timed out waiting for \(what)"
        }
    }
}

/// Turns views into @2x sRGB PNG files.
@MainActor
enum Capture {
    static let scale: CGFloat = 2

    /// Where the window captures appear on screen while they are taken.
    private static let windowOrigin = NSPoint(x: 80, y: 80)

    /// Draws `view` offscreen at 2x, whatever the screen's scale.
    static func offscreen(_ view: NSView, to url: URL) throws {
        let size = view.bounds.size
        guard size.width >= 1, size.height >= 1,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int((size.width * scale).rounded()), pixelsHigh: Int((size.height * scale).rounded()),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
              )
        else { throw CaptureError.emptyView(url.path) }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        try writePNG(rep, to: url)
    }

    /// A SwiftUI view hosted at its fitting size on a backdrop (`.clear` keeps alpha), in a borderless offscreen window
    /// so it gets an appearance and a run loop. `prepare` runs once it is laid out (to scroll or wait).
    static func hosted<V: View>(
        _ root: V, dark: Bool, backdrop: NSColor, padding: CGFloat = 0,
        to url: URL, prepare: (NSView) -> Void = { _ in }
    ) throws {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: root)
        hosting.appearance = appearance
        let fitting = hosting.fittingSize
        let content = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
        let size = NSSize(width: content.width + padding * 2, height: content.height + padding * 2)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        let back = BackdropView(frame: NSRect(origin: .zero, size: size), color: backdrop)
        hosting.frame = NSRect(origin: NSPoint(x: padding, y: padding), size: content)
        back.addSubview(hosting)
        window.contentView = back
        hosting.layoutSubtreeIfNeeded()
        settle(0.3)
        prepare(hosting)
        settle(0.2)
        try offscreen(back, to: url)
    }

    /// Shows a real window briefly and captures it with `screencapture -l`, so sidebars, materials
    /// and switches render exactly as on screen. Needs Screen Recording permission.
    static func window<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL) throws {
        let window = NSWindow(
            contentRect: NSRect(origin: windowOrigin, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.titlebarAppearsTransparent = true
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(size)
        window.orderFrontRegardless()
        settle(0.3)
        // AppKit focuses the first text field (a rule name in Alerts) and selects its text; a
        // screenshot should show the window at rest. Ending the edit re-lays out the form, so
        // the full settle comes after it, or the capture can catch rows mid-layout.
        window.makeFirstResponder(nil)
        settle(1.0)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l\(window.windowNumber)", url.path]
        try? task.run()
        task.waitUntilExit()
        window.orderOut(nil)
        guard task.terminationStatus == 0,
              let data = try? Data(contentsOf: url),
              let rep = NSBitmapImageRep(data: data)
        else { throw CaptureError.screencapture(url.path) }
        // The capture comes in the display's color space; the site wants sRGB.
        try writePNG(rep, to: url)
    }

    /// Draws a window's content offscreen: it needs no permission and nothing appears on screen. The window grows
    /// until nothing scrolls, so a long pane is shown whole. The sidebar's material and the active look of
    /// switches and default buttons are missing, so this is for checking the content.
    static func drawnWindow<V: View>(_ view: V, size: NSSize, dark: Bool, to url: URL) throws {
        let probe = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = probe
        settle(0.3)
        let hidden = scrollViews(in: probe).map { ($0.documentView?.frame.height ?? 0) - $0.contentView.bounds.height }.max() ?? 0
        try hosted(
            view.frame(width: size.width, height: size.height + max(0, ceil(hidden))),
            dark: dark, backdrop: .windowBackgroundColor, to: url
        )
    }

    /// Runs the main run loop for `seconds`, so SwiftUI lays out and draws.
    static func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Runs the main run loop until `condition` holds or `timeout` passes; returns whether it held.
    @discardableResult
    static func wait(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return true
    }

    /// Scrolls the first vertically scrollable view inside `root` to `fraction` of its range (0 = top, 1 = bottom).
    static func scroll(_ root: NSView, to fraction: CGFloat) {
        guard let scrollView = scrollViews(in: root).first(where: {
            ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 1
        }), let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let range = document.frame.height - clip.bounds.height
        let y = document.isFlipped ? range * fraction : range * (1 - fraction)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
    }

    private static func writePNG(_ rep: NSBitmapImageRep, to url: URL) throws {
        let srgb = rep.converting(to: .sRGB, renderingIntent: .default) ?? rep
        guard let data = srgb.representation(using: .png, properties: [:]) else { throw CaptureError.encode(url.path) }
        try data.write(to: url)
    }
}
