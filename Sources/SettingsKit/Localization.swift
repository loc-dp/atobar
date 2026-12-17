import Foundation

/// English text is the key; translations live in the app bundle's <lang>.lproj/Localizable.strings.
/// SwiftUI `Text("literal")` is localized by SwiftUI itself. Use `L` for text held in a String
/// (component parameters, AppKit menus, notifications) and `LF` for text with values in it.
/// Keys without a translation fall back to the English key, so dynamic text such as process
/// or sensor names passes through unchanged.
public func L(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

/// Localized format string, e.g. `LF("%d cores", count)`.
public func LF(_ format: String, _ args: CVarArg...) -> String {
    String(format: L(format), locale: Locale.current, arguments: args)
}

/// The language the app shows, chosen in Settings > General.
public enum AppLanguage: String, CaseIterable, Sendable {
    case system
    case english = "en"
    case vietnamese = "vi"

    /// Native names, so each choice is readable whatever language is active.
    public var nativeName: String {
        switch self {
        case .system: return L("System")
        case .english: return "English"
        case .vietnamese: return "Tiếng Việt"
        }
    }

    /// Per-app override stored in the app's own defaults; macOS applies it at the next launch.
    public static var current: AppLanguage {
        get {
            guard let langs = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] as? [String],
                  let first = langs.first else { return .system }
            return first.hasPrefix("vi") ? .vietnamese : (first.hasPrefix("en") ? .english : .system)
        }
        set {
            if newValue == .system {
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            } else {
                UserDefaults.standard.set([newValue.rawValue], forKey: "AppleLanguages")
            }
        }
    }

    /// The language the running process actually uses.
    public static var active: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }
}
