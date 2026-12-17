import Foundation
import SettingsKit
#if os(macOS)
import IOKit.ps
#endif

/// One battery part of a Bluetooth accessory, as reported by IOPS "Accessory Source" entries.
public struct AccessoryBatteryEntry: Equatable, Sendable {
    public enum Part: Sendable { case left, right, chargingCase, whole }
    public let groupKey: String
    public let name: String
    public let part: Part
    public let percent: Int
    public let isCharging: Bool
    public let category: String

    public init(groupKey: String, name: String, part: Part, percent: Int, isCharging: Bool, category: String) {
        self.groupKey = groupKey
        self.name = name
        self.part = part
        self.percent = percent
        self.isCharging = isCharging
        self.category = category
    }
}

public enum AccessoryBattery {
    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func flag(_ value: Any?) -> Bool {
        if let n = value as? NSNumber { return n.intValue != 0 }
        return false
    }

    public static func entry(from description: [String: Any]) -> AccessoryBatteryEntry? {
        guard (description["Type"] as? String) == "Accessory Source",
              let current = number(description["Current Capacity"]),
              let maxCap = number(description["Max Capacity"]), maxCap > 0 else {
            return nil
        }
        let percent = min(100, max(0, Int((current / maxCap * 100).rounded())))
        let name = (description["Name"] as? String) ?? L("Bluetooth Device")
        let groupKey = (description["Group Identifier"] as? String)
            ?? (description["Accessory Identifier"] as? String)
            ?? name
        let part: AccessoryBatteryEntry.Part
        switch description["Part Identifier"] as? String {
        case "Left": part = .left
        case "Right": part = .right
        case "Case": part = .chargingCase
        default: part = .whole
        }
        return AccessoryBatteryEntry(
            groupKey: groupKey,
            name: name,
            part: part,
            percent: percent,
            isCharging: flag(description["Is Charging"]),
            category: (description["Accessory Category"] as? String) ?? "Bluetooth"
        )
    }

    public static func group(_ entries: [AccessoryBatteryEntry]) -> [BluetoothBatteryDevice] {
        var order: [String] = []
        var buckets: [String: [AccessoryBatteryEntry]] = [:]
        for e in entries {
            if buckets[e.groupKey] == nil { order.append(e.groupKey) }
            buckets[e.groupKey, default: []].append(e)
        }
        return order.compactMap { key in
            guard let parts = buckets[key], let first = parts.first else { return nil }
            func level(_ p: AccessoryBatteryEntry.Part) -> Int? { parts.first { $0.part == p }?.percent }
            let whole = level(.whole), left = level(.left), right = level(.right), pcase = level(.chargingCase)
            let sides = [left, right].compactMap { $0 }
            let percent = whole ?? sides.min() ?? pcase ?? first.percent
            let isSplit = left != nil || right != nil || pcase != nil
            return BluetoothBatteryDevice(
                id: key,
                name: first.name,
                percent: percent,
                category: first.category,
                leftPercent: isSplit ? left : nil,
                rightPercent: isSplit ? right : nil,
                casePercent: isSplit ? pcase : nil,
                isCharging: parts.contains { $0.isCharging }
            )
        }
    }

    private static func normalized(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func merge(
        accessories: [BluetoothBatteryDevice], hid: [BluetoothBatteryDevice]
    ) -> [BluetoothBatteryDevice] {
        let names = Set(accessories.map { normalized($0.name) })
        let ids = Set(accessories.map(\.id))
        let kept = hid.filter { !names.contains(normalized($0.name)) && !ids.contains($0.id) }
        return (accessories + kept).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    #if os(macOS)
    private typealias CopyByType = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?

    /// `IOPSCopyPowerSourcesByType` is private; resolved once, nil when missing.
    private static let copyByType: CopyByType? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let sym = dlsym(handle, "IOPSCopyPowerSourcesByType") else { return nil }
        return unsafeBitCast(sym, to: CopyByType.self)
    }()

    /// Battery levels of Bluetooth accessories (earbuds, headsets, ...) via IOPS type 4.
    public static func readAccessories() -> [BluetoothBatteryDevice] {
        guard let copy = copyByType, let blob = copy(4)?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return []
        }
        var entries: [AccessoryBatteryEntry] = []
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                  let entry = entry(from: desc) else { continue }
            entries.append(entry)
        }
        return group(entries)
    }
    #else
    public static func readAccessories() -> [BluetoothBatteryDevice] { [] }
    #endif
}
