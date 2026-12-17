import Foundation
import SMCKit
#if os(macOS)
import IOKit
import IOKit.ps
#endif

/// What battery control needs to know about the battery and the cable, read without root.
public struct BatteryReading: Equatable, Sendable {
    /// nil when it cannot be read.
    public var percent: Int?
    public var isCharging: Bool
    public var isFullyCharged: Bool
    public var externalConnected: Bool
    /// `AppleRawAdapterDetails` is not empty: a cable is in, even while the adapter is cut.
    /// nil when the property is missing.
    public var cableConnected: Bool?
    /// nil unless 0...90.
    public var temperatureCelsius: Double?
    public var isLidClosed: Bool
    /// The SMC key itself, whoever set it. nil when it cannot be read, which says nothing about the adapter.
    public var isAdapterCut: Bool?
    /// The battery's current in mA, from `InstantAmperage` (else `Amperage`): negative while the battery delivers
    /// power, positive while it takes it. nil when it cannot be read.
    public var batteryCurrentMa: Int?

    public init(
        percent: Int? = nil,
        isCharging: Bool = false,
        isFullyCharged: Bool = false,
        externalConnected: Bool = false,
        cableConnected: Bool? = nil,
        temperatureCelsius: Double? = nil,
        isLidClosed: Bool = false,
        isAdapterCut: Bool? = nil,
        batteryCurrentMa: Int? = nil
    ) {
        self.percent = percent
        self.isCharging = isCharging
        self.isFullyCharged = isFullyCharged
        self.externalConnected = externalConnected
        self.cableConnected = cableConnected
        self.temperatureCelsius = temperatureCelsius
        self.isLidClosed = isLidClosed
        self.isAdapterCut = isAdapterCut
        self.batteryCurrentMa = batteryCurrentMa
    }

    /// `battery` holds the `AppleSmartBattery` properties. The SMC temperature wins over the registry's
    /// when it is there. `isAdapterCut` stays nil: it comes from the SMC, not from the registry.
    static func parse(battery: [String: Any], temperature: Double?, lidClosed: Bool?) -> BatteryReading {
        func number(_ key: String) -> Double? { (battery[key] as? NSNumber)?.doubleValue }
        func flag(_ key: String) -> Bool { (battery[key] as? NSNumber)?.boolValue ?? false }

        // Apple silicon reports percentages with a maximum of 100 and Intel reports mAh,
        // so the ratio is right for both.
        var percent: Int?
        if let current = number("CurrentCapacity"), let maximum = number("MaxCapacity"), maximum > 0 {
            percent = Int(min(max(current * 100 / maximum, 0), 100).rounded())
        }
        // The registry keeps a negative current as a wrapped unsigned number, which `int64Value` reads back signed.
        let current = BatteryRegistry.signedInt64(battery["InstantAmperage"])
            ?? BatteryRegistry.signedInt64(battery["Amperage"])
        let cable = (battery["AppleRawAdapterDetails"] as? [Any]).map { !$0.isEmpty }
        // `Temperature` is in hundredths of a degree.
        let degrees = temperature ?? number("Temperature").map { $0 / 100 }
        return BatteryReading(
            percent: percent,
            isCharging: flag("IsCharging"),
            isFullyCharged: flag("FullyCharged"),
            externalConnected: flag("ExternalConnected"),
            cableConnected: cable,
            temperatureCelsius: degrees.flatMap { (0...90).contains($0) ? $0 : nil },
            isLidClosed: lidClosed ?? false,
            batteryCurrentMa: current.map { Int(clamping: $0) }
        )
    }

    /// Reads the registry and the SMC. Blocking, no root. Call off the main actor.
    public static func current() -> BatteryReading {
        #if os(macOS)
        let smc = SharedSMC.read()
        var reading = parse(battery: batteryProperties(), temperature: smc.temperature, lidClosed: lidClosed())
        reading.isAdapterCut = smc.isAdapterCut
        return reading
        #else
        return BatteryReading()
        #endif
    }

    #if os(macOS)
    private static let batteryKeys = [
        "CurrentCapacity", "MaxCapacity", "IsCharging", "FullyCharged", "ExternalConnected",
        "AppleRawAdapterDetails", "Temperature", "InstantAmperage", "Amperage"
    ]

    private static func batteryProperties() -> [String: Any] {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return [:] }
        defer { IOObjectRelease(service) }
        var out: [String: Any] = [:]
        for key in batteryKeys {
            if let value = ioRegistryProperty(service, key) { out[key] = value }
        }
        return out
    }

    private static func lidClosed() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return (ioRegistryProperty(service, "AppleClamshellState") as? NSNumber)?.boolValue
    }
    #endif
}

#if os(macOS)
/// One SMC connection for the life of the app, opened on first use, because the controller reads
/// every 10 s. The lock serialises the reads, so any thread may call.
private enum SharedSMC {
    private static let lock = NSLock()
    private static var control: SMCBatteryControl?

    static func read() -> (temperature: Double?, isAdapterCut: Bool?) {
        lock.lock()
        defer { lock.unlock() }
        // A failed open is tried again on the next read.
        if control == nil, let connection = SMCConnection() {
            control = SMCBatteryControl(smc: connection)
        }
        guard let control else { return (nil, nil) }
        return (control.temperature(), control.isAdapterCut)
    }
}

/// Calls `onChange` on the main actor whenever the power source changes (plug, unplug, charge state),
/// through a run loop source on the main run loop. The source is taken off at `stop()` or at deinit,
/// and the handler is released with it.
public final class PowerSourceObserver {
    /// What the C callback gets as its context. It is retained once for the source and released
    /// once by `stop()`.
    private final class Box {
        let lock = NSLock()
        var handler: (@MainActor () -> Void)?

        init(_ handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }

        func fire() {
            Task { @MainActor [self] in
                // After `drop()` there is nothing to call.
                currentHandler()?()
            }
        }

        private func currentHandler() -> (@MainActor () -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            return handler
        }

        func drop() {
            lock.lock()
            handler = nil
            lock.unlock()
        }
    }

    private let lock = NSLock()
    private var box: Box?
    private var source: CFRunLoopSource?

    public init(onChange: @escaping @MainActor () -> Void) {
        let box = Box(onChange)
        let context = Unmanaged.passRetained(box)
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().fire()
        }
        guard let created = IOPSNotificationCreateRunLoopSource(callback, context.toOpaque())?.takeRetainedValue() else {
            context.release()
            box.drop()
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), created, .commonModes)
        self.box = box
        self.source = created
    }

    deinit {
        teardown()
    }

    /// Stops the notifications and releases the handler. Safe to call more than once.
    @MainActor
    public func stop() {
        teardown()
    }

    /// Also runs from `deinit` on any thread. The context is released on the main thread, after any
    /// callback that is running there, so a callback never sees a freed box.
    private func teardown() {
        lock.lock()
        let box = self.box
        let source = self.source
        self.box = nil
        self.source = nil
        lock.unlock()
        guard let box, let source else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFRunLoopSourceInvalidate(source)
        box.drop()
        let release = { Unmanaged.passUnretained(box).release() }
        if Thread.isMainThread {
            release()
        } else {
            DispatchQueue.main.async(execute: release)
        }
    }
}
#endif
