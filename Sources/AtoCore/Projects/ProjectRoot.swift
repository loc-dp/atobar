import Foundation

/// Finds the project a folder belongs to.
public enum ProjectRoot {
    /// Outside the home folder these hold installed software and system data, never a project.
    /// Homebrew's own prefix is a git repository, so a `.git` there says nothing.
    private static let systemLocations = [
        "/opt", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/System", "/Library", "/Applications",
        "/var", "/private/var",
    ]

    /// The nearest folder at or above `folder` that holds `.git`, or `folder` itself without one.
    /// nil when it names no project: `/`, the home folder, installed software, app data.
    ///
    /// `exists` is never called for a protected location (`PortProject.isProtectedLocation`): a file
    /// check there can raise a macOS access prompt, so the folder itself is the project.
    public static func root(of folder: String, home: String, exists: (String) -> Bool) -> String? {
        let folder = trimmed(folder), home = trimmed(home)
        guard folder.hasPrefix("/"), folder != "/", folder != home else { return nil }
        func inside(_ parent: String) -> Bool { folder == parent || folder.hasPrefix(parent + "/") }
        let underHome = inside(home)
        if underHome {
            if inside(home + "/Library"), !PortProject.isProtectedLocation(folder, home: home) { return nil }
        } else if systemLocations.contains(where: inside) {
            return nil
        }
        if PortProject.isProtectedLocation(folder, home: home) { return folder }

        // A home folder kept in git (dotfiles) must not swallow every project below it.
        let top = underHome ? home : "/"
        var current = folder
        while current != top, current != "/" {
            if exists(current + "/.git") { return current }
            current = (current as NSString).deletingLastPathComponent
        }
        // ~/.cache, ~/.local and the like hold tools' data unless it is a checkout.
        if underHome, folder.dropFirst(home.count + 1).hasPrefix(".") { return nil }
        return folder
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
