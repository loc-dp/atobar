import Foundation
import SettingsKit
#if os(macOS)
import IOKit
#endif

// MARK: - Health

public enum DriveHealth: String, Codable, Sendable {
    case healthy, worn, warning, unknown

    /// What the legacy `isHealthy` flag means: not warning and not unknown.
    var countsAsHealthy: Bool { self == .healthy || self == .worn }
}

extension SMARTDiskStatus {
    /// Derived from the SMART fields, never stored.
    public var health: DriveHealth {
        Self.deriveHealth(
            hasHealthData: hasHealthData,
            criticalWarning: criticalWarning,
            availableSparePercent: availableSparePercent,
            availableSpareThresholdPercent: availableSpareThresholdPercent,
            lifeUsedPercent: lifeUsedPercent
        )
    }

    /// Kept for compatibility: always derived from `health`, true for healthy and worn.
    public var isHealthy: Bool { health.countsAsHealthy }

    /// Life used at or above this percentage counts as worn.
    static let wornLifeUsedPercent = 90

    static func deriveHealth(
        hasHealthData: Bool,
        criticalWarning: UInt8?,
        availableSparePercent: Int?,
        availableSpareThresholdPercent: Int?,
        lifeUsedPercent: Int?
    ) -> DriveHealth {
        guard hasHealthData else { return .unknown }
        if let warning = criticalWarning, warning != 0 { return .warning }
        if let spare = availableSparePercent, let threshold = availableSpareThresholdPercent, spare < threshold {
            return .warning
        }
        if let used = lifeUsedPercent, used >= wornLifeUsedPercent { return .worn }
        return .healthy
    }
}

// MARK: - Parser

/// Parses the 512-byte NVMe SMART / Health Information log page (`NVMeSMARTData`,
/// packed, little-endian) as returned by `SMARTReadData`.
public enum NVMeSMARTParser {
    public static let pageSize = 512
    /// One NVMe data unit is 1000 blocks of 512 bytes.
    static let bytesPerDataUnit: UInt64 = 512_000

    private enum Offset {
        static let criticalWarning = 0
        static let temperature = 1
        static let availableSpare = 3
        static let availableSpareThreshold = 4
        static let percentageUsed = 5
        static let dataUnitsRead = 32
        static let dataUnitsWritten = 48
        static let powerOnHours = 128
        static let unsafeShutdowns = 144
        static let mediaErrors = 160
    }

    public static func parse(_ bytes: [UInt8], id: String, name: String) -> SMARTDiskStatus? {
        guard bytes.count >= pageSize else { return nil }
        let kelvin = Int(bytes[Offset.temperature]) | Int(bytes[Offset.temperature + 1]) << 8
        return SMARTDiskStatus(
            id: id,
            deviceName: name,
            // Kelvin minus 273, as smartctl reports it; 0 means the drive gives no reading.
            temperatureCelsius: kelvin > 0 ? Double(kelvin - 273) : nil,
            lifeUsedPercent: Int(bytes[Offset.percentageUsed]),
            powerOnHours: clampedInt(counter(bytes, at: Offset.powerOnHours)),
            dataWrittenBytes: unitsToBytes(counter(bytes, at: Offset.dataUnitsWritten)),
            dataReadBytes: unitsToBytes(counter(bytes, at: Offset.dataUnitsRead)),
            unsafeShutdowns: clampedInt(counter(bytes, at: Offset.unsafeShutdowns)),
            mediaErrors: clampedInt(counter(bytes, at: Offset.mediaErrors)),
            criticalWarning: bytes[Offset.criticalWarning],
            availableSparePercent: Int(bytes[Offset.availableSpare]),
            availableSpareThresholdPercent: Int(bytes[Offset.availableSpareThreshold]),
            hasHealthData: true
        )
    }

    /// A 128-bit little-endian counter, saturated to `UInt64.max` when the high qword is in use.
    private static func counter(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        if bytes[(offset + 8)..<(offset + 16)].contains(where: { $0 != 0 }) { return UInt64.max }
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(bytes[offset + i]) << (8 * UInt64(i)) }
        return value
    }

    private static func clampedInt(_ value: UInt64) -> Int {
        value > UInt64(Int.max) ? Int.max : Int(value)
    }

    private static func unitsToBytes(_ units: UInt64) -> UInt64 {
        let (bytes, overflow) = units.multipliedReportingOverflow(by: bytesPerDataUnit)
        return overflow ? UInt64.max : bytes
    }
}

// MARK: - Reader

public protocol SMARTReading: AnyObject, Sendable {
    /// One status per SMART-capable drive. Drives that cannot be read have `hasHealthData == false`.
    func readAll() -> [SMARTDiskStatus]
}

/// Reads NVMe SMART data through `NVMeSMARTLib.plugin`, which works without root.
/// ATA "SMART Capable" drives and failed reads are listed by name with no health data.
public final class NVMeSMARTReader: SMARTReading {
    public init() {}

    public func readAll() -> [SMARTDiskStatus] {
        #if os(macOS) && arch(arm64)
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDevice"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var disks: [SMARTDiskStatus] = []
        var usedIDs = Set<String>()
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            let nvmeCapable = Self.boolProperty(service, "NVMe SMART Capable")
            guard nvmeCapable || Self.boolProperty(service, "SMART Capable") else { continue }

            let chars = IORegistryEntryCreateCFProperty(
                service, "Device Characteristics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any]
            let name = (chars?["Product Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceName = (name?.isEmpty == false ? name : nil) ?? L("Storage Device")
            var id = deviceName
            var suffix = 2
            while usedIDs.contains(id) { id = "\(deviceName) #\(suffix)"; suffix += 1 }
            usedIDs.insert(id)

            if nvmeCapable, let bytes = Self.readSMARTPage(service),
               let status = NVMeSMARTParser.parse(bytes, id: id, name: deviceName) {
                disks.append(status)
            } else {
                disks.append(SMARTDiskStatus(id: id, deviceName: deviceName, hasHealthData: false))
            }
        }
        return disks
        #else
        return []
        #endif
    }

    #if os(macOS) && arch(arm64)
    /// The key may sit on a parent (the NVMe controller), so search upward too.
    private static func boolProperty(_ service: io_registry_entry_t, _ key: String) -> Bool {
        let value = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            key as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        )
        return (value as? Bool) ?? false
    }

    private static func uuid(_ b: [UInt8]) -> CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
        )
    }

    // From <IOKit/storage/nvme/NVMeSMARTLibExternal.h> and <IOKit/IOCFPlugIn.h>; the
    // C macros do not import into Swift.
    private static let userClientTypeID = uuid([0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F,
                                                0xB1, 0x0B, 0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F])
    private static let smartInterfaceID = uuid([0xCC, 0xD1, 0xDB, 0x19, 0xFD, 0x9A, 0x4D, 0xAF,
                                                0xBF, 0x95, 0x12, 0x45, 0x4B, 0x23, 0x0A, 0xB6])
    private static let plugInInterfaceID = uuid([0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4,
                                                 0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F])

    /// `IONVMeSMARTInterface` is IUnknown's four pointers (32 bytes), then `UInt16 version`,
    /// `UInt16 revision` and 4 bytes of padding, so `SMARTReadData` is at byte offset 40.
    private static let smartReadDataOffset = 40
    private typealias SMARTReadDataFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> IOReturn

    private static func readSMARTPage(_ service: io_service_t) -> [UInt8]? {
        var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        guard IOCreatePlugInInterfaceForService(service, userClientTypeID, plugInInterfaceID, &plugIn, &score) == KERN_SUCCESS,
              let plugIn, let plugInVtbl = plugIn.pointee?.pointee else {
            return nil
        }
        // `IODestroyPlugInInterface` calls `Stop` (closing the SMART user client) and then
        // `Release`. `Release` alone leaves the client open, and every later read fails.
        defer { _ = IODestroyPlugInInterface(plugIn) }

        var smartRaw: LPVOID?
        guard plugInVtbl.QueryInterface(plugIn, CFUUIDGetUUIDBytes(smartInterfaceID), &smartRaw) == 0,
              let smart = smartRaw else {
            return nil
        }
        // `smart` points at the interface's vtable pointer.
        let unknown = smart.assumingMemoryBound(to: UnsafeMutablePointer<IUnknownVTbl>.self)
        defer { _ = unknown.pointee.pointee.Release(smart) }

        let vtable = UnsafeRawPointer(unknown.pointee)
        guard let fnPtr = vtable.load(fromByteOffset: smartReadDataOffset, as: UnsafeRawPointer?.self) else {
            return nil
        }
        let readData = unsafeBitCast(fnPtr, to: SMARTReadDataFn.self)
        var page = [UInt8](repeating: 0, count: NVMeSMARTParser.pageSize)
        let result = page.withUnsafeMutableBytes { readData(smart, $0.baseAddress) }
        return result == kIOReturnSuccess ? page : nil
    }
    #endif
}

// MARK: - Monitor

/// Throttles SMART reads and keeps the last good value of each drive through short failures.
public final class SMARTMonitor: @unchecked Sendable {
    /// Read interval while the Disks popover is open or a rule needs SSD data.
    public static let fastInterval: TimeInterval = 60
    /// Read interval otherwise.
    public static let slowInterval: TimeInterval = 600
    /// How long a last good reading stands in for a failed one.
    public static let lastGoodLifetime: TimeInterval = 600

    private let reader: SMARTReading
    private let lock = NSLock()
    private var lastRead: Date?
    private var latest: [SMARTDiskStatus] = []
    private var lastGood: [String: (status: SMARTDiskStatus, at: Date)] = [:]
    private var lastGoodOrder: [String] = []
    /// When each drive last appeared in a read result, with or without health data.
    private var lastSeen: [String: Date] = [:]

    public init(reader: SMARTReading) {
        self.reader = reader
    }

    public func current(now: Date, fast: Bool) -> [SMARTDiskStatus] {
        lock.lock()
        defer { lock.unlock() }

        let interval = fast ? Self.fastInterval : Self.slowInterval
        // A negative elapsed time means the clock went back: read rather than stall.
        let due = lastRead.map { now.timeIntervalSince($0) >= interval || now < $0 } ?? true
        if due {
            latest = reader.readAll()
            lastRead = now
            for disk in latest { lastSeen[disk.id] = now }
            for disk in latest where disk.hasHealthData {
                if lastGood[disk.id] == nil { lastGoodOrder.append(disk.id) }
                lastGood[disk.id] = (disk, now)
            }
        }

        var result = latest.map { resolve(id: $0.id, name: $0.deviceName, raw: $0, now: now) }
        let listed = Set(latest.map(\.id))
        // Drives that had data but vanished from the latest read stay listed. An empty read
        // is a failure, so it forgets nothing; a drive missing from a non-empty read for
        // longer than `lastGoodLifetime` was unplugged.
        var forgotten: Set<String> = []
        for id in lastGoodOrder where !listed.contains(id) {
            guard let good = lastGood[id] else { continue }
            let seen = lastSeen[id] ?? good.at
            if !latest.isEmpty, now.timeIntervalSince(seen) > Self.lastGoodLifetime {
                forgotten.insert(id)
                continue
            }
            result.append(resolve(id: id, name: good.status.deviceName, raw: nil, now: now))
        }
        if !forgotten.isEmpty {
            lastGoodOrder.removeAll { forgotten.contains($0) }
            for id in forgotten {
                lastGood[id] = nil
                lastSeen[id] = nil
            }
        }
        return result
    }

    private func resolve(id: String, name: String, raw: SMARTDiskStatus?, now: Date) -> SMARTDiskStatus {
        if let good = lastGood[id], now.timeIntervalSince(good.at) <= Self.lastGoodLifetime {
            return good.status
        }
        if let raw, !raw.hasHealthData { return raw }
        return SMARTDiskStatus(id: id, deviceName: name, hasHealthData: false)
    }
}
