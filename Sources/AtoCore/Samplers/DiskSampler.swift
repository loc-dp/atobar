import Foundation
#if os(macOS)
import IOKit
#endif

/// Lifetime read and written byte counters of one storage driver.
struct DiskIOTotals: Equatable {
    var read: UInt64
    var written: UInt64
}

/// Pure delta math for the per-driver counters of `IOBlockStorageDriver` entries.
enum DiskIODelta {
    /// Sum of per-entry growth between two snapshots keyed by registry entry ID. An entry that is
    /// new (a drive attached, a disk image mounted) contributes 0 on its first tick instead of its
    /// whole lifetime total, a vanished entry is ignored, and a counter that went down is a reset
    /// that contributes 0.
    static func delta(current: [UInt64: DiskIOTotals], previous: [UInt64: DiskIOTotals]) -> DiskIOTotals {
        var total = DiskIOTotals(read: 0, written: 0)
        for (id, now) in current {
            guard let before = previous[id] else { continue }
            total.read += CounterDelta.resetting(current: now.read, previous: before.read)
            total.written += CounterDelta.resetting(current: now.written, previous: before.written)
        }
        return total
    }
}

public final class DiskSampler {
    private var previousTotals: [UInt64: DiskIOTotals] = [:]
    private var previousSampleDate: Date?

    // Volume capacity asks the CacheDelete daemon for purgeable space, which costs the
    // whole system real work, so it is cached. S.M.A.R.T. is read by `SMARTMonitor`.
    private var cachedVolumes: [DiskVolumeStat] = []
    private var volumesFetched = Date.distantPast

    public init() {}

    /// `detailed` is true while the Disks popover is open: volumes refresh every 5 s
    /// instead of every 60 s. Read/write speed is measured on every call.
    public func sample(detailed: Bool = false) -> DiskSample {
        var result = DiskSample()
        #if os(macOS)
        let now = Date()
        if now.timeIntervalSince(volumesFetched) >= (detailed ? 5 : 60) {
            cachedVolumes = sampleVolumes()
            volumesFetched = now
        }
        result.volumes = cachedVolumes
        sampleIOThroughput(into: &result)
        #endif
        return result
    }

    #if os(macOS)
    private func sampleVolumes() -> [DiskVolumeStat] {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsLocalKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys),
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }

        var vols: [DiskVolumeStat] = []
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: keys),
                  vals.volumeIsLocal == true else {
                continue
            }
            let name = vals.volumeName ?? url.lastPathComponent
            let total = UInt64(max(0, vals.volumeTotalCapacity ?? 0))
            let freeBasic = UInt64(max(0, vals.volumeAvailableCapacity ?? 0))
            let freeImportant = UInt64(max(0, vals.volumeAvailableCapacityForImportantUsage ?? Int64(freeBasic)))
            let purgeable = freeImportant > freeBasic ? (freeImportant - freeBasic) : 0
            if total == 0 { continue }

            vols.append(
                DiskVolumeStat(
                    id: url.path,
                    name: name,
                    mountPath: url.path,
                    totalBytes: total,
                    freeBytes: freeBasic,
                    purgeableBytes: purgeable,
                    // A volume that does not say it is internal is treated as external.
                    isInternal: vals.volumeIsInternal ?? false,
                    isRemovable: vals.volumeIsRemovable ?? false,
                    isEjectable: vals.volumeIsEjectable ?? false
                )
            )
        }
        return vols
    }

    private func sampleIOThroughput(into result: inout DiskSample) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }

        var totals: [UInt64: DiskIOTotals] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var entryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS,
                  let stats = ioRegistryProperty(service, "Statistics") as? [String: Any] else {
                continue
            }
            totals[entryID] = DiskIOTotals(
                read: (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0,
                written: (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            )
        }

        let now = Date()
        if let prev = previousSampleDate {
            let dt = max(0.001, now.timeIntervalSince(prev))
            let delta = DiskIODelta.delta(current: totals, previous: previousTotals)
            result.readBytesPerSec = Double(delta.read) / dt
            result.writeBytesPerSec = Double(delta.written) / dt
        }
        previousTotals = totals
        previousSampleDate = now
    }
    #endif
}
