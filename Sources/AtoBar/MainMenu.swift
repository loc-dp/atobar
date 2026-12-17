#if os(macOS)
import AppKit
import SettingsKit

/// The menu bar shown while AtoBar has a window open and is therefore in the Dock. It also gives
/// the text fields in Settings their standard shortcuts (⌘C, ⌘V, ⌘Z, ⌘A).
@MainActor
enum MainMenu {
    static func make(settingsTarget: AnyObject, settingsAction: Selector) -> NSMenu {
        let settings = item("Settings…", settingsAction, ",")
        settings.target = settingsTarget
        let redo = item("Redo", Selector(("redo:")), "z")
        redo.keyEquivalentModifierMask = [.command, .shift]

        let main = NSMenu()
        add(to: main, title: "AtoBar", [
            settings,
            .separator(),
            item("Hide AtoBar", #selector(NSApplication.hide(_:)), "h"),
            .separator(),
            item("Quit AtoBar", #selector(NSApplication.terminate(_:)), "q")
        ])
        add(to: main, title: L("Edit"), [
            item("Undo", Selector(("undo:")), "z"),
            redo,
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a")
        ])
        NSApp.windowsMenu = add(to: main, title: L("Window"), [
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        ])
        return main
    }

    private static func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        NSMenuItem(title: L(title), action: action, keyEquivalent: key)
    }

    @discardableResult
    private static func add(to main: NSMenu, title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.items = items
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        main.addItem(holder)
        return menu
    }
}
#endif
