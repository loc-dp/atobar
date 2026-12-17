import Foundation
#if arch(arm64)
import IOKit
#endif

/// One IOReport delta: cluster and GPU frequencies (nil when idle) and GPU, CPU, Neural Engine and memory
/// power (each nil until it has read above 0).
public struct IOReportReading: Equatable, Sendable {
    public var eClusterMHz: Double?
    public var pClusterMHz: Double?
    public var gpuMHz: Double?
    public var gpuWatts: Double?
    public var energy: EnergyRails

    public init(
        eClusterMHz: Double? = nil, pClusterMHz: Double? = nil, gpuMHz: Double? = nil, gpuWatts: Double? = nil,
        energy: EnergyRails = EnergyRails()
    ) {
        self.eClusterMHz = eClusterMHz
        self.pClusterMHz = pClusterMHz
        self.gpuMHz = gpuMHz
        self.gpuWatts = gpuWatts
        self.energy = energy
    }
}

public protocol IOReportSampling: AnyObject, Sendable {
    /// Nil on the priming call and when IOReport is unavailable.
    func sample() -> IOReportReading?
    /// Drops the previous sample; the next `sample()` primes.
    func reset()
}

/// Reads CPU cluster and GPU frequencies and GPU energy from the private `libIOReport` without root.
///
/// The library is loaded with `dlopen` and the subscription is made lazily on the first `sample()`, so an
/// instance that is never sampled costs nothing. Any missing symbol or failed subscription disables the
/// sampler for good. Meant to be called from one serial sampler queue; the lock only makes a stray call
/// from elsewhere safe (two callers would still share one previous sample, so their deltas interleave).
public final class IOReportSampler: IOReportSampling, @unchecked Sendable {
    public init() {}

    #if arch(arm64)
    private enum Setup {
        case pending
        case ready(IOReportSubscription)
        case disabled
    }

    private let lock = NSLock()
    private var setup: Setup = .pending
    private var previous: (sample: CFDictionary, time: DispatchTime)?
    private var gpuEnergyLatch = EnergyLatch()
    private var railLatches = EnergyRailLatches()

    public func sample() -> IOReportReading? {
        lock.lock()
        defer { lock.unlock() }
        guard let subscription = readySubscription() else { return nil }
        return autoreleasepool { () -> IOReportReading? in
            let now = DispatchTime.now()
            guard let current = subscription.takeSample() else { return nil }
            let last = previous
            previous = (current, now)
            guard let last else { return nil }
            let seconds = Double(now.uptimeNanoseconds - last.time.uptimeNanoseconds) / 1e9
            guard let delta = subscription.api.createDelta(last.sample, current, nil)?.takeRetainedValue() else {
                return nil
            }
            var reading = subscription.reading(from: delta, seconds: seconds)
            reading.gpuWatts = gpuEnergyLatch.pass(reading.gpuWatts)
            reading.energy = railLatches.pass(reading.energy)
            return reading
        }
    }

    public func reset() {
        lock.lock()
        previous = nil
        lock.unlock()
    }

    /// Caller holds `lock`.
    private func readySubscription() -> IOReportSubscription? {
        switch setup {
        case .ready(let subscription):
            return subscription
        case .disabled:
            return nil
        case .pending:
            let made = autoreleasepool { IOReportAPI.shared.flatMap(IOReportSubscription.init(api:)) }
            setup = made.map(Setup.ready) ?? .disabled
            return made
        }
    }
    #else
    public func sample() -> IOReportReading? { nil }
    public func reset() {}
    #endif
}

#if arch(arm64)
/// The `libIOReport` entry points, resolved once. Nil when the library or any symbol is missing.
struct IOReportAPI {
    typealias CopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    typealias MergeChannels = @convention(c) (CFMutableDictionary, CFDictionary, CFTypeRef?) -> Void
    typealias CreateSubscription = @convention(c) (
        UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?
    ) -> Unmanaged<CFTypeRef>?
    typealias CreateSamples = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias CreateDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias GetString = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    typealias SimpleInteger = @convention(c) (CFDictionary, Int32) -> Int64
    typealias StateCount = @convention(c) (CFDictionary) -> Int32
    typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    typealias StateResidency = @convention(c) (CFDictionary, Int32) -> Int64

    let copyChannels: CopyChannels
    let mergeChannels: MergeChannels
    let createSubscription: CreateSubscription
    let createSamples: CreateSamples
    let createDelta: CreateDelta
    let subGroup: GetString
    let channelName: GetString
    let unitLabel: GetString
    let simpleInteger: SimpleInteger
    let stateCount: StateCount
    let stateName: StateName
    let stateResidency: StateResidency

    static let shared: IOReportAPI? = IOReportAPI()

    private init?() {
        // The handle is kept for the life of the process; the symbols below point into it.
        guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func load<T>(_ name: String, as _: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let copyChannels = load("IOReportCopyChannelsInGroup", as: CopyChannels.self),
              let mergeChannels = load("IOReportMergeChannels", as: MergeChannels.self),
              let createSubscription = load("IOReportCreateSubscription", as: CreateSubscription.self),
              let createSamples = load("IOReportCreateSamples", as: CreateSamples.self),
              let createDelta = load("IOReportCreateSamplesDelta", as: CreateDelta.self),
              let subGroup = load("IOReportChannelGetSubGroup", as: GetString.self),
              let channelName = load("IOReportChannelGetChannelName", as: GetString.self),
              let unitLabel = load("IOReportChannelGetUnitLabel", as: GetString.self),
              let simpleInteger = load("IOReportSimpleGetIntegerValue", as: SimpleInteger.self),
              let stateCount = load("IOReportStateGetCount", as: StateCount.self),
              let stateName = load("IOReportStateGetNameForIndex", as: StateName.self),
              let stateResidency = load("IOReportStateGetResidency", as: StateResidency.self) else { return nil }
        self.copyChannels = copyChannels
        self.mergeChannels = mergeChannels
        self.createSubscription = createSubscription
        self.createSamples = createSamples
        self.createDelta = createDelta
        self.subGroup = subGroup
        self.channelName = channelName
        self.unitLabel = unitLabel
        self.simpleInteger = simpleInteger
        self.stateCount = stateCount
        self.stateName = stateName
        self.stateResidency = stateResidency
    }

    /// `Get` functions return +0 strings.
    func string(_ get: GetString, _ channel: CFDictionary) -> String? {
        get(channel)?.takeUnretainedValue() as String?
    }
}

/// A live subscription plus the DVFS tables used to turn state residencies into MHz.
final class IOReportSubscription {
    static let cpuSubGroup = "CPU Core Performance States"
    static let gpuSubGroup = "GPU Performance States"
    static let gpuEnergyChannel = "GPU Energy"
    static let gpuChannel = "GPUPH"

    let api: IOReportAPI
    private let subscription: CFTypeRef
    private let channels: CFMutableDictionary
    private let eTable: [Double]
    private let pTable: [Double]
    private let gpuTable: [Double]

    init?(api: IOReportAPI) {
        // Copy* returns +1.
        guard let cpu = api.copyChannels("CPU Stats" as CFString, Self.cpuSubGroup as CFString, 0, 0, 0)?.takeRetainedValue(),
              let gpu = api.copyChannels("GPU Stats" as CFString, Self.gpuSubGroup as CFString, 0, 0, 0)?.takeRetainedValue() else {
            return nil
        }
        api.mergeChannels(cpu, gpu, nil)
        // Without the Energy Model group the frequencies still work and GPU power stays nil.
        if let energy = api.copyChannels("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() {
            // Energy Model has ~200 channels; keep only the GPU and the rails so each sample stays cheap.
            let energyOnly = NSMutableDictionary(dictionary: energy as NSDictionary)
            let energyChannels = (energyOnly["IOReportChannels"] as? [NSDictionary]) ?? []
            energyOnly["IOReportChannels"] = energyChannels.filter {
                guard let name = api.string(api.channelName, $0 as CFDictionary) else { return false }
                return name == Self.gpuEnergyChannel || IOReportEnergyChannels.rail(for: name) != nil
            }
            api.mergeChannels(cpu, energyOnly as CFDictionary, nil)
        }

        // Create* returns +1, and so does the subscribed-channels out-param. Take the out-param first so a
        // failed subscription cannot leak it.
        var subscribed: Unmanaged<CFMutableDictionary>?
        let made = api.createSubscription(nil, cpu, &subscribed, 0, nil)
        let channels = subscribed?.takeRetainedValue()
        guard let subscription = made?.takeRetainedValue(), let channels else {
            return nil
        }
        self.api = api
        self.subscription = subscription
        self.channels = channels
        eTable = Self.dvfsTable("voltage-states1-sram")
        pTable = Self.dvfsTable("voltage-states5-sram")
        var gpuTable = Self.dvfsTable("voltage-states9")
        if gpuTable.isEmpty { gpuTable = Self.dvfsTable("voltage-states9-sram") }
        if gpuTable.first == 0 { gpuTable.removeFirst() }
        self.gpuTable = gpuTable
    }

    func takeSample() -> CFDictionary? {
        api.createSamples(subscription, channels, nil)?.takeRetainedValue()
    }

    func reading(from delta: CFDictionary, seconds: Double) -> IOReportReading {
        var eCores: [(mhz: Double, active: Int64)] = []
        var pCores: [(mhz: Double, active: Int64)] = []
        var reading = IOReportReading()
        var rails = EnergyRails()
        let list = ((delta as NSDictionary)["IOReportChannels"] as? [NSDictionary]) ?? []
        for item in list {
            let channel = item as CFDictionary
            guard let name = api.string(api.channelName, channel) else { continue }
            if name == Self.gpuEnergyChannel {
                let unit = api.string(api.unitLabel, channel) ?? ""
                reading.gpuWatts = IOReportMath.watts(energy: api.simpleInteger(channel, 0), unit: unit, seconds: seconds)
                continue
            }
            if let rail = IOReportEnergyChannels.rail(for: name) {
                let unit = api.string(api.unitLabel, channel) ?? ""
                if let watts = IOReportMath.watts(energy: api.simpleInteger(channel, 0), unit: unit, seconds: seconds) {
                    switch rail {
                    case .cpu: rails.cpu = (rails.cpu ?? 0) + watts
                    case .neuralEngine: rails.neuralEngine = (rails.neuralEngine ?? 0) + watts
                    case .memory: rails.memory = (rails.memory ?? 0) + watts
                    }
                }
                continue
            }
            switch api.string(api.subGroup, channel) {
            case Self.cpuSubGroup where name.hasPrefix("ECPU"):
                if let core = IOReportMath.effectiveMHz(states: states(channel), table: eTable) { eCores.append(core) }
            case Self.cpuSubGroup where name.hasPrefix("PCPU"):
                if let core = IOReportMath.effectiveMHz(states: states(channel), table: pTable) { pCores.append(core) }
            case Self.gpuSubGroup where name == Self.gpuChannel:
                reading.gpuMHz = IOReportMath.effectiveMHz(states: states(channel), table: gpuTable)?.mhz
            default:
                break
            }
        }
        reading.energy = rails
        reading.eClusterMHz = IOReportMath.clusterMHz(eCores)
        reading.pClusterMHz = IOReportMath.clusterMHz(pCores)
        return reading
    }

    private func states(_ channel: CFDictionary) -> [(name: String, residency: Int64)] {
        let count = max(0, Int(api.stateCount(channel)))
        return (0..<count).map { index in
            let i = Int32(index)
            return (api.stateName(channel, i)?.takeUnretainedValue() as String? ?? "", api.stateResidency(channel, i))
        }
    }

    private static func dvfsTable(_ key: String) -> [Double] {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("pmgr"))
        guard service != 0 else { return [] }
        defer { IOObjectRelease(service) }
        guard let data = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return [] }
        return IOReportMath.dvfsTable(data)
    }
}
#endif
