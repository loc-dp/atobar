import Foundation
#if os(macOS)
import IOKit
#endif

public enum CoreKind: String, Codable, Sendable {
    case efficiency
    case performance
    /// Cluster type `M` (a middle tier on three-tier chips).
    case middle
    /// A cluster type letter this build does not know.
    case other

    /// Maps a device-tree `cluster-type` letter to a kind. Unknown letters stay `.other`, so a new
    /// tier is never counted as P or E.
    public init(clusterType: String) {
        switch clusterType {
        case "E": self = .efficiency
        case "P": self = .performance
        case "M": self = .middle
        default: self = .other
        }
    }
}

/// Maps logical CPU ids to efficiency/performance kinds using the device tree,
/// where `cluster-type` is authoritative (logical ids are not always P-first).
public enum CoreTopology {
    /// One kind per logical CPU id `0..<totalCores`.
    public static func kinds(clusterTypes: [Int: String], totalCores: Int, perfLevel1Count: Int?) -> [CoreKind] {
        let total = max(0, totalCores)
        if clusterTypes.isEmpty {
            let effCount = min(max(0, perfLevel1Count ?? 0), total)
            return (0..<total).map { $0 < effCount ? .efficiency : .performance }
        }
        // Ids missing from a non-empty map stay performance (the pre-existing default).
        return (0..<total).map { id in
            clusterTypes[id].map(CoreKind.init(clusterType:)) ?? .performance
        }
    }

    /// Logical ids grouped performance, middle, efficiency, then unknown, each ascending.
    public static func displayOrder(_ kinds: [CoreKind]) -> [Int] {
        [CoreKind.performance, .middle, .efficiency, .other].flatMap { kind in
            kinds.indices.filter { kinds[$0] == kind }
        }
    }

    /// Reads `cluster-type` for each CPU under `IODeviceTree:/cpus`, keyed by logical CPU id.
    /// Returns an empty map when the device tree does not expose it.
    public static func readClusterTypes() -> [Int: String] {
        #if os(macOS)
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return [:] }
        defer { IOObjectRelease(cpus) }

        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }

        var result: [Int: String] = [:]
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let idValue = property(entry, "logical-cpu-id") ?? property(entry, "cpu-id")
            guard let id = idValue.flatMap(decodeInt),
                  let type = property(entry, "cluster-type").flatMap(decodeString),
                  !type.isEmpty else { continue }
            result[id] = type
        }
        return result
        #else
        return [:]
        #endif
    }

    #if os(macOS)
    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    #endif

    static func decodeInt(_ value: Any) -> Int? {
        if let data = value as? Data {
            guard data.count == 4 else { return nil }
            let bytes = [UInt8](data)
            return Int(UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
        }
        return (value as? NSNumber)?.intValue
    }

    static func decodeString(_ value: Any) -> String? {
        if let string = value as? String { return string }
        if let data = value as? Data {
            let trimmed = data.prefix { $0 != 0 }
            return String(data: Data(trimmed), encoding: .utf8)
        }
        return nil
    }
}
