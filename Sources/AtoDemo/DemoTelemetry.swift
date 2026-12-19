import Foundation
import AtoCore

/// A fixed telemetry snapshot and chart histories for screenshots. Every value is neutral: no host,
/// user, path, network or process from the machine that renders it.
public enum DemoTelemetry {
    private static let gib: UInt64 = 1 << 30
    private static let mib: UInt64 = 1 << 20

    public static func snapshot() -> TelemetrySnapshot {
        var s = TelemetrySnapshot()
        s.timestamp = DemoClock.now
        s.cpu = cpu()
        s.gpu = gpu()
        s.memory = memory()
        s.disk = disk()
        s.network = network()
        s.sensors = sensors()
        s.battery = battery()
        return s
    }

    /// 120 points per series from fixed seeds; each ends exactly at the snapshot's value.
    public static func histories() -> DemoHistories {
        let s = snapshot()
        return DemoHistories(
            cpu: wander(seed: 11, count: 120, end: s.cpu.totalPercent, swing: 9, floor: 4, ceiling: 70),
            gpu: wander(seed: 12, count: 120, end: s.gpu.utilizationPercent, swing: 8, floor: 2, ceiling: 60),
            memory: wander(seed: 13, count: 120, end: s.memory.pressurePercent, swing: 3, floor: 20, ceiling: 55),
            memoryUsed: wander(seed: 14, count: 120, end: s.memory.usedPercent, swing: 2.5, floor: 50, ceiling: 72),
            diskRead: wander(seed: 15, count: 120, end: s.disk.readBytesPerSec, swing: 14e6, floor: 0, ceiling: 90e6),
            diskWrite: wander(seed: 16, count: 120, end: s.disk.writeBytesPerSec, swing: 7e6, floor: 0, ceiling: 60e6),
            netDown: wander(seed: 17, count: 120, end: s.network.downloadBytesPerSec, swing: 1.6e6, floor: 20e3, ceiling: 8e6),
            netUp: wander(seed: 18, count: 120, end: s.network.uploadBytesPerSec, swing: 120e3, floor: 5e3, ceiling: 700e3)
        )
    }

    /// A smoothed random walk around `end`, eased over its last 30 points onto `end` exactly.
    /// `end` must lie within `floor...ceiling`.
    static func wander(seed: UInt64, count: Int, end: Double, swing: Double, floor: Double, ceiling: Double) -> [Double] {
        var rng = DemoRandom(seed: seed)
        var value = end
        var series = (0..<count).map { _ -> Double in
            value += (end - value) * 0.18 + rng.unit() * swing * 0.55
            value = min(ceiling, max(floor, value))
            return value
        }
        let blend = 30
        let gap = end - series[count - 1]
        for i in (count - blend)..<count {
            let t = Double(i - (count - blend) + 1) / Double(blend)
            series[i] = min(ceiling, max(floor, series[i] + gap * t * t * (3 - 2 * t)))
        }
        series[count - 1] = end
        return series
    }

    // MARK: - Modules

    private static func cpu() -> CPUSample {
        var c = CPUSample()
        // Cores 0-5 efficiency, 6-11 performance; the mean of the twelve totals is 23 %.
        let efficiency: [(Double, Double)] = [(18, 8), (15, 7), (13, 6), (11, 5), (10, 4), (9, 4)]
        let performance: [(Double, Double)] = [(30, 11), (24, 9), (20, 8), (17, 7), (15, 7), (13, 5)]
        c.cores = (efficiency.enumerated().map { CoreLoadSample(id: $0.offset, kind: .efficiency, user: $0.element.0, system: $0.element.1, nice: 0) })
            + (performance.enumerated().map { CoreLoadSample(id: 6 + $0.offset, kind: .performance, user: $0.element.0, system: $0.element.1, nice: 0) })
        let totals = c.cores.map(\.total)
        c.totalPercent = 23
        c.userPercent = 16.6
        c.systemPercent = 6.4
        c.idlePercent = 77
        c.performancePercent = totals[6...].reduce(0, +) / 6
        c.efficiencyPercent = totals[..<6].reduce(0, +) / 6
        c.loadAverage1m = 2.41
        c.loadAverage5m = 2.18
        c.loadAverage15m = 1.97
        c.eClusterMHz = 1_080
        c.pClusterMHz = 1_820
        c.topProcesses = [xcode(cpu: 7.8, memory: 3_200 * mib), safari(cpu: 5.2, memory: 2_450 * mib),
                          tool("node", pid: 48_213, cpu: 3.4, memory: 410 * mib),
                          windowServer(cpu: 2.9, memory: 930 * mib),
                          tool("postgres", pid: 48_377, cpu: 0.8, memory: 190 * mib)]
        return c
    }

    private static func gpu() -> GPUSample {
        var g = GPUSample()
        g.deviceName = "Apple M3 Pro"
        g.utilizationPercent = 18
        g.rendererPercent = 17
        g.tilerPercent = 9
        g.memoryUsedBytes = 1_450 * mib
        g.memoryTotalBytes = 36 * gib
        g.framesPerSecond = 60
        g.frequencyMHz = 612
        g.powerWatts = 1.8
        return g
    }

    private static func memory() -> MemorySample {
        var m = MemorySample()
        m.totalBytes = 36 * gib
        m.appBytes = 14_800 * mib
        m.wiredBytes = 4_900 * mib
        m.compressedBytes = 2_800 * mib
        m.cachedBytes = 5_800 * mib
        m.purgeableBytes = 800 * mib
        // used = 22 500 MiB = 61.0 % of 36 GB; the rest is free including the reclaimable cache.
        m.freeBytes = m.totalBytes - m.usedBytes
        m.swapUsedBytes = 380 * mib
        m.swapTotalBytes = 2 * gib
        m.pageInsPerSec = 42
        m.pageOutsPerSec = 3
        m.pressurePercent = 34
        m.pressureLevel = 1
        m.topProcesses = [xcode(cpu: 7.8, memory: 3_200 * mib), safari(cpu: 5.2, memory: 2_450 * mib),
                          windowServer(cpu: 2.9, memory: 930 * mib),
                          tool("node", pid: 48_213, cpu: 3.4, memory: 410 * mib),
                          finder(cpu: 0.3, memory: 280 * mib)]
        return m
    }

    private static func disk() -> DiskSample {
        var d = DiskSample()
        d.readBytesPerSec = 18.4e6
        d.writeBytesPerSec = 9.1e6
        let total = 1_000_000_000_000 as UInt64
        d.volumes = [DiskVolumeStat(
            id: "demo-volume-1", name: "Macintosh HD", mountPath: "/",
            totalBytes: total, freeBytes: total * 48 / 100, purgeableBytes: 21_000_000_000,
            isInternal: true, isRemovable: false, isEjectable: false
        )]
        d.smartDisks = [SMARTDiskStatus(
            id: "demo-disk-1", deviceName: "Apple SSD", temperatureCelsius: 41, lifeUsedPercent: 4,
            powerOnHours: 612, dataWrittenBytes: 18_400_000_000_000, dataReadBytes: 22_100_000_000_000,
            unsafeShutdowns: 2, mediaErrors: 0, criticalWarning: 0,
            availableSparePercent: 100, availableSpareThresholdPercent: 99, hasHealthData: true
        )]
        d.topProcesses = [
            ProcessGroup(id: "/Applications/Xcode.app", displayName: "Xcode", bundlePath: "/Applications/Xcode.app",
                         bundleIdentifier: "com.apple.dt.Xcode", primaryPID: 612, uid: 501, memberCount: 1,
                         cpuPercent: 7.8, memoryBytes: 3_200 * mib, diskReadBytesPerSec: 9.2e6, diskWriteBytesPerSec: 4.4e6),
            tool("node", pid: 48_213, cpu: 3.4, memory: 410 * mib, read: 5.1e6, write: 2.6e6),
            tool("postgres", pid: 48_377, cpu: 0.8, memory: 190 * mib, read: 2.3e6, write: 1.7e6)
        ]
        return d
    }

    private static func network() -> NetworkSample {
        var n = NetworkSample()
        n.downloadBytesPerSec = 2.4e6
        n.uploadBytesPerSec = 180e3
        n.primaryInterface = "en0"
        n.wifiSSID = "AtoLab"
        n.wifiInterfaceName = "en0"
        n.wifiRSSI = -52
        n.wifiTransmitRateMbps = 866
        n.isVPNConnected = false
        n.isInternetReachable = true
        n.pingLatencyMs = 12
        n.publicIPAddress = ""
        n.interfaces = [NetworkInterfaceStat(
            id: "en0", name: "en0", isUp: true, isVPN: false,
            ipv4Addresses: ["192.0.2.24"], ipv6Addresses: [],
            rxBytesPerSec: 2.4e6, txBytesPerSec: 180e3,
            totalRxBytes: 38_400_000_000, totalTxBytes: 4_900_000_000
        )]
        n.topProcesses = [
            ProcessStat(pid: 701, name: "Safari", netBytesPerSec: 1.9e6),
            ProcessStat(pid: 48_213, name: "node", netBytesPerSec: 310e3),
            ProcessStat(pid: 612, name: "Xcode", netBytesPerSec: 140e3)
        ]
        n.listeningPorts = [
            ListeningPort(
                port: 3000, pid: 48_213, processName: "node", startTime: 0, uid: 501, executablePath: nil,
                scope: .localhost, appBundlePath: nil, isAppHelper: false,
                container: nil, projectFolder: "~/Code/demo-app", stack: .node
            ),
            ListeningPort(
                port: 5432, pid: 48_377, processName: "postgres", startTime: 0, uid: 501, executablePath: nil,
                scope: .localhost, appBundlePath: nil, isAppHelper: false,
                container: DockerContainerRef(
                    id: "demo0000db01", name: "demo-db", image: "postgres:16", runtime: .docker, status: "Up 3 hours"
                ),
                projectFolder: nil, stack: .postgres
            )
        ]
        func process(_ pid: Int32) -> ProjectItem.Kind {
            .process(pid: pid, startTime: 0, uid: 501, executablePath: nil)
        }
        n.projects = ProjectList(projects: [
            ProjectUsage(id: "~/Code/demo-app", name: "demo-app", items: [
                ProjectItem(kind: process(48_213), name: "web", badge: "Next.js", ports: [3000], opensInBrowser: true,
                            memoryBytes: 612_000_000, cpuPercent: 9),
                ProjectItem(kind: .container(id: "demo0000db01"), name: "demo-db", badge: "Docker", ports: [5432],
                            memoryBytes: 96_000_000),
                ProjectItem(kind: process(48_220), name: "worker", badge: "Node", memoryBytes: 188_000_000, cpuPercent: 5)
            ])
        ])
        return n
    }

    private static func sensors() -> SensorsSample {
        let readings: [SensorReading] = [
            SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest", kind: .temperature, value: 63),
            SensorReading(id: "group.cpu.p", label: "CPU Performance Cores", kind: .temperature, value: 58),
            SensorReading(id: "group.cpu.e", label: "CPU Efficiency Cores", kind: .temperature, value: 47),
            SensorReading(id: "group.cpu", label: "CPU", kind: .temperature, value: 55),
            SensorReading(id: "group.gpu", label: "GPU", kind: .temperature, value: 52),
            SensorReading(id: "group.ssd", label: "SSD", kind: .temperature, value: 45),
            SensorReading(id: "PSTR", label: "System Total Power", kind: .power, value: 11.6, isSimple: false),
            // Unplugged: the adapter delivers nothing and the battery gives what the Mac uses.
            SensorReading(id: "PDTR", label: "DC In Power", kind: .power, value: 0, isSimple: false),
            SensorReading(id: "PPBR", label: "Battery Power", kind: .power, value: -9.4, isSimple: false)
        ]
        let fans = [
            FanReading(id: 0, label: "Left fan", currentRPM: 1_480, minRPM: 1_200, maxRPM: 5_800),
            FanReading(id: 1, label: "Right fan", currentRPM: 1_510, minRPM: 1_200, maxRPM: 5_800)
        ]
        var s = SensorsSample(sensors: readings, fans: fans, fanControlAvailable: true)
        s.temperatureSensorCount = readings.filter { $0.kind == .temperature }.count
        return s
    }

    private static func battery() -> BatterySample {
        var b = BatterySample()
        b.hasBattery = true
        b.chargePercent = 80
        b.state = .draining
        b.isPluggedIn = false
        b.powerWatts = 9.4
        b.batteryWatts = -9.4
        b.cycleCount = 142
        b.healthPercent = 96
        b.timeRemainingMinutes = 9 * 60 + 20
        b.bluetoothDevices = [
            BluetoothBatteryDevice(id: "demo-keyboard", name: "Keyboard", percent: 74, category: "Keyboard"),
            BluetoothBatteryDevice(id: "demo-mouse", name: "Mouse", percent: 58, category: "Mouse")
        ]
        return b
    }

    // MARK: - Process groups (executable paths stay nil)

    private static func app(
        _ name: String, bundle: String, path: String, pid: Int32, cpu: Double, memory: UInt64
    ) -> ProcessGroup {
        ProcessGroup(
            id: path, displayName: name, bundlePath: path, bundleIdentifier: bundle,
            primaryPID: pid, uid: 501, memberCount: 1, cpuPercent: cpu, memoryBytes: memory,
            children: [ProcessStat(pid: pid, name: name, cpuPercent: cpu, memoryBytes: memory, uid: 501)]
        )
    }

    private static func xcode(cpu: Double, memory: UInt64) -> ProcessGroup {
        app("Xcode", bundle: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", pid: 612, cpu: cpu, memory: memory)
    }

    private static func safari(cpu: Double, memory: UInt64) -> ProcessGroup {
        app("Safari", bundle: "com.apple.Safari", path: "/Applications/Safari.app", pid: 701, cpu: cpu, memory: memory)
    }

    private static func finder(cpu: Double, memory: UInt64) -> ProcessGroup {
        app("Finder", bundle: "com.apple.finder", path: "/System/Library/CoreServices/Finder.app", pid: 455, cpu: cpu, memory: memory)
    }

    private static func windowServer(cpu: Double, memory: UInt64) -> ProcessGroup {
        tool("WindowServer", pid: 160, cpu: cpu, memory: memory, uid: 88)
    }

    private static func tool(
        _ name: String, pid: Int32, cpu: Double, memory: UInt64,
        read: Double = 0, write: Double = 0, uid: UInt32 = 501
    ) -> ProcessGroup {
        ProcessGroup(
            id: ProcessGroup.standaloneID(pid: pid), displayName: name, bundlePath: nil, bundleIdentifier: nil,
            primaryPID: pid, uid: uid, memberCount: 1, cpuPercent: cpu, memoryBytes: memory,
            diskReadBytesPerSec: read, diskWriteBytesPerSec: write,
            children: [ProcessStat(
                pid: pid, name: name, cpuPercent: cpu, memoryBytes: memory,
                diskReadBytesPerSec: read, diskWriteBytesPerSec: write, uid: uid
            )]
        )
    }
}
