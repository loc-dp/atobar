import Foundation
import SettingsKit
#if os(macOS)
import IOKit
import IOKit.ps
#endif

/// Pure conversions for values read from the `AppleSmartBattery` registry entry.
enum BatteryRegistry {
    /// `InstantAmperage` and `Amperage` are negative while discharging, but the registry stores
    /// them as wrapped unsigned 64-bit numbers, which `as? Double` rejects. Read the raw 64 bits
    /// and reinterpret them as signed.
    static func signedInt64(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value
    }

    /// Capacity health in percent (0...100), or nil when no design capacity is known. Each capacity
    /// key is read from the top level first and then from the nested `BatteryData` dictionary,
    /// where some Macs keep them. The reference capacity is the nominal charge capacity (stable,
    /// and closest to System Settings), else the raw maximum (which moves with charge state and
    /// temperature), else the design capacity itself.
    static func healthPercent(topLevel: [String: Any], batteryData: [String: Any]?) -> Double? {
        func number(_ key: String) -> Double? {
            ((topLevel[key] ?? batteryData?[key]) as? NSNumber)?.doubleValue
        }
        guard let design = number("DesignCapacity"), design > 0 else { return nil }
        // A capacity of 0 or less is a missing reading, not a dead battery: use the next key.
        func positive(_ key: String) -> Double? { number(key).flatMap { $0 > 0 ? $0 : nil } }
        let reference = positive("NominalChargeCapacity") ?? positive("AppleRawMaxCapacity") ?? design
        return min(100.0, max(0.0, (reference / design) * 100.0))
    }

    /// Parses the `AdapterDetails` dictionary. Missing keys are tolerated; nil when it holds
    /// nothing usable. The rating is `Watts`, else voltage times current. The voltage key is
    /// `AdapterVoltage` on current Macs, and `Voltage` is accepted too.
    static func charger(from details: [String: Any]?) -> ChargerInfo? {
        guard let details, !details.isEmpty else { return nil }
        func int(_ key: String) -> Int? { (details[key] as? NSNumber)?.intValue }
        func positive(_ key: String) -> Int? { int(key).flatMap { $0 > 0 ? $0 : nil } }
        func text(_ key: String) -> String? {
            (details[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }
        let voltage = positive("AdapterVoltage") ?? positive("Voltage")
        let current = positive("Current")
        var watts = positive("Watts")
        if watts == nil, let voltage, let current {
            watts = Int((Double(voltage) * Double(current) / 1_000_000).rounded())
        }
        let info = ChargerInfo(
            watts: watts,
            name: text("Name") ?? text("Description"),
            currentMilliamps: current,
            voltageMillivolts: voltage,
            isWireless: (details["IsWireless"] as? NSNumber)?.boolValue ?? false
        )
        return info.summary == nil ? nil : info
    }

    /// Absolute power in watts from millivolts and milliamps (the sign only gives the direction).
    static func watts(voltageMv: Double, amperageMa: Int64) -> Double {
        abs(signedWatts(voltageMv: voltageMv, amperageMa: amperageMa))
    }

    /// Power in watts with the registry's direction: positive into the battery, negative out of it.
    static func signedWatts(voltageMv: Double, amperageMa: Int64) -> Double {
        voltageMv * Double(amperageMa) / 1_000_000.0
    }
}

public final class BatterySampler {
    /// Battery health and cycle count move over weeks, so they are read at most this often.
    static let healthInterval: TimeInterval = 60

    private let accessoryInterval: TimeInterval
    private let readAccessories: () -> [BluetoothBatteryDevice]
    private let readHID: () -> [BluetoothBatteryDevice]
    private let now: () -> Date
    private var cachedAccessories: [BluetoothBatteryDevice] = []
    private var accessoriesReadAt: Date?
    private var cachedHID: [BluetoothBatteryDevice] = []
    private var hidReadAt: Date?
    private var cachedHealth: (cycleCount: Int, healthPercent: Double?)?
    private var healthReadAt: Date?
    /// The charger only shows in the Power popover, so `AdapterDetails` is re-read there (`detailed`)
    /// or when the plug state flips; otherwise the last value is kept.
    private var cachedCharger: ChargerInfo?
    private var chargerReadWhilePluggedIn = false

    public convenience init() {
        self.init(accessoryInterval: 60, readAccessories: AccessoryBattery.readAccessories, now: Date.init)
    }

    init(
        accessoryInterval: TimeInterval,
        readAccessories: @escaping () -> [BluetoothBatteryDevice],
        readHID: (() -> [BluetoothBatteryDevice])? = nil,
        now: @escaping () -> Date
    ) {
        self.accessoryInterval = accessoryInterval
        self.readAccessories = readAccessories
        #if os(macOS)
        self.readHID = readHID ?? BatterySampler.readBluetoothBatteries
        #else
        self.readHID = readHID ?? { [] }
        #endif
        self.now = now
    }

    /// `detailed` is true while the Power popover is open: accessory levels are then read every tick.
    public func sample(detailed: Bool = false) -> BatterySample {
        var result = BatterySample()
        #if os(macOS)
        sampleInternalBattery(into: &result, detailed: detailed)
        result.bluetoothDevices = AccessoryBattery.merge(
            accessories: accessories(detailed: detailed),
            hid: hidDevices(detailed: detailed)
        )
        #endif
        return result
    }

    /// Accessory levels change slowly and the IOPS read is not free, so outside the Power popover
    /// the last result is reused for `accessoryInterval`.
    func accessories(detailed: Bool) -> [BluetoothBatteryDevice] {
        let t = now()
        if !detailed, let readAt = accessoriesReadAt, t >= readAt, t.timeIntervalSince(readAt) < accessoryInterval {
            return cachedAccessories
        }
        cachedAccessories = readAccessories()
        accessoriesReadAt = t
        return cachedAccessories
    }

    /// Same throttle as `accessories(detailed:)`: the HID registry walk is not free either.
    func hidDevices(detailed: Bool) -> [BluetoothBatteryDevice] {
        let t = now()
        if !detailed, let readAt = hidReadAt, t >= readAt, t.timeIntervalSince(readAt) < accessoryInterval {
            return cachedHID
        }
        cachedHID = readHID()
        hidReadAt = t
        return cachedHID
    }

    #if os(macOS)
    private func sampleInternalBattery(into result: inout BatterySample, detailed: Bool) {
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                      (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else {
                    continue
                }
                result.hasBattery = true
                let curCap = (desc[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue ?? 0
                let maxCap = max(1.0, (desc[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue ?? 100)
                result.chargePercent = min(100.0, max(0.0, (curCap / maxCap) * 100.0))

                let sourceState = desc[kIOPSPowerSourceStateKey] as? String
                result.isPluggedIn = (sourceState == kIOPSACPowerValue)
                let isCharging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
                let isCharged = (desc[kIOPSIsChargedKey] as? Bool) ?? false

                result.state = BatterySample.chargeState(
                    isCharged: isCharged, isCharging: isCharging, isPluggedIn: result.isPluggedIn,
                    percent: result.chargePercent
                )

                if let timeToEmpty = desc[kIOPSTimeToEmptyKey] as? Int, timeToEmpty >= 0, !result.isPluggedIn {
                    result.timeRemainingMinutes = timeToEmpty
                } else if let timeToFull = desc[kIOPSTimeToFullChargeKey] as? Int, timeToFull >= 0, isCharging {
                    result.timeRemainingMinutes = timeToFull
                }
            }
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            result.hasBattery = true
            let health = batteryHealth(service)
            result.cycleCount = health.cycleCount
            if let healthPercent = health.healthPercent { result.healthPercent = healthPercent }
            let voltage = (ioRegistryProperty(service, "Voltage") as? NSNumber)?.doubleValue
            let amperage = BatteryRegistry.signedInt64(ioRegistryProperty(service, "InstantAmperage"))
                ?? BatteryRegistry.signedInt64(ioRegistryProperty(service, "Amperage"))
            result.powerWatts = BatteryRegistry.watts(voltageMv: voltage ?? 0, amperageMa: amperage ?? 0)
            // Unread voltage or current is no reading, not 0 W: the direction would be a guess.
            if let voltage, let amperage {
                result.batteryWatts = BatteryRegistry.signedWatts(voltageMv: voltage, amperageMa: amperage)
            }
            if result.isPluggedIn {
                if detailed || !chargerReadWhilePluggedIn {
                    cachedCharger = BatteryRegistry.charger(from: ioRegistryProperty(service, "AdapterDetails") as? [String: Any])
                    chargerReadWhilePluggedIn = true
                }
                result.charger = cachedCharger
            } else {
                cachedCharger = nil
                chargerReadWhilePluggedIn = false
            }
        }
    }

    /// Cycle count and capacity health, re-read at most every `healthInterval`.
    private func batteryHealth(_ service: io_registry_entry_t) -> (cycleCount: Int, healthPercent: Double?) {
        let t = now()
        if let cached = cachedHealth, let readAt = healthReadAt, t >= readAt,
           t.timeIntervalSince(readAt) < Self.healthInterval {
            return cached
        }
        func number(_ key: String) -> Double? {
            (ioRegistryProperty(service, key) as? NSNumber)?.doubleValue
        }
        var topLevel: [String: Any] = [:]
        for key in ["DesignCapacity", "AppleRawMaxCapacity", "NominalChargeCapacity"] {
            if let value = ioRegistryProperty(service, key) { topLevel[key] = value }
        }
        let batteryData = ioRegistryProperty(service, "BatteryData") as? [String: Any]
        let health = (
            cycleCount: Int(number("CycleCount") ?? 0),
            healthPercent: BatteryRegistry.healthPercent(topLevel: topLevel, batteryData: batteryData)
        )
        cachedHealth = health
        healthReadAt = t
        return health
    }

    private static func readBluetoothBatteries() -> [BluetoothBatteryDevice] {
        var devices: [BluetoothBatteryDevice] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleDeviceManagementHIDEventService"),
            &iterator
        ) == KERN_SUCCESS else {
            return devices
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            guard let percent = ioRegistryProperty(service, "BatteryPercent") as? Int else {
                continue
            }
            let product = (ioRegistryProperty(service, "Product") as? String) ?? L("Bluetooth Device")
            let addr = (ioRegistryProperty(service, "DeviceAddress") as? String) ?? product
            let transport = (ioRegistryProperty(service, "Transport") as? String) ?? "Bluetooth"
            devices.append(
                BluetoothBatteryDevice(
                    id: addr,
                    name: product,
                    percent: min(100, max(0, percent)),
                    category: transport
                )
            )
        }
        return devices
    }
    #endif
}
