import Foundation
#if os(macOS)
import IOKit
#endif

/// Pure VRAM arithmetic, so the fallback rule can be tested without IOKit.
enum GPUMemory {
    /// Total GPU memory. `allocated` is the driver's allocation total and bounds `inUse` from
    /// above. Without it, drivers that report `free` instead make the total `inUse + free`.
    static func total(inUse: UInt64, allocated: UInt64?, free: UInt64?) -> UInt64 {
        if let allocated { return max(allocated, inUse) }
        guard let free else { return inUse }
        let (sum, overflow) = inUse.addingReportingOverflow(free)
        return overflow ? UInt64.max : sum
    }
}

public final class GPUSampler {
    // The model name never changes while the app runs, so it is read from the registry once.
    private var cachedDeviceName: String?

    public init() {}

    public func sample() -> GPUSample {
        var result = GPUSample()
        #if os(macOS)
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return result
        }
        defer { IOObjectRelease(iterator) }

        // With several accelerators the last model wins; once found it is kept for later samples.
        var foundModel = false
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }

            if cachedDeviceName == nil, let model = ioRegistryProperty(service, "model") as? String {
                result.deviceName = model
                foundModel = true
            }

            if let perf = ioRegistryProperty(service, "PerformanceStatistics") as? [String: Any] {
                let deviceUtil = (perf["Device Utilization %"] as? NSNumber)?.doubleValue
                    ?? (perf["GPU Activity(%)"] as? NSNumber)?.doubleValue
                    ?? 0
                let rendererUtil = (perf["Renderer Utilization %"] as? NSNumber)?.doubleValue ?? deviceUtil
                let tilerUtil = (perf["Tiler Utilization %"] as? NSNumber)?.doubleValue ?? 0
                let inUseMem = (perf["In use system memory"] as? NSNumber)?.uint64Value
                    ?? (perf["vramUsedBytes"] as? NSNumber)?.uint64Value
                    ?? 0
                let allocMem = (perf["Alloc system memory"] as? NSNumber)?.uint64Value
                let freeMem = (perf["vramFreeBytes"] as? NSNumber)?.uint64Value
                let fps = (perf["FPS"] as? NSNumber)?.doubleValue ?? 0

                result.utilizationPercent = max(result.utilizationPercent, deviceUtil)
                result.rendererPercent = max(result.rendererPercent, rendererUtil)
                result.tilerPercent = max(result.tilerPercent, tilerUtil)
                result.memoryUsedBytes += inUseMem
                result.memoryTotalBytes += GPUMemory.total(inUse: inUseMem, allocated: allocMem, free: freeMem)
                result.framesPerSecond = max(result.framesPerSecond, fps)
            }
        }
        if foundModel {
            cachedDeviceName = result.deviceName
        } else if let cachedDeviceName {
            result.deviceName = cachedDeviceName
        }
        #endif
        return result
    }
}
