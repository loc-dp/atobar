import Foundation
import SettingsKit
#if os(macOS)
import AppKit
#endif

public enum ThemeResolver {
    #if os(macOS)
    public static func primaryColor(for theme: ThemePreferences) -> NSColor {
        if theme.colorPreset == .systemAccent {
            return NSColor.controlAccentColor
        }
        let hex = theme.colorPreset == .custom ? theme.customHexColor : (theme.colorPreset.rgbHex ?? 0x0A84FF)
        return nsColor(hex: hex)
    }

    public static func secondaryColor(for theme: ThemePreferences) -> NSColor {
        if theme.colorPreset == .mono {
            return NSColor.secondaryLabelColor
        }
        return nsColor(hex: theme.secondaryHexColor)
    }

    public static func nsColor(hex: UInt32) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    public static func font(for theme: ThemePreferences) -> NSFont {
        let size: CGFloat = (theme.fontSize == .large) ? 12.5 : 11.0
        let weight: NSFont.Weight
        switch theme.fontWeight {
        case .light: weight = .light
        case .regular, .condensed: weight = .regular
        case .semiBold: weight = .semibold
        case .bold: weight = .bold
        }
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        if theme.fontWeight == .condensed {
            let desc = base.fontDescriptor.addingAttributes([
                .traits: [NSFontDescriptor.TraitKey.width: -0.2]
            ])
            return NSFont(descriptor: desc, size: size) ?? base
        }
        return base
    }
    #endif
}
