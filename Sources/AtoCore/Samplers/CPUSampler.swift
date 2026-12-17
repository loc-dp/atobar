import Foundation
#if os(macOS)
import Darwin
#endif

public final class CPUSampler {
    private var previousCoreTicks: [[UInt32]] = []
    private let totalCoreCount: Int
    private let kinds: [CoreKind]

    public init() {
        #if os(macOS)
        var ncpu: Int32 = 1
        var size = MemoryLayout<Int32>.size
        sysctlbyname("hw.ncpu", &ncpu, &size, nil, 0)
        self.totalCoreCount = max(1, Int(ncpu))

        var perf1: Int32 = 0
        var p1Size = MemoryLayout<Int32>.size
        let perf1Count: Int? = (sysctlbyname("hw.perflevel1.logicalcpu", &perf1, &p1Size, nil, 0) == 0 && perf1 > 0)
            ? Int(perf1) : nil
        self.kinds = CoreTopology.kinds(
            clusterTypes: CoreTopology.readClusterTypes(),
            totalCores: self.totalCoreCount,
            perfLevel1Count: perf1Count
        )
        #else
        self.totalCoreCount = 1
        self.kinds = [.performance]
        #endif
    }

    public func sample() -> CPUSample {
        var result = CPUSample()
        #if os(macOS)
        sampleCores(into: &result)
        sampleLoadAverage(into: &result)
        #endif
        return result
    }

    #if os(macOS)
    private func sampleCores(into result: inout CPUSample) {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            MachHost.port,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )
        guard kr == KERN_SUCCESS, let infoPtr = cpuInfo else { return }
        defer {
            let byteSize = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: infoPtr), byteSize)
        }

        let count = Int(numCPUs)
        var currentTicks: [[UInt32]] = []
        currentTicks.reserveCapacity(count)

        let stride = Int(CPU_STATE_MAX)
        for i in 0..<count {
            let base = i * stride
            let u = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_USER)])
            let s = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_SYSTEM)])
            let id = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_IDLE)])
            let n = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_NICE)])
            currentTicks.append([u, s, id, n])
        }

        defer { previousCoreTicks = currentTicks }
        guard previousCoreTicks.count == count else { return }

        var sumUser = 0.0
        var sumSystem = 0.0
        var sumIdle = 0.0
        var pSum = 0.0
        var eSum = 0.0
        var pCount = 0
        var eCount = 0
        var byId: [CoreLoadSample] = []
        byId.reserveCapacity(count)

        for i in 0..<count {
            let prev = previousCoreTicks[i]
            let curr = currentTicks[i]
            let dUser = Double(curr[0] &- prev[0])
            let dSys = Double(curr[1] &- prev[1])
            let dIdle = Double(curr[2] &- prev[2])
            let dNice = Double(curr[3] &- prev[3])
            let total = max(1.0, dUser + dSys + dIdle + dNice)

            let uPct = (dUser / total) * 100.0
            let sPct = (dSys / total) * 100.0
            let nPct = (dNice / total) * 100.0
            let iPct = (dIdle / total) * 100.0
            let kind = i < kinds.count ? kinds[i] : .performance

            byId.append(CoreLoadSample(id: i, kind: kind, user: uPct, system: sPct, nice: nPct))
            sumUser += uPct
            sumSystem += sPct
            sumIdle += iPct
            // Middle and unknown tiers count toward the totals but not toward the P or E averages.
            switch kind {
            case .performance:
                pSum += uPct + sPct + nPct
                pCount += 1
            case .efficiency:
                eSum += uPct + sPct + nPct
                eCount += 1
            case .middle, .other:
                break
            }
        }

        let fCount = Double(max(1, count))
        result.userPercent = sumUser / fCount
        result.systemPercent = sumSystem / fCount
        result.idlePercent = sumIdle / fCount
        result.totalPercent = min(100.0, max(0.0, 100.0 - result.idlePercent))
        result.performancePercent = pSum / Double(max(1, pCount))
        result.efficiencyPercent = eCount > 0 ? (eSum / Double(eCount)) : result.performancePercent
        result.cores = CoreTopology.displayOrder(byId.map(\.kind))
            .map { byId[$0] }
    }

    private func sampleLoadAverage(into result: inout CPUSample) {
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 {
            result.loadAverage1m = loads[0]
            result.loadAverage5m = loads[1]
            result.loadAverage15m = loads[2]
        }
    }
    #endif
}

#if os(macOS)
/// `mach_host_self()` adds a send right on every call and nothing releases it, so a sampler that
/// calls it per tick leaks one. The host port is the same for the life of the process: ask once.
enum MachHost {
    static let port: mach_port_t = mach_host_self()
}
#endif
