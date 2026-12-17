import Foundation

public struct AppBundleInfo: Equatable, Sendable {
    public let bundlePath: String
    public let displayName: String
    public let bundleIdentifier: String?
    public let executableName: String?

    public init(bundlePath: String, displayName: String, bundleIdentifier: String?, executableName: String?) {
        self.bundlePath = bundlePath
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.executableName = executableName
    }
}

/// Maps an executable path to the .app bundle it belongs to.
public enum ProcessAppResolver {
    /// Locations inside an app bundle that hold its own helper executables.
    public static let helperPrefixes = [
        "Contents/MacOS/", "Contents/Frameworks/", "Contents/Helpers/",
        "Contents/XPCServices/", "Contents/Library/LoginItems/",
    ]

    /// The outermost enclosing `.app` directory of `path`, or nil when not inside a bundle.
    public static func outermostBundle(forExecutable path: String) -> String? {
        var url = URL(fileURLWithPath: path)
        var outermost: URL?
        while url.path != "/" {
            if url.pathExtension == "app" { outermost = url }
            url.deleteLastPathComponent()
        }
        return outermost?.path
    }

    /// The outermost bundle, but only when the executable sits in one of the bundle's helper
    /// locations. Tools merely stored inside an app (Resources, Developer toolchains) give nil.
    /// So does a `.app` that lies inside a `.framework` with no `.app` around it (Homebrew and
    /// python.org framework builds run from `Python.framework/.../Python.app`): it is part of a
    /// framework, not an app. Chrome's helper apps sit inside a framework inside Chrome.app,
    /// whose outermost bundle is Chrome.app, so they still fold into Chrome.
    public static func helperBundle(forExecutable path: String) -> String? {
        guard let bundle = outermostBundle(forExecutable: path) else { return nil }
        if URL(fileURLWithPath: bundle).pathComponents.contains(where: { $0.hasSuffix(".framework") }) { return nil }
        let prefix = bundle + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        return helperPrefixes.contains(where: { relative.hasPrefix($0) }) ? bundle : nil
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: AppBundleInfo] = [:]

    /// Name, bundle id and executable from the bundle's Info.plist. Cached per path; thread-safe.
    public static func info(bundlePath: String) -> AppBundleInfo {
        lock.lock()
        if let hit = cache[bundlePath] { lock.unlock(); return hit }
        lock.unlock()

        let dict = Bundle(url: URL(fileURLWithPath: bundlePath))?.infoDictionary
        func string(_ key: String) -> String? {
            guard let s = dict?[key] as? String, !s.isEmpty else { return nil }
            return s
        }
        let fileName = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
        let result = AppBundleInfo(
            bundlePath: bundlePath,
            displayName: string("CFBundleDisplayName") ?? string("CFBundleName") ?? fileName,
            bundleIdentifier: string("CFBundleIdentifier"),
            executableName: string("CFBundleExecutable")
        )
        lock.lock()
        cache[bundlePath] = result
        lock.unlock()
        return result
    }
}
