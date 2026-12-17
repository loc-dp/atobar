import Foundation
#if os(macOS)
import Darwin
#endif

public final class MemorySampler {
    private var previousPageIns: UInt64 = 0
    private var previousPageOuts: UInt64 = 0
    private var previousSampleDate: Date?
    private let physicalMemoryBytes: UInt64

    public init() {
        #if os(macOS)
        self.physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory
        #else
        self.physicalMemoryBytes = 0
        #endif
    }

    /// Byte figures from the kernel's page counts. xnu reports `free_count` as free plus
    /// speculative pages (`vm_stat` subtracts them to print "Pages free"), and `app` already counts
    /// the speculative pages, so they come out of free to be counted once.
    static func breakdown(
        activePages: UInt64, inactivePages: UInt64, speculativePages: UInt64, wirePages: UInt64,
        compressorPages: UInt64, purgeablePages: UInt64, externalPages: UInt64, freePages: UInt64,
        pageSize: UInt64
    ) -> (app: UInt64, wired: UInt64, compressed: UInt64, purgeable: UInt64, cached: UInt64, free: UInt64) {
        let active = activePages * pageSize
        let inactive = inactivePages * pageSize
        let speculative = speculativePages * pageSize
        let purgeable = purgeablePages * pageSize
        let external = externalPages * pageSize
        let free = freePages > speculativePages ? (freePages - speculativePages) * pageSize : 0

        let appBytes = (active + inactive + speculative) > (purgeable + external)
            ? (active + inactive + speculative) - (purgeable + external)
            : active
        return (
            app: appBytes,
            wired: wirePages * pageSize,
            compressed: compressorPages * pageSize,
            purgeable: purgeable,
            cached: external + purgeable,
            free: free + external + purgeable
        )
    }

    public func sample() -> MemorySample {
        var result = MemorySample()
        result.totalBytes = physicalMemoryBytes
        #if os(macOS)
        let pageSize = UInt64(vm_kernel_page_size)
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(MachHost.port, HOST_VM_INFO64, intPtr, &count)
            }
        }

        if kr == KERN_SUCCESS {
            let breakdown = Self.breakdown(
                activePages: UInt64(vmStats.active_count),
                inactivePages: UInt64(vmStats.inactive_count),
                speculativePages: UInt64(vmStats.speculative_count),
                wirePages: UInt64(vmStats.wire_count),
                compressorPages: UInt64(vmStats.compressor_page_count),
                purgeablePages: UInt64(vmStats.purgeable_count),
                externalPages: UInt64(vmStats.external_page_count),
                freePages: UInt64(vmStats.free_count),
                pageSize: pageSize
            )
            result.appBytes = breakdown.app
            result.wiredBytes = breakdown.wired
            result.compressedBytes = breakdown.compressed
            result.purgeableBytes = breakdown.purgeable
            result.cachedBytes = breakdown.cached
            result.freeBytes = breakdown.free

            let now = Date()
            if let prevDate = previousSampleDate {
                let dt = max(0.001, now.timeIntervalSince(prevDate))
                result.pageInsPerSec = Double(vmStats.pageins &- previousPageIns) / dt
                result.pageOutsPerSec = Double(vmStats.pageouts &- previousPageOuts) / dt
            }
            previousPageIns = vmStats.pageins
            previousPageOuts = vmStats.pageouts
            previousSampleDate = now
        }

        var swapUsage = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swapUsage, &swapSize, nil, 0) == 0 {
            result.swapTotalBytes = swapUsage.xsu_total
            result.swapUsedBytes = swapUsage.xsu_used
        }

        var pressureLevel: Int32 = 0
        var pSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pSize, nil, 0) == 0 {
            result.pressureLevel = Int(pressureLevel)
            let ratio = result.totalBytes > 0 ? (Double(result.usedBytes) / Double(result.totalBytes)) * 100.0 : 0
            switch pressureLevel {
            case 2: result.pressurePercent = max(65.0, ratio)
            case 4: result.pressurePercent = max(85.0, ratio)
            default: result.pressurePercent = ratio
            }
        } else {
            result.pressurePercent = result.usedPercent
        }
        #endif
        return result
    }
}
