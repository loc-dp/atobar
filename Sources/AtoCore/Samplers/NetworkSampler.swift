import Foundation
#if os(macOS)
import CoreWLAN
import Darwin
import Network
#endif

/// Pure timing decisions for the network probes, so they can be tested without a clock.
enum NetworkThrottle {
    /// Wait after a successful public IP fetch.
    static let publicIPSuccessInterval: TimeInterval = 300
    /// Wait after a failed public IP fetch (offline, timeout, bad reply).
    static let publicIPFailureInterval: TimeInterval = 60

    /// Every attempt is throttled from `lastAttempt`; only a forced refresh skips the wait.
    static func shouldFetchPublicIP(
        now: Date, lastAttempt: Date, lastAttemptSucceeded: Bool, force: Bool
    ) -> Bool {
        if force { return true }
        let wait = lastAttemptSucceeded ? publicIPSuccessInterval : publicIPFailureInterval
        return now.timeIntervalSince(lastAttempt) >= wait
    }

    /// Longest an interface address list is reused when nothing signals a change.
    static let addressRefreshInterval: TimeInterval = 30

    /// Whether to rebuild the per-interface address list on this tick. A path change, an open
    /// Network popover or an elapsed `interval` all force it; otherwise the cached list is reused.
    static func shouldRecomputeAddresses(
        now: Date, lastRecompute: Date?, pathChanged: Bool, detailed: Bool,
        interval: TimeInterval = addressRefreshInterval
    ) -> Bool {
        pathChanged || detailed || isDue(now: now, last: lastRecompute, interval: interval)
    }

    /// True when `interval` seconds have passed since `last` (or nothing ran yet).
    static func isDue(now: Date, last: Date?, interval: TimeInterval) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= interval
    }
}

#if os(macOS)
enum NetworkAddress {
    /// Numeric text of an IPv4 or IPv6 socket address, or nil for any other family. Uses
    /// `inet_ntop` on a small stack buffer instead of `getnameinfo`.
    static func string(from addr: UnsafePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let family = Int32(addr.pointee.sa_family)
        let ok: Bool
        switch family {
        case AF_INET:
            ok = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                var a = sin.pointee.sin_addr
                return inet_ntop(AF_INET, &a, &buffer, socklen_t(buffer.count)) != nil
            }
        case AF_INET6:
            ok = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                var a = sin6.pointee.sin6_addr
                return inet_ntop(AF_INET6, &a, &buffer, socklen_t(buffer.count)) != nil
            }
        default:
            return nil
        }
        return ok ? String(cString: buffer) : nil
    }
}
#endif

public final class NetworkSampler {
    private var counterTracker = InterfaceCounterTracker()
    private var previousSampleDate: Date?
    /// Guards every field below up to `probesAllowed`: the URLSession, probe and path
    /// monitor queues write them while the sampling queue reads them.
    private let stateLock = NSLock()
    private var cachedPublicIP: String = ""
    private var lastPublicIPFetch: Date = .distantPast
    private var lastPublicIPSucceeded = false
    private var isFetchingPublicIP = false
    /// Whether the user turned the public IP lookup on (`AppSettings.fetchPublicIP`). Off until
    /// the first `noteFetchPublicIP(true)`, so nothing contacts an IP service before settings load.
    private var publicIPEnabled = false
    private let publicIPFetcher: PublicIPFetcher
    private var cachedPingMs: Double?
    private var isPinging = false
    private var lastPingTime: Date = .distantPast
    private var internetReachable = false
    private var primaryIfaceName = ""
    /// Set by the path monitor when the network changed; the next sample rebuilds the address list.
    private var addressesDirty = true
    /// The last `probes` value passed to `sample`. Read on the path monitor queue, written
    /// on the sampling queue, so it sits behind a lock.
    private let probesLock = NSLock()
    private var probesAllowed = true

    private struct WiFiInfo {
        var interfaceName = ""
        var ssid = ""
        var rssi: Int?
        var rate: Double?
    }
    /// Interface addresses from the last recompute, reused until `NetworkThrottle` says otherwise.
    /// Only the sampling queue touches these.
    private var cachedIPv4Map: [String: [String]] = [:]
    private var cachedIPv6Map: [String: [String]] = [:]
    private var lastAddressRecompute: Date?
    private var cachedWiFi = WiFiInfo()
    private var wifiFetched = Date.distantPast

    #if os(macOS)
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "app.atolab.bar.network.path")
    private let probeQueue = DispatchQueue(label: "app.atolab.bar.network.probe", qos: .utility)
    #endif

    /// Asks an IP service for the public address; calls `completion` once, with nil on failure.
    typealias PublicIPFetcher = (_ completion: @escaping (String?) -> Void) -> Void

    public convenience init() {
        self.init(publicIPFetcher: NetworkSampler.fetchPublicIPFromService)
    }

    /// `publicIPFetcher` is the only code that talks to an IP service; tests pass a counting stub.
    init(publicIPFetcher: @escaping PublicIPFetcher) {
        self.publicIPFetcher = publicIPFetcher
        #if os(macOS)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.stateLock.lock()
            self.internetReachable = (path.status == .satisfied)
            self.primaryIfaceName = path.availableInterfaces.first?.name ?? ""
            self.addressesDirty = true
            self.stateLock.unlock()
            // Reduced mode skips the public IP fetch; the next probing sample fetches it.
            if self.shouldRefreshPublicIPOnPathChange(satisfied: path.status == .satisfied) {
                self.refreshPublicIPIfNeeded(force: true)
            }
        }
        pathMonitor.start(queue: monitorQueue)
        #endif
    }

    deinit {
        #if os(macOS)
        pathMonitor.cancel()
        #endif
    }

    /// `detailed` is true while the Network popover is open: latency is probed every 2 s
    /// and Wi-Fi details every 2 s, instead of every 10 s. `processName` resolves the PIDs
    /// in `processNetBytes`. `probes` false (reduced mode) skips the ping and the public IP
    /// refresh; counters and reachability still update.
    public func sample(
        pingHost: String,
        processNetBytes: [Int32: Double] = [:],
        processName: (Int32) -> String? = { _ in nil },
        detailed: Bool = false,
        probes: Bool = true
    ) -> NetworkSample {
        var result = NetworkSample()
        noteProbes(probes)
        #if os(macOS)
        let now = Date()
        let dt = previousSampleDate.map { max(0.001, now.timeIntervalSince($0)) }

        var rawCounters: [String: (rx: UInt64, tx: UInt64, isUp: Bool)] = [:]
        stateLock.lock()
        let pathChanged = addressesDirty
        addressesDirty = false
        stateLock.unlock()
        let recomputeAddresses = NetworkThrottle.shouldRecomputeAddresses(
            now: now, lastRecompute: lastAddressRecompute, pathChanged: pathChanged, detailed: detailed
        )
        var ipv4Map: [String: [String]] = [:]
        var ipv6Map: [String: [String]] = [:]

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { freeifaddrs(first) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let ifa = cursor {
                defer { cursor = ifa.pointee.ifa_next }
                let name = String(cString: ifa.pointee.ifa_name)
                let flags = Int32(ifa.pointee.ifa_flags)
                let isUp = (flags & IFF_UP) != 0
                let isLoopback = (flags & IFF_LOOPBACK) != 0
                if isLoopback { continue }

                guard let addr = ifa.pointee.ifa_addr else { continue }
                let family = Int32(addr.pointee.sa_family)

                if family == AF_LINK, let dataPtr = ifa.pointee.ifa_data {
                    let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                    let prev = rawCounters[name]
                    rawCounters[name] = (
                        rx: max(prev?.rx ?? 0, UInt64(ifData.ifi_ibytes)),
                        tx: max(prev?.tx ?? 0, UInt64(ifData.ifi_obytes)),
                        isUp: isUp
                    )
                } else if recomputeAddresses, family == AF_INET || family == AF_INET6 {
                    if let ip = NetworkAddress.string(from: addr) {
                        if family == AF_INET {
                            ipv4Map[name, default: []].append(ip)
                        } else if !ip.hasPrefix("fe80:") {
                            ipv6Map[name, default: []].append(ip)
                        }
                    }
                }
            }
        }
        if recomputeAddresses {
            cachedIPv4Map = ipv4Map
            cachedIPv6Map = ipv6Map
            lastAddressRecompute = now
        } else {
            ipv4Map = cachedIPv4Map
            ipv6Map = cachedIPv6Map
        }

        var interfaces: [NetworkInterfaceStat] = []
        var totalDown = 0.0
        var totalUp = 0.0
        var vpnActive = false

        for (name, c) in rawCounters.sorted(by: { $0.key < $1.key }) {
            let isVPN = name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
            let v4 = ipv4Map[name] ?? []
            let v6 = ipv6Map[name] ?? []
            if isVPN && c.isUp && (!v4.isEmpty || !v6.isEmpty) {
                vpnActive = true
            }

            let step = counterTracker.advance(name: name, rx: c.rx, tx: c.tx)
            let rxRate = dt.map { Double(step.rxDelta) / $0 } ?? 0
            let txRate = dt.map { Double(step.txDelta) / $0 } ?? 0

            // Avoid double counting VPN tunnel traffic on physical interface sum
            if !isVPN {
                totalDown += rxRate
                totalUp += txRate
            }

            interfaces.append(
                NetworkInterfaceStat(
                    id: name,
                    name: name,
                    isUp: c.isUp,
                    isVPN: isVPN,
                    ipv4Addresses: v4,
                    ipv6Addresses: v6,
                    rxBytesPerSec: rxRate,
                    txBytesPerSec: txRate,
                    totalRxBytes: step.totalRx,
                    totalTxBytes: step.totalTx
                )
            )
        }

        previousSampleDate = now
        result.downloadBytesPerSec = totalDown
        result.uploadBytesPerSec = totalUp
        result.interfaces = interfaces
        result.isVPNConnected = vpnActive
        stateLock.lock()
        result.isInternetReachable = internetReachable
        result.primaryInterface = primaryIfaceName
        result.publicIPAddress = publicIPEnabled ? cachedPublicIP : ""
        result.pingLatencyMs = cachedPingMs
        stateLock.unlock()
        // CoreWLAN calls go through a system daemon, so Wi-Fi details are cached.
        if now.timeIntervalSince(wifiFetched) >= (detailed ? 2 : 10) {
            wifiFetched = now
            cachedWiFi = WiFiInfo()
            if let wifi = CWWiFiClient.shared().interface(), wifi.powerOn() {
                cachedWiFi.interfaceName = wifi.interfaceName ?? ""
                // SSID needs Location access; RSSI and rate do not.
                cachedWiFi.ssid = wifi.ssid() ?? ""
                let rssi = wifi.rssiValue()
                if rssi != 0 {
                    cachedWiFi.rssi = rssi
                    cachedWiFi.rate = wifi.transmitRate()
                }
            }
        }
        result.wifiInterfaceName = cachedWiFi.interfaceName
        result.wifiSSID = cachedWiFi.ssid
        result.wifiRSSI = cachedWiFi.rssi
        result.wifiTransmitRateMbps = cachedWiFi.rate

        if !processNetBytes.isEmpty {
            result.topProcesses = processNetBytes.compactMap { pid, rate in
                guard rate > 1 else { return nil }
                let name = processName(pid) ?? ""
                return ProcessStat(pid: pid, name: name.isEmpty ? "pid \(pid)" : name, netBytesPerSec: rate)
            }.sorted(by: { $0.netBytesPerSec > $1.netBytesPerSec }).prefix(8).map { $0 }
        }

        if probes {
            triggerPingIfNeeded(host: pingHost, every: detailed ? 2 : 10)
            refreshPublicIPIfNeeded(force: false)
        }
        #endif
        return result
    }

    /// Remembers whether the current sampling mode allows probes.
    func noteProbes(_ on: Bool) {
        probesLock.lock()
        probesAllowed = on
        probesLock.unlock()
    }

    /// Remembers whether the user turned the public IP lookup on. Turning it off forgets the
    /// cached address; turning it on makes the next probing sample fetch without waiting.
    func noteFetchPublicIP(_ on: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if on && !publicIPEnabled {
            lastPublicIPFetch = .distantPast
            lastPublicIPSucceeded = false
        }
        if !on { cachedPublicIP = "" }
        publicIPEnabled = on
    }

    /// The sample to publish: without the lookup the public address is always empty. Reduced mode
    /// reuses the previous snapshot's network values, which could still hold an address fetched
    /// before the user turned the lookup off.
    static func applyingPublicIPSetting(to sample: NetworkSample, enabled: Bool) -> NetworkSample {
        guard !enabled, !sample.publicIPAddress.isEmpty else { return sample }
        var cleared = sample
        cleared.publicIPAddress = ""
        return cleared
    }

    /// A path change forces a public IP fetch only when the lookup is on and probes are allowed.
    func shouldRefreshPublicIPOnPathChange(satisfied: Bool) -> Bool {
        guard satisfied else { return false }
        stateLock.lock()
        let enabled = publicIPEnabled
        stateLock.unlock()
        guard enabled else { return false }
        probesLock.lock()
        defer { probesLock.unlock() }
        return probesAllowed
    }

    #if os(macOS)
    private func refreshPublicIPIfNeeded(force: Bool) {
        let now = Date()
        stateLock.lock()
        guard publicIPEnabled, !isFetchingPublicIP,
              NetworkThrottle.shouldFetchPublicIP(
                now: now,
                lastAttempt: lastPublicIPFetch,
                lastAttemptSucceeded: lastPublicIPSucceeded,
                force: force
              ) else {
            stateLock.unlock()
            return
        }
        isFetchingPublicIP = true
        lastPublicIPFetch = now
        stateLock.unlock()

        publicIPFetcher { [weak self] ip in
            self?.finishPublicIPFetch(ip: ip)
        }
    }

    /// The real lookup: one plain-text request to api.ipify.org.
    private static func fetchPublicIPFromService(completion: @escaping (String?) -> Void) {
        guard let url = URL(string: "https://api.ipify.org") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let ip = data
                .flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            completion(ip.flatMap { !$0.isEmpty && $0.count <= 64 ? $0 : nil })
        }.resume()
    }

    /// `ip` nil means the attempt failed: the old address stays and the retry waits 60 s.
    private func finishPublicIPFetch(ip: String?) {
        stateLock.lock()
        if let ip, publicIPEnabled { cachedPublicIP = ip }
        lastPublicIPSucceeded = ip != nil
        isFetchingPublicIP = false
        stateLock.unlock()
    }

    private func triggerPingIfNeeded(host: String, every interval: TimeInterval) {
        let now = Date()
        stateLock.lock()
        guard !isPinging, now.timeIntervalSince(lastPingTime) >= interval else {
            stateLock.unlock()
            return
        }
        isPinging = true
        lastPingTime = now
        stateLock.unlock()
        let target = host.isEmpty ? "1.1.1.1" : host

        probeQueue.async { [weak self] in
            let ms = Self.icmpPing(host: target)
            guard let self else { return }
            self.stateLock.lock()
            self.cachedPingMs = ms
            self.isPinging = false
            self.stateLock.unlock()
        }
    }

    /// First IPv4 address `host` resolves to (a literal address resolves to itself), or nil when
    /// the name has no IPv4 result, such as an IPv6-only host. ICMP here is IPv4 only.
    static func resolveIPv4(host: String) -> sockaddr_in? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if info.pointee.ai_family == AF_INET,
               let sa = info.pointee.ai_addr,
               Int(info.pointee.ai_addrlen) >= MemoryLayout<sockaddr_in>.size {
                return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            cursor = info.pointee.ai_next
        }
        return nil
    }

    /// Unprivileged ICMP echo using macOS SOCK_DGRAM + IPPROTO_ICMP.
    private static func icmpPing(host: String) -> Double? {
        guard var addr = resolveIPv4(host: host) else { return nil }
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard sock >= 0 else { return nil }
        defer { close(sock) }

        var packet: [UInt8] = [8, 0, 0, 0, 0x12, 0x34, 0x00, 0x01]
        let csum = icmpChecksum(packet)
        packet[2] = UInt8((csum >> 8) & 0xFF)
        packet[3] = UInt8(csum & 0xFF)

        let start = DispatchTime.now().uptimeNanoseconds
        let sent = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(sock, packet, packet.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent == packet.count else { return nil }

        var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, 800)
        guard ready > 0 else { return nil }

        var recvBuf = [UInt8](repeating: 0, count: 128)
        let recvd = recv(sock, &recvBuf, recvBuf.count, 0)
        guard recvd > 0 else { return nil }

        let end = DispatchTime.now().uptimeNanoseconds
        return Double(end - start) / 1_000_000.0
    }

    private static func icmpChecksum(_ data: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < data.count {
            sum += (UInt32(data[i]) << 8) | UInt32(data[i + 1])
            i += 2
        }
        if i < data.count {
            sum += UInt32(data[i]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }
    #endif
}
