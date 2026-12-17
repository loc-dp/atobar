import AppKit
import SwiftUI
import XCTest
@testable import AtoBarPreview
@testable import MenuUI

final class RendererOptionsTests: XCTestCase {
    func testCocoaDefaultsPairsPassThrough() {
        XCTAssertEqual(
            Options.parse(["-AppleLanguages", "(vi)", "--demo", "--out", "x"]),
            .run(Options(demo: true, outputPath: "x"))
        )
        XCTAssertEqual(
            Options.parse(["--demo", "-NSDocumentRevisionsDebugMode", "YES", "--out", "y"]),
            .run(Options(demo: true, outputPath: "y"))
        )
    }

    func testDefaultsAndLegacyDirectory() {
        XCTAssertEqual(Options.parse([]), .run(Options(demo: false, outputPath: "dist/preview")))
        XCTAssertEqual(Options.parse(["out/dir"]), .run(Options(demo: false, outputPath: "out/dir")))
        XCTAssertEqual(Options.parse(["--help"]), .help)
        XCTAssertEqual(Options.parse(["-h"]), .help)
    }

    func testRejectsUnknownOptionsAndMissingValues() {
        XCTAssertEqual(Options.parse(["--bogus"]), .invalid("unknown option --bogus"))
        XCTAssertEqual(Options.parse(["--out"]), .invalid("--out needs a directory"))
        XCTAssertEqual(Options.parse(["-AppleLanguages"]), .invalid("-AppleLanguages needs a value"))
    }
}

extension RendererOptionsTests {
    func testBatterySceneAndShotNames() {
        XCTAssertEqual(
            Options.parse(["--demo", "--battery", "hotPaused", "--only", "popover-power,settings-about"]),
            .run(Options(demo: true, battery: .hotPaused, only: ["popover-power", "settings-about"]))
        )
        XCTAssertEqual(Options.parse(["--demo", "--battery", "warm"]), .invalid("unknown battery scene warm"))
        XCTAssertEqual(Options.parse(["--demo", "--battery"]), .invalid("--battery needs a scene"))
        XCTAssertEqual(Options.parse(["--only"]), .invalid("--only needs a shot name"))
        XCTAssertEqual(Options.parse(["--demo", "--draw-windows"]), .run(Options(demo: true, drawsWindows: true)))
        XCTAssertEqual(Options.parse(["--battery", "off"]), .invalid("--battery needs --demo"), "not over this Mac's battery")
    }
}

/// While demo icons are pinned, no PID or bundle path is looked up on this Mac.
@MainActor
final class FixedProcessIconTests: XCTestCase {
    override func tearDown() {
        ProcessIconCache.fixedIcons = nil
        ProcessIconCache.fixedBundleIcons = [:]
        super.tearDown()
    }

    func testUnmappedLivePIDGetsTheFallbackNotItsRunningAppIcon() {
        var live = [ProcessInfo.processInfo.processIdentifier]
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
            live.append(finder.processIdentifier)
        }
        let pinned = NSImage(size: NSSize(width: 1, height: 1))
        ProcessIconCache.fixedIcons = [612: pinned]

        XCTAssertTrue(ProcessIconCache.icon(for: 612) === pinned)
        for pid in live {
            XCTAssertTrue(ProcessIconCache.icon(for: pid) === ProcessIconCache.fallback, "pid \(pid)")
        }
    }

    func testBundleIconsComeFromTheFixedMap() {
        let pinned = NSImage(size: NSSize(width: 1, height: 1))
        ProcessIconCache.fixedIcons = [:]
        ProcessIconCache.fixedBundleIcons = ["/Applications/Demo.app": pinned]

        XCTAssertTrue(ProcessIconCache.icon(forBundle: "/Applications/Demo.app") === pinned)
        XCTAssertTrue(
            ProcessIconCache.icon(forBundle: "/System/Library/CoreServices/Finder.app") === ProcessIconCache.genericAppIcon
        )
    }

    func testUseProcessIconsPinsPIDsAndPaths() {
        MarketingPreviews.useProcessIcons(bundlePaths: [701: "/Applications/Safari.app"])

        XCTAssertTrue(ProcessIconCache.icon(for: 701) === ProcessIconCache.icon(forBundle: "/Applications/Safari.app"))
        XCTAssertTrue(ProcessIconCache.icon(for: 702) === ProcessIconCache.fallback)
    }
}

/// Popovers, menu bar strips and the fan curve editor are captured on a clear backdrop, so the
/// website can draw the translucent macOS material behind them. The capture must keep that alpha,
/// including under a SwiftUI ScrollView (the popovers' cards scroll in one).
@MainActor
final class ClearCaptureTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("atobar-capture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func alphas(of url: URL) throws -> (rep: NSBitmapImageRep, alpha: (Int, Int) -> Int) {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        XCTAssertTrue(rep.hasAlpha, "\(url.lastPathComponent) lost its alpha channel")
        return (rep, { x, y in Int((rep.colorAt(x: x, y: y)?.alphaComponent ?? -1) * 255 + 0.5) })
    }

    func testHostedViewOnAClearBackdropKeepsTransparentPixels() throws {
        let url = dir.appendingPathComponent("hosted.png")
        let view = VStack(spacing: 8) {
            Text("CPU 23%").font(.system(size: 13, weight: .semibold))
            ScrollView(.vertical, showsIndicators: false) {
                Text("Top processes").padding(.vertical, 20)
            }
            .frame(height: 60)
        }
        .padding(12)
        .frame(width: 200)
        for dark in [false, true] {
            try Capture.hosted(view, dark: dark, backdrop: .clear, to: url)
            let (rep, alpha) = try alphas(of: url)
            XCTAssertEqual(rep.pixelsWide, 400, "drawn at 2x")
            // Corners, the padding and the middle of the scroll view's empty area stay transparent.
            XCTAssertEqual(alpha(1, 1), 0, "top-left corner, dark: \(dark)")
            XCTAssertEqual(alpha(rep.pixelsWide - 2, rep.pixelsHigh - 2), 0, "bottom-right corner, dark: \(dark)")
            XCTAssertEqual(alpha(rep.pixelsWide - 30, rep.pixelsHigh / 2 + 40), 0, "scroll view background, dark: \(dark)")
            // The text is drawn (the label colour is itself about 85% opaque).
            var inked = 0
            for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide where alpha(x, y) > 160 { inked += 1 } }
            XCTAssertGreaterThan(inked, 50, "text pixels, dark: \(dark)")
        }
    }

    func testClearBackdropViewDrawsNothing() throws {
        let url = dir.appendingPathComponent("strip.png")
        let backdrop = BackdropView(frame: NSRect(x: 0, y: 0, width: 40, height: 24), color: .clear)
        try Capture.offscreen(backdrop, to: url)
        let (rep, alpha) = try alphas(of: url)
        XCTAssertEqual(rep.pixelsWide, 80)
        XCTAssertEqual(alpha(40, 24), 0)
    }

    func testADrawnWindowIsOpaqueAndShowsWhatWouldScroll() throws {
        let url = dir.appendingPathComponent("window.png")
        let view = ScrollView { Color.red.frame(height: 300) }
        try Capture.drawnWindow(view, size: NSSize(width: 100, height: 120), dark: false, to: url)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        XCTAssertEqual(rep.pixelsWide, 200)
        XCTAssertEqual(rep.pixelsHigh, 600)
        let corner = try XCTUnwrap(rep.colorAt(x: 1, y: 1)?.usingColorSpace(.sRGB))
        XCTAssertEqual(corner.alphaComponent, 1)
        let bottom = try XCTUnwrap(rep.colorAt(x: 100, y: 590)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(bottom.redComponent, 0.8)
        XCTAssertLessThan(bottom.greenComponent, 0.5)
    }
}
