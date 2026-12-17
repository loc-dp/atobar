import Foundation
import SettingsKit
#if os(macOS)
import AppKit
#endif

/// Which rules the global hotkey monitor acts on. One predicate serves both the decision to
/// install the monitor and the key handler, so they cannot drift apart.
public enum HotkeyRules {
    /// The module a rule opens when its hotkey is pressed; nil when the rule is not a usable hotkey rule.
    static func target(of rule: RuleDefinition) -> ModuleID? {
        guard rule.enabled, rule.metric == .hotkeyPressed, rule.hotkeyCode != nil else { return nil }
        return rule.targetModule
    }

    /// True when at least one rule would react to a key press.
    public static func hasActiveRule(_ rules: [RuleDefinition]) -> Bool {
        rules.contains { target(of: $0) != nil }
    }

    /// The modules to open for `keyCode`, one per matching rule.
    public static func targetModules(forKeyCode keyCode: UInt32, in rules: [RuleDefinition]) -> [ModuleID] {
        rules.compactMap { $0.hotkeyCode == keyCode ? target(of: $0) : nil }
    }
}

public enum HotkeyKeyNames {
    private static let names: [UInt32: String] = {
        var table: [UInt32: String] = [:]
        let letters: [(UInt32, String)] = [
            (0, "A"), (11, "B"), (8, "C"), (2, "D"), (14, "E"), (3, "F"), (5, "G"), (4, "H"), (34, "I"),
            (38, "J"), (40, "K"), (37, "L"), (46, "M"), (45, "N"), (31, "O"), (35, "P"), (12, "Q"),
            (15, "R"), (1, "S"), (17, "T"), (32, "U"), (9, "V"), (13, "W"), (7, "X"), (16, "Y"), (6, "Z")
        ]
        let digits: [(UInt32, String)] = [
            (29, "0"), (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"), (22, "6"), (26, "7"), (28, "8"), (25, "9")
        ]
        let punctuation: [(UInt32, String)] = [
            (27, "-"), (24, "="), (33, "["), (30, "]"), (42, "\\"), (41, ";"), (39, "'"), (43, ","), (47, "."),
            (44, "/"), (50, "`")
        ]
        let functionKeys: [(UInt32, String)] = [
            (122, "F1"), (120, "F2"), (99, "F3"), (118, "F4"), (96, "F5"), (97, "F6"), (98, "F7"), (100, "F8"),
            (101, "F9"), (109, "F10"), (103, "F11"), (111, "F12"), (105, "F13"), (107, "F14"), (113, "F15"),
            (106, "F16"), (64, "F17"), (79, "F18"), (80, "F19"), (90, "F20")
        ]
        let special: [(UInt32, String)] = [
            (123, "←"), (124, "→"), (125, "↓"), (126, "↑"), (36, "↩"), (48, "⇥"), (51, "⌫"), (53, "⎋")
        ]
        for (code, name) in letters + digits + punctuation + functionKeys + special { table[code] = name }
        return table
    }()

    /// The name of one key, such as "K", "F5", "←" or "Space". Unknown codes read "Key <code>".
    public static func name(forKeyCode keyCode: UInt32) -> String {
        if keyCode == 49 { return L("Space") }
        return names[keyCode] ?? LF("Key %d", Int(keyCode))
    }

    /// The whole shortcut as the monitor sees it: Command and Option plus the key, for example "⌘⌥K".
    public static func shortcut(forKeyCode keyCode: UInt32) -> String {
        "⌘⌥" + name(forKeyCode: keyCode)
    }
}

public final class HotkeyMonitor {
    /// Set while the Settings key recorder waits for a key, so that key is recorded and not also acted on.
    /// Read and written on the main thread only.
    public static var isRecording = false

    #if os(macOS)
    private var globalMonitor: Any?
    private var localMonitor: Any?
    #endif
    private var handler: ((UInt32) -> Void)?

    public init() {}

    /// True while the monitors are installed.
    public var isRunning: Bool {
        #if os(macOS)
        return globalMonitor != nil
        #else
        return false
        #endif
    }

    deinit {
        stop()
    }

    public func start(onKeyDown: @escaping (UInt32) -> Void) {
        stop()
        handler = onKeyDown
        #if os(macOS)
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains([.command, .option]) {
                self?.handler?(UInt32(event.keyCode))
            }
        }
        // A global monitor never sees this app's own events, so the hotkey would stop working
        // while a Settings or popover window is key. The event passes through unchanged.
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains([.command, .option]), !Self.isRecording {
                self?.handler?(UInt32(event.keyCode))
            }
            return event
        }
        #endif
    }

    public func stop() {
        #if os(macOS)
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
        #endif
        handler = nil
    }
}
