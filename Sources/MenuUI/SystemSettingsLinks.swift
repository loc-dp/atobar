import Foundation
#if os(macOS)
import AppKit
#endif

public struct SystemSettingsTarget: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let urlString: String

    public static let all: [SystemSettingsTarget] = [
        SystemSettingsTarget(id: "appearance", title: "Appearance", urlString: "x-apple.systempreferences:com.apple.Appearance-Settings.extension"),
        SystemSettingsTarget(id: "battery", title: "Battery", urlString: "x-apple.systempreferences:com.apple.Battery-Settings.extension"),
        SystemSettingsTarget(id: "bluetooth", title: "Bluetooth", urlString: "x-apple.systempreferences:com.apple.BluetoothSettings"),
        SystemSettingsTarget(id: "datetime", title: "Date & Time", urlString: "x-apple.systempreferences:com.apple.Date-Time-Settings.extension"),
        SystemSettingsTarget(id: "displays", title: "Displays", urlString: "x-apple.systempreferences:com.apple.Displays-Settings.extension"),
        SystemSettingsTarget(id: "keyboard", title: "Keyboard", urlString: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"),
        SystemSettingsTarget(id: "mouse", title: "Mouse", urlString: "x-apple.systempreferences:com.apple.Mouse-Settings.extension"),
        SystemSettingsTarget(id: "network", title: "Network", urlString: "x-apple.systempreferences:com.apple.Network-Settings.extension"),
        SystemSettingsTarget(id: "sharing", title: "Sharing", urlString: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"),
        SystemSettingsTarget(id: "sound", title: "Sound", urlString: "x-apple.systempreferences:com.apple.Sound-Settings.extension"),
        SystemSettingsTarget(id: "storage", title: "Storage", urlString: "x-apple.systempreferences:com.apple.settings.Storage"),
        SystemSettingsTarget(id: "timemachine", title: "Time Machine", urlString: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension"),
        SystemSettingsTarget(id: "wifi", title: "Wi-Fi", urlString: "x-apple.systempreferences:com.apple.wifi-settings-extension")
    ]

    public func open() {
        #if os(macOS)
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}
