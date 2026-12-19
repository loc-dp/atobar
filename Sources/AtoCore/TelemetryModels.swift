import Foundation
import SettingsKit

public struct ProcessStat: Identifiable, Codable, Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let cpuPercent: Double
    public let memoryBytes: UInt64
    public let netBytesPerSec: Double
    public let diskReadBytesPerSec: Double
    public let diskWriteBytesPerSec: Double
    /// Mach start time and owner; 0 when unknown (the process pass fills them in).
    public let startTime: UInt64
    public let uid: UInt32
    /// Executable path from the process pass; nil when unknown or unreadable.
    public let executablePath: String?

    public var id: Int32 { pid }

    public init(
        pid: Int32,
        name: String,
        cpuPercent: Double = 0,
        memoryBytes: UInt64 = 0,
        netBytesPerSec: Double = 0,
        diskReadBytesPerSec: Double = 0,
        diskWriteBytesPerSec: Double = 0,
        startTime: UInt64 = 0,
        uid: UInt32 = 0,
        executablePath: String? = nil
    ) {
        self.pid = pid
        self.name = name
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.netBytesPerSec = netBytesPerSec
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.startTime = startTime
        self.uid = uid
        self.executablePath = executablePath
    }

    func withIdentity(startTime: UInt64, uid: UInt32, executablePath: String?) -> ProcessStat {
        ProcessStat(
            pid: pid, name: name, cpuPercent: cpuPercent, memoryBytes: memoryBytes,
            netBytesPerSec: netBytesPerSec, diskReadBytesPerSec: diskReadBytesPerSec,
            diskWriteBytesPerSec: diskWriteBytesPerSec, startTime: startTime, uid: uid,
            executablePath: executablePath
        )
    }
}

public struct CoreLoadSample: Identifiable, Codable, Equatable, Sendable {
    public let id: Int
    public let kind: CoreKind
    public let user: Double
    public let system: Double
    public let nice: Double

    public var isPerformanceCore: Bool { kind == .performance }
    public var total: Double { min(100.0, max(0.0, user + system + nice)) }

    public init(id: Int, kind: CoreKind, user: Double, system: Double, nice: Double) {
        self.id = id
        self.kind = kind
        self.user = user
        self.system = system
        self.nice = nice
    }

    public init(id: Int, isPerformanceCore: Bool, user: Double, system: Double, nice: Double) {
        self.init(id: id, kind: isPerformanceCore ? .performance : .efficiency, user: user, system: system, nice: nice)
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, isPerformanceCore, user, system, nice
    }

    /// Older snapshots carry only `isPerformanceCore`; they decode to performance or efficiency.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        if let kind = try c.decodeIfPresent(CoreKind.self, forKey: .kind) {
            self.kind = kind
        } else {
            self.kind = try c.decode(Bool.self, forKey: .isPerformanceCore) ? .performance : .efficiency
        }
        user = try c.decode(Double.self, forKey: .user)
        system = try c.decode(Double.self, forKey: .system)
        nice = try c.decode(Double.self, forKey: .nice)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(isPerformanceCore, forKey: .isPerformanceCore)
        try c.encode(user, forKey: .user)
        try c.encode(system, forKey: .system)
        try c.encode(nice, forKey: .nice)
    }
}

public struct CPUSample: Codable, Equatable, Sendable {
    public var totalPercent: Double = 0
    public var userPercent: Double = 0
    public var systemPercent: Double = 0
    public var idlePercent: Double = 100
    public var performancePercent: Double = 0
    public var efficiencyPercent: Double = 0
    public var loadAverage1m: Double = 0
    public var loadAverage5m: Double = 0
    public var loadAverage15m: Double = 0
    public var cores: [CoreLoadSample] = []
    public var topProcesses: [ProcessGroup] = []
    /// Effective cluster frequencies from IOReport; nil while idle or when IOReport is not read.
    public var eClusterMHz: Double?
    public var pClusterMHz: Double?

    public init() {}
}

public struct GPUSample: Codable, Equatable, Sendable {
    public var deviceName: String = "Apple GPU"
    public var utilizationPercent: Double = 0
    public var rendererPercent: Double = 0
    public var tilerPercent: Double = 0
    public var memoryUsedBytes: UInt64 = 0
    public var memoryTotalBytes: UInt64 = 0
    public var framesPerSecond: Double = 0
    /// From IOReport; nil while idle or when IOReport is not read.
    public var frequencyMHz: Double?
    public var powerWatts: Double?

    public init() {}
}

/// IOReport power of the rails beside the GPU, each nil until its channel has read above 0.
public struct EnergyRails: Codable, Equatable, Sendable {
    public var cpu: Double?
    public var neuralEngine: Double?
    public var memory: Double?

    public init(cpu: Double? = nil, neuralEngine: Double? = nil, memory: Double? = nil) {
        self.cpu = cpu
        self.neuralEngine = neuralEngine
        self.memory = memory
    }
}

public struct MemorySample: Codable, Equatable, Sendable {
    public var totalBytes: UInt64 = 0
    public var appBytes: UInt64 = 0
    public var wiredBytes: UInt64 = 0
    public var compressedBytes: UInt64 = 0
    public var freeBytes: UInt64 = 0
    public var purgeableBytes: UInt64 = 0
    /// File cache plus purgeable memory: counted in `freeBytes` because macOS reclaims it on demand.
    public var cachedBytes: UInt64 = 0
    public var swapUsedBytes: UInt64 = 0
    public var swapTotalBytes: UInt64 = 0
    public var pageInsPerSec: Double = 0
    public var pageOutsPerSec: Double = 0
    public var pressurePercent: Double = 0
    /// Kernel memory pressure level: 1 normal, 2 warning, 4 critical (0 if unknown).
    public var pressureLevel: Int = 0
    public var topProcesses: [ProcessGroup] = []

    public var usedBytes: UInt64 { appBytes + wiredBytes + compressedBytes }

    public var usedPercent: Double {
        guard totalBytes > 0 else { return 0 }
        return (Double(usedBytes) / Double(totalBytes)) * 100.0
    }

    public init() {}
}

public struct DiskVolumeStat: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let mountPath: String
    public let totalBytes: UInt64
    public let freeBytes: UInt64
    public let purgeableBytes: UInt64
    public let isInternal: Bool
    public let isRemovable: Bool
    public let isEjectable: Bool

    public var usedBytes: UInt64 { totalBytes > freeBytes ? totalBytes - freeBytes : 0 }

    /// External media macOS can unmount and eject. Never the boot volume or an internal disk.
    public var canEject: Bool { (isEjectable || isRemovable) && !isInternal && mountPath != "/" }

    public var usedPercent: Double {
        guard totalBytes > 0 else { return 0 }
        return (Double(usedBytes) / Double(totalBytes)) * 100.0
    }

    public init(
        id: String,
        name: String,
        mountPath: String,
        totalBytes: UInt64,
        freeBytes: UInt64,
        purgeableBytes: UInt64,
        isInternal: Bool = true,
        isRemovable: Bool = false,
        isEjectable: Bool = false
    ) {
        self.id = id
        self.name = name
        self.mountPath = mountPath
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.purgeableBytes = purgeableBytes
        self.isInternal = isInternal
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
    }
}

public struct SMARTDiskStatus: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let deviceName: String
    public let temperatureCelsius: Double?
    public let lifeUsedPercent: Int?
    public let powerOnHours: Int?
    public let dataWrittenBytes: UInt64?
    public let dataReadBytes: UInt64?
    public let unsafeShutdowns: Int?
    public let mediaErrors: Int?
    public let criticalWarning: UInt8?
    public let availableSparePercent: Int?
    public let availableSpareThresholdPercent: Int?
    /// False for drives that appear by name only (ATA, USB, or a failed NVMe read).
    public let hasHealthData: Bool

    public init(
        id: String,
        deviceName: String,
        temperatureCelsius: Double? = nil,
        lifeUsedPercent: Int? = nil,
        powerOnHours: Int? = nil,
        dataWrittenBytes: UInt64? = nil,
        dataReadBytes: UInt64? = nil,
        unsafeShutdowns: Int? = nil,
        mediaErrors: Int? = nil,
        criticalWarning: UInt8? = nil,
        availableSparePercent: Int? = nil,
        availableSpareThresholdPercent: Int? = nil,
        hasHealthData: Bool = false
    ) {
        self.id = id
        self.deviceName = deviceName
        self.temperatureCelsius = temperatureCelsius
        self.lifeUsedPercent = lifeUsedPercent
        self.powerOnHours = powerOnHours
        self.dataWrittenBytes = dataWrittenBytes
        self.dataReadBytes = dataReadBytes
        self.unsafeShutdowns = unsafeShutdowns
        self.mediaErrors = mediaErrors
        self.criticalWarning = criticalWarning
        self.availableSparePercent = availableSparePercent
        self.availableSpareThresholdPercent = availableSpareThresholdPercent
        self.hasHealthData = hasHealthData
    }

    /// Snapshots written before the health fields existed still decode; a stored `isHealthy` is ignored.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            deviceName: try c.decode(String.self, forKey: .deviceName),
            temperatureCelsius: try c.decodeIfPresent(Double.self, forKey: .temperatureCelsius),
            lifeUsedPercent: try c.decodeIfPresent(Int.self, forKey: .lifeUsedPercent),
            powerOnHours: try c.decodeIfPresent(Int.self, forKey: .powerOnHours),
            dataWrittenBytes: try c.decodeIfPresent(UInt64.self, forKey: .dataWrittenBytes),
            dataReadBytes: try c.decodeIfPresent(UInt64.self, forKey: .dataReadBytes),
            unsafeShutdowns: try c.decodeIfPresent(Int.self, forKey: .unsafeShutdowns),
            mediaErrors: try c.decodeIfPresent(Int.self, forKey: .mediaErrors),
            criticalWarning: try c.decodeIfPresent(UInt8.self, forKey: .criticalWarning),
            availableSparePercent: try c.decodeIfPresent(Int.self, forKey: .availableSparePercent),
            availableSpareThresholdPercent: try c.decodeIfPresent(Int.self, forKey: .availableSpareThresholdPercent),
            hasHealthData: try c.decodeIfPresent(Bool.self, forKey: .hasHealthData) ?? false
        )
    }
}

public struct DiskSample: Codable, Equatable, Sendable {
    public var readBytesPerSec: Double = 0
    public var writeBytesPerSec: Double = 0
    public var volumes: [DiskVolumeStat] = []
    public var smartDisks: [SMARTDiskStatus] = []
    public var topProcesses: [ProcessGroup] = []

    public init() {}
}

public struct NetworkInterfaceStat: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let isUp: Bool
    public let isVPN: Bool
    public let ipv4Addresses: [String]
    public let ipv6Addresses: [String]
    public let rxBytesPerSec: Double
    public let txBytesPerSec: Double
    public let totalRxBytes: UInt64
    public let totalTxBytes: UInt64

    public init(
        id: String,
        name: String,
        isUp: Bool,
        isVPN: Bool,
        ipv4Addresses: [String],
        ipv6Addresses: [String],
        rxBytesPerSec: Double,
        txBytesPerSec: Double,
        totalRxBytes: UInt64,
        totalTxBytes: UInt64
    ) {
        self.id = id
        self.name = name
        self.isUp = isUp
        self.isVPN = isVPN
        self.ipv4Addresses = ipv4Addresses
        self.ipv6Addresses = ipv6Addresses
        self.rxBytesPerSec = rxBytesPerSec
        self.txBytesPerSec = txBytesPerSec
        self.totalRxBytes = totalRxBytes
        self.totalTxBytes = totalTxBytes
    }
}

public struct NetworkSample: Codable, Equatable, Sendable {
    public var downloadBytesPerSec: Double = 0
    public var uploadBytesPerSec: Double = 0
    public var primaryInterface: String = ""
    public var wifiSSID: String = ""
    /// Wi-Fi interface name (e.g. en0) when Wi-Fi is powered on; readable without Location access.
    public var wifiInterfaceName: String = ""
    /// Signal strength in dBm, nil when not associated.
    public var wifiRSSI: Int? = nil
    /// Current transmit rate in Mbps, nil when not associated.
    public var wifiTransmitRateMbps: Double? = nil
    public var isVPNConnected: Bool = false
    public var isInternetReachable: Bool = false
    public var pingLatencyMs: Double? = nil
    public var publicIPAddress: String = ""
    public var interfaces: [NetworkInterfaceStat] = []
    public var topProcesses: [ProcessStat] = []
    /// The user's listening TCP ports; nil unless the Network popover is open.
    public var listeningPorts: [ListeningPort]? = nil
    /// The same ports by project; nil unless the Network popover is open. Memory and CPU are filled in
    /// only while the card shows projects.
    public var projects: ProjectList? = nil

    public init() {}
}

/// Which interfaces a listening socket accepts connections on.
public enum BindScope: Codable, Equatable, Sendable {
    case localhost
    case all
    case specific(String)
}

public struct DockerContainerRef: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    /// The engine the container runs on; nil when not known.
    public let runtime: ContainerRuntime?
    /// The engine's status line (`Up 3 hours`), when the API gave one.
    public let status: String?

    public init(id: String, name: String, image: String, runtime: ContainerRuntime? = nil, status: String? = nil) {
        self.id = id
        self.name = name
        self.image = image
        self.runtime = runtime
        self.status = status
    }
}

/// One process listening on one TCP port (IPv4 and IPv6 sockets merged).
public struct ListeningPort: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(pid):\(port)" }
    public let port: UInt16
    public let pid: Int32
    public let processName: String
    public let startTime: UInt64
    public let uid: UInt32
    public let executablePath: String?
    public let scope: BindScope
    /// Outermost `.app` of the executable (for the icon); nil for a plain command-line tool.
    public let appBundlePath: String?
    /// The executable is one of the app's own helpers, not the app itself.
    public let isAppHelper: Bool
    public var container: DockerContainerRef?
    /// Full path of the process's current directory when it was first seen; nil when it is `/`,
    /// unreadable or not looked up (apps and helpers).
    public var projectFolder: String?
    /// The language or server the process looks like; nil when nothing matched. A matched
    /// container shows its runtime instead.
    public var stack: PortStack?

    public init(
        port: UInt16,
        pid: Int32,
        processName: String,
        startTime: UInt64,
        uid: UInt32,
        executablePath: String?,
        scope: BindScope,
        appBundlePath: String?,
        isAppHelper: Bool,
        container: DockerContainerRef? = nil,
        projectFolder: String? = nil,
        stack: PortStack? = nil
    ) {
        self.port = port
        self.pid = pid
        self.processName = processName
        self.startTime = startTime
        self.uid = uid
        self.executablePath = executablePath
        self.scope = scope
        self.appBundlePath = appBundlePath
        self.isAppHelper = isAppHelper
        self.container = container
        self.projectFolder = projectFolder
        self.stack = stack
    }
}

public enum SensorKind: String, Codable, Sendable {
    case temperature
    case voltage
    case amperage
    case power
    case frequency
}

public struct SensorReading: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let kind: SensorKind
    public let value: Double
    public let isSimple: Bool

    public init(id: String, label: String, kind: SensorKind, value: Double, isSimple: Bool = true) {
        self.id = id
        self.label = label
        self.kind = kind
        self.value = value
        self.isSimple = isSimple
    }
}

public struct FanReading: Identifiable, Codable, Equatable, Sendable {
    public let id: Int
    public let label: String
    public let currentRPM: Double
    public let minRPM: Double
    public let maxRPM: Double
    public let isManual: Bool

    public var speedPercent: Double {
        let span = max(1.0, maxRPM - minRPM)
        return min(100.0, max(0.0, ((currentRPM - minRPM) / span) * 100.0))
    }

    /// The fan's manual-target slider range. A fan reporting a max within 100 rpm of its min still
    /// gets a usable range.
    public var manualTargetRange: ClosedRange<Double> {
        minRPM...max(minRPM + 100, maxRPM)
    }

    /// `rpm` limited to this fan's own manual-target range, so a target chosen for one fan is not
    /// sent unclamped to a fan with different limits.
    public func clampedTargetRPM(_ rpm: Double) -> Double {
        let range = manualTargetRange
        return min(range.upperBound, max(range.lowerBound, rpm))
    }

    public init(
        id: Int,
        label: String,
        currentRPM: Double,
        minRPM: Double,
        maxRPM: Double,
        isManual: Bool = false
    ) {
        self.id = id
        self.label = label
        self.currentRPM = currentRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.isManual = isManual
    }
}

public struct SensorsSample: Codable, Equatable, Sendable {
    public var sensors: [SensorReading] = []
    public var fans: [FanReading] = []
    /// True when the optional root helper is installed and usable.
    public var fanControlAvailable: Bool = false
    /// Last error from the helper, shown in the Fans card.
    public var fanControlError: String? = nil
    /// Temperature keys this Mac has, whether or not this sample lists them one by one (only a
    /// detailed sample does). nil when the sample did not come from a sensors read.
    public var temperatureSensorCount: Int? = nil

    /// ID of the reading that holds the hottest CPU/GPU temperature.
    public static let hottestSensorID = "group.hottest"

    /// Temperature used by rules and fan curves: the hottest CPU/GPU sensor when
    /// known, otherwise the highest temperature reading.
    public var maxTemperatureCelsius: Double? {
        if let hottest = sensors.first(where: { $0.id == Self.hottestSensorID }) {
            return hottest.value
        }
        return sensors.filter { $0.kind == .temperature }.map(\.value).max()
    }

    /// CPU temperature shown in headers: P-core average, then any CPU group, then the hottest sensor.
    public var cpuTemperatureCelsius: Double? {
        reading(id: "group.cpu.p")?.value ?? reading(id: "group.cpu")?.value ?? maxTemperatureCelsius
    }

    public func reading(id: String) -> SensorReading? {
        sensors.first { $0.id == id }
    }

    public init(sensors: [SensorReading] = [], fans: [FanReading] = [], fanControlAvailable: Bool = false) {
        self.sensors = sensors
        self.fans = fans
        self.fanControlAvailable = fanControlAvailable
    }
}

public enum BatteryChargeState: String, Codable, Sendable {
    case unknown
    case charging
    case charged
    case draining
    case paused
}

public struct BluetoothBatteryDevice: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let percent: Int
    public let category: String
    /// Per-part levels for earbuds (AirPods style). Nil for single-battery devices.
    public let leftPercent: Int?
    public let rightPercent: Int?
    public let casePercent: Int?
    public let isCharging: Bool?

    public init(
        id: String, name: String, percent: Int, category: String = "Bluetooth",
        leftPercent: Int? = nil, rightPercent: Int? = nil, casePercent: Int? = nil,
        isCharging: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.percent = percent
        self.category = category
        self.leftPercent = leftPercent
        self.rightPercent = rightPercent
        self.casePercent = casePercent
        self.isCharging = isCharging
    }
}

/// The connected charger as reported by `AppleSmartBattery` `AdapterDetails`. Every field is
/// optional because the keys differ between Macs and adapters.
public struct ChargerInfo: Codable, Equatable, Sendable {
    /// Rated output in watts.
    public var watts: Int?
    /// Adapter name or description as the registry reports it, for example "pd charger".
    public var name: String?
    /// Advertised current in milliamps and voltage in millivolts.
    public var currentMilliamps: Int?
    public var voltageMillivolts: Int?
    public var isWireless: Bool = false

    public init(watts: Int? = nil, name: String? = nil, currentMilliamps: Int? = nil,
                voltageMillivolts: Int? = nil, isWireless: Bool = false) {
        self.watts = watts
        self.name = name
        self.currentMilliamps = currentMilliamps
        self.voltageMillivolts = voltageMillivolts
        self.isWireless = isWireless
    }

    /// Protocol label for the rating, from what the registry reports. "pd charger" means USB Power
    /// Delivery, which says nothing about the connector (MagSafe 3 adapters report it too), so it
    /// becomes "USB PD". Generic names such as "ac charger" are not echoed.
    public var kindLabel: String? {
        if isWireless { return L("Wireless") }
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        let words = Set(lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        if lower.contains("magsafe") { return "MagSafe" }
        if words.contains("pd") { return "USB PD" }
        if words.contains("usb") { return "USB" }
        let generic: Set<String> = ["ac", "dc", "power", "charger", "adapter", "adaptor", "supply"]
        if words.isSubset(of: generic) { return nil }
        return raw.prefix(1).uppercased() + raw.dropFirst()
    }

    /// For example "140 W USB PD"; nil when neither a rating nor a name is known.
    public var summary: String? {
        let parts = [watts.map { "\($0) W" }, kindLabel].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

public struct BatterySample: Codable, Equatable, Sendable {
    public var hasBattery: Bool = false
    public var chargePercent: Double = 100
    public var state: BatteryChargeState = .unknown
    public var isPluggedIn: Bool = false
    public var powerWatts: Double = 0
    public var cycleCount: Int = 0
    public var healthPercent: Double = 100
    public var timeRemainingMinutes: Int? = nil
    public var bluetoothDevices: [BluetoothBatteryDevice] = []
    /// The connected charger; nil on battery power or when the registry has no adapter details.
    public var charger: ChargerInfo? = nil
    /// True while AtoBar itself holds the adapter cut, so the Mac runs on the battery with the
    /// cable still in. Set by the coordinator, never by the sampler.
    public var adapterPausedByAtoBar: Bool = false
    /// Battery power from the registry with its direction: positive into the battery, negative out of it.
    /// nil when voltage or current was not read. `powerWatts` is its magnitude.
    public var batteryWatts: Double? = nil
    /// The charge limit in force, as a percentage; nil when battery control is off or unavailable.
    public var chargeLimit: Int? = nil

    /// The Mac has outside power, or would have if AtoBar had not cut it. What "on AC" means for
    /// history, rules and the low-battery colours.
    public var hasExternalPower: Bool { isPluggedIn || adapterPausedByAtoBar }

    /// The charger powers the Mac, whether it charges the battery or not.
    public var isOnCharger: Bool { isPluggedIn && !adapterPausedByAtoBar }

    /// The battery charges: the bolt, green and "Until full" show only then. A held charge and a paused adapter
    /// charge nothing.
    public var showsChargingSigns: Bool { isOnCharger && state == .charging }

    /// A battery below this is never called full: macOS also sets its flag while it holds the charge at a limit.
    public static let fullPercent = 95.0

    public static func chargeState(
        isCharged: Bool, isCharging: Bool, isPluggedIn: Bool, percent: Double
    ) -> BatteryChargeState {
        if isCharged && percent >= fullPercent { return .charged }
        if isCharging { return .charging }
        return isPluggedIn ? .paused : .draining
    }

    /// The time to empty while the battery drains, or to full while it charges. nil otherwise: macOS can keep a
    /// time while it holds the charge, and a sample from before a cut still has its time to full.
    public var currentRemainingMinutes: Int? {
        guard hasBattery else { return nil }
        if adapterPausedByAtoBar { return state == .draining ? timeRemainingMinutes : nil }
        return state == .draining || state == .charging ? timeRemainingMinutes : nil
    }

    public init() {}

    /// Samples stored before `adapterPausedByAtoBar` existed have no value for it: that means false.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hasBattery = try c.decode(Bool.self, forKey: .hasBattery)
        chargePercent = try c.decode(Double.self, forKey: .chargePercent)
        state = try c.decode(BatteryChargeState.self, forKey: .state)
        isPluggedIn = try c.decode(Bool.self, forKey: .isPluggedIn)
        powerWatts = try c.decode(Double.self, forKey: .powerWatts)
        cycleCount = try c.decode(Int.self, forKey: .cycleCount)
        healthPercent = try c.decode(Double.self, forKey: .healthPercent)
        timeRemainingMinutes = try c.decodeIfPresent(Int.self, forKey: .timeRemainingMinutes)
        bluetoothDevices = try c.decode([BluetoothBatteryDevice].self, forKey: .bluetoothDevices)
        charger = try c.decodeIfPresent(ChargerInfo.self, forKey: .charger)
        adapterPausedByAtoBar = try c.decodeIfPresent(Bool.self, forKey: .adapterPausedByAtoBar) ?? false
        batteryWatts = try c.decodeIfPresent(Double.self, forKey: .batteryWatts)
        chargeLimit = try c.decodeIfPresent(Int.self, forKey: .chargeLimit)
    }
}

public struct TelemetrySnapshot: Codable, Equatable, Sendable {
    public var timestamp: Date = Date()
    public var cpu: CPUSample = CPUSample()
    public var gpu: GPUSample = GPUSample()
    /// CPU, Neural Engine and memory power from IOReport, next to the GPU's in `gpu`.
    public var energy: EnergyRails = EnergyRails()
    public var memory: MemorySample = MemorySample()
    public var disk: DiskSample = DiskSample()
    public var network: NetworkSample = NetworkSample()
    public var sensors: SensorsSample = SensorsSample()
    public var battery: BatterySample = BatterySample()
    /// Modules sampled on the tick that produced this snapshot; the others are empty (normal mode)
    /// or carry the previous tick's values (reduced mode). nil means unknown (a snapshot not
    /// produced by a sampling tick): treated as every module being fresh.
    public var freshModules: Set<ModuleID>? = nil
    /// Process matches for the open popover's search; nil when no search is active.
    public var processSearch: ProcessSearchResult? = nil

    public init() {}
}
