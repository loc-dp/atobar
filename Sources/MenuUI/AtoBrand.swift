import CoreText
import Foundation
import SwiftUI
#if os(macOS)
import AppKit

/// Ato Lab brand tokens (shared with AtoDeck): orange accent, status colors and the
/// Be Vietnam Pro heading face. Body text and controls stay on the system font so the
/// app keeps the native macOS look and Dark Mode.
public enum AtoBrand {
    /// #FF5500, the Ato accent. Used as the app tint.
    public static let accent = Color(nsColor: dynamic(light: 0xFF5500, dark: 0xFF6A1F))
    public static let good = Color(nsColor: dynamic(light: 0x1B7A4B, dark: 0x3DBE7A))
    public static let warn = Color(nsColor: dynamic(light: 0xA86414, dark: 0xE0A040))
    public static let bad = Color(nsColor: dynamic(light: 0xC23B2B, dark: 0xF0665A))

    static let headingBold = "BeVietnamPro-Bold"
    static let headingSemibold = "BeVietnamPro-SemiBold"
    private(set) static var fontsAvailable = false

    /// Registers the bundled heading fonts for this process. Safe to call more than once.
    /// Looks in the app bundle first, then in the source tree for `swift run`.
    @MainActor
    public static func registerFonts() {
        guard !fontsAvailable else { return }
        var dirs: [URL] = []
        if let res = Bundle.main.resourceURL { dirs.append(res.appendingPathComponent("Fonts")) }
        dirs.append(URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Bundle/Fonts"))
        for dir in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            let fonts = files.filter { $0.pathExtension.lowercased() == "ttf" }
            guard !fonts.isEmpty else { continue }
            for url in fonts {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
            fontsAvailable = NSFont(name: headingBold, size: 12) != nil
            if fontsAvailable { return }
        }
    }

    /// Heading font: Be Vietnam Pro when bundled, otherwise the system font.
    public static func heading(_ size: CGFloat, bold: Bool = true) -> Font {
        if fontsAvailable {
            return .custom(bold ? headingBold : headingSemibold, fixedSize: size)
        }
        return .system(size: size, weight: bold ? .bold : .semibold)
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}
#endif
