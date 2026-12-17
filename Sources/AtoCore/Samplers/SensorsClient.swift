import Foundation
import SMCKit

/// Reads temperatures, power and fan speeds straight from the SMC as the
/// current user. No privileged helper is needed for reading.
public final class SensorsClient {
    private struct TemperatureGroup {
        let id: String
        let label: String
        let feedsHottest: Bool
        let matches: (String) -> Bool
    }

    private struct PowerKey {
        let key: String
        let label: String
        let kind: SensorKind
        let isSimple: Bool
    }

    private static let validTemperatureRange = 5.0...130.0

    private static func hasPrefix(_ prefix: String, thenDigit: Bool = false) -> (String) -> Bool {
        { key in
            guard key.hasPrefix(prefix) else { return false }
            guard thenDigit else { return true }
            let rest = key.dropFirst(prefix.count)
            return rest.first?.isNumber ?? false
        }
    }

    // Apple Silicon: Tp* performance cores, Te* efficiency cores, Tg* GPU.
    // Intel: TC<digit>* CPU, TG<digit>* GPU.
    private static let groups: [TemperatureGroup] = [
        TemperatureGroup(id: "cpu.p", label: "CPU Performance Cores", feedsHottest: true, matches: hasPrefix("Tp")),
        TemperatureGroup(id: "cpu.e", label: "CPU Efficiency Cores", feedsHottest: true, matches: hasPrefix("Te")),
        TemperatureGroup(id: "cpu", label: "CPU", feedsHottest: true, matches: hasPrefix("TC", thenDigit: true)),
        TemperatureGroup(id: "gpu", label: "GPU", feedsHottest: true, matches: { hasPrefix("Tg")($0) || hasPrefix("TG", thenDigit: true)($0) }),
        TemperatureGroup(id: "ssd", label: "SSD", feedsHottest: false, matches: hasPrefix("TH", thenDigit: true)),
        TemperatureGroup(id: "battery", label: "Battery", feedsHottest: false, matches: { $0.hasPrefix("TB") && $0.hasSuffix("T") }),
        TemperatureGroup(id: "palm", label: "Palm Rest", feedsHottest: false, matches: { $0 == "Ts0P" || $0 == "Ts1P" }),
        TemperatureGroup(id: "wifi", label: "Wi-Fi", feedsHottest: false, matches: { $0 == "TW0P" }),
        TemperatureGroup(id: "ambient", label: "Ambient", feedsHottest: false, matches: { $0 == "TA0P" || $0 == "TAOL" })
    ]

    private static let powerKeys: [PowerKey] = [
        PowerKey(key: "PSTR", label: "System Total Power", kind: .power, isSimple: true),
        PowerKey(key: "PDTR", label: "DC In Power", kind: .power, isSimple: true),
        PowerKey(key: "PPBR", label: "Battery Power", kind: .power, isSimple: false),
        PowerKey(key: "PCPC", label: "CPU Package Power", kind: .power, isSimple: true),
        PowerKey(key: "PC0R", label: "CPU Rail Power", kind: .power, isSimple: false),
        PowerKey(key: "VD0R", label: "DC In Voltage", kind: .voltage, isSimple: false),
        PowerKey(key: "ID0R", label: "DC In Current", kind: .amperage, isSimple: false)
    ]

    private let smc: SMCConnection?
    private let fanControl: SMCFanControl?
    private var temperatureKeys: [(key: String, info: SMCKeyInfo)] = []
    private var availablePowerKeys: [(spec: PowerKey, info: SMCKeyInfo)] = []
    private var didDiscover = false

    /// The keys a reduced read touches: at most two per temperature group.
    private var reducedKeys: [(key: String, info: SMCKeyInfo)] = []
    private var representatives: [String: [String]] = [:]
    /// Per group: full-read average minus the average of its representatives at the last sweep.
    /// Added to a reduced average so the skew of two keys does not show as a steady error.
    private var averageOffsets: [String: Double] = [:]
    private var lastFullRead: Date = .distantPast

    /// Results are reused instead of being re-read on every tick: 2 s while the Sensors or Power
    /// popover is open, 4 s for the menu bar alone. Temperatures change slowly. The popover read
    /// touches every temperature key (a couple of hundred, ~25 ms); the menu bar read touches two
    /// per group (~3 ms), plus one full sweep every `fullSweepInterval` and whenever a reduced
    /// read comes back incomplete.
    private static func refreshInterval(detailed: Bool) -> TimeInterval { detailed ? 2 : 4 }
    /// A reduced read keeps two keys per group; one full sweep this often re-picks them, so the
    /// hottest value follows whichever sensor is hottest under the current load.
    static let fullSweepInterval: TimeInterval = 30
    private var lastSample: (sensors: [SensorReading], fans: [FanReading])?
    private var lastSampleDate: Date = .distantPast
    /// A reduced sample has no per-key readings, so it cannot serve a detailed request.
    private var lastSampleWasDetailed = false

    /// Temperature keys found at discovery; 0 before the first sample.
    public private(set) var temperatureSensorCount = 0

    public init() {
        let connection = SMCConnection()
        self.smc = connection
        self.fanControl = connection.map { SMCFanControl(smc: $0) }
    }

    /// `detailed` (Sensors or Power popover open) reads every temperature key and lists each one;
    /// otherwise a few keys per group are read, which still gives every group average, the hottest
    /// CPU/GPU value, the power keys and the fans.
    public func sample(detailed: Bool = false) -> (sensors: [SensorReading], fans: [FanReading]) {
        let now = Date()
        if let lastSample, lastSampleWasDetailed || !detailed,
           now.timeIntervalSince(lastSampleDate) < Self.refreshInterval(detailed: detailed) {
            return lastSample
        }
        let fresh = readAll(detailed: detailed)
        lastSample = fresh
        lastSampleDate = now
        lastSampleWasDetailed = detailed
        return fresh
    }

    func readAll(detailed: Bool) -> (sensors: [SensorReading], fans: [FanReading]) {
        guard let smc else { return ([], []) }
        if !didDiscover {
            discover(smc)
        }

        let now = Date()
        var sweep = detailed || now.timeIntervalSince(lastFullRead) >= Self.fullSweepInterval
        func readTemperatures(_ keys: [(key: String, info: SMCKeyInfo)]) -> [(key: String, value: Double)] {
            keys.compactMap { entry in
                guard let value = smc.readValue(entry.key, info: entry.info),
                      Self.validTemperatureRange.contains(value) else { return nil }
                return (entry.key, value)
            }
        }
        var raw = readTemperatures(sweep ? temperatureKeys : reducedKeys)
        // A chosen key that did not read would skew its group's average and could hide the
        // hottest value for this tick: read everything instead (rare, and exact).
        if !sweep, !Self.reducedReadIsComplete(raw, representatives: representatives) {
            sweep = true
            raw = readTemperatures(temperatureKeys)
        }
        if sweep {
            lastFullRead = now
            updateRepresentatives(from: raw)
        }

        var readings = Self.groupReadings(from: raw, offsets: sweep ? [:] : averageOffsets)
        if detailed {
            for entry in raw {
                let groupLabel = Self.groups.first(where: { $0.matches(entry.key) })?.label ?? "Sensor"
                readings.append(SensorReading(id: entry.key, label: "\(groupLabel) · \(entry.key)", kind: .temperature, value: entry.value, isSimple: false))
            }
        }

        for (power, info) in availablePowerKeys {
            if let value = smc.readValue(power.key, info: info), Self.keepsPowerValue(value, forKey: power.key) {
                readings.append(SensorReading(id: power.key, label: power.label, kind: power.kind, value: value, isSimple: power.isSimple))
            }
        }

        let fans = (fanControl?.fans() ?? []).map { fan in
            FanReading(
                id: fan.index,
                label: "Fan \(fan.index + 1)",
                currentRPM: fan.currentRPM,
                minRPM: fan.minRPM,
                maxRPM: fan.maxRPM,
                isManual: fan.isManual
            )
        }
        return (readings, fans)
    }

    /// A power key reads 0 or less when its sensor is idle or absent, so those values are dropped. Two keys
    /// carry meaning there: `PDTR` is 0 while the adapter is cut, and `PPBR` is negative while the battery
    /// discharges. Those keep any finite value.
    static func keepsPowerValue(_ value: Double, forKey key: String) -> Bool {
        key == "PDTR" || key == "PPBR" ? value.isFinite : value > 0
    }

    /// One reading per group present (the average of its keys plus the group's offset, if any),
    /// then the hottest CPU/GPU key.
    static func groupReadings(from raw: [(key: String, value: Double)], offsets: [String: Double] = [:]) -> [SensorReading] {
        var readings: [SensorReading] = []
        var hottest: Double?
        for group in groups {
            let values = raw.filter { group.matches($0.key) }.map(\.value)
            guard !values.isEmpty else { continue }
            let average = values.reduce(0, +) / Double(values.count) + (offsets[group.id] ?? 0)
            readings.append(SensorReading(id: "group.\(group.id)", label: group.label, kind: .temperature, value: average))
            if group.feedsHottest, let maxValue = values.max() {
                hottest = max(hottest ?? maxValue, maxValue)
            }
        }
        if let hottest {
            readings.append(SensorReading(id: SensorsSample.hottestSensorID, label: "Hottest CPU/GPU Sensor", kind: .temperature, value: hottest))
        }
        return readings
    }

    /// Per group, the hottest key (it keeps the group maximum, which feeds the hottest value) and
    /// the key that brings the pair's mean closest to the group average. One key for a group of one.
    static func representativeKeys(from raw: [(key: String, value: Double)]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for group in groups {
            let members = raw.filter { group.matches($0.key) }
            guard let hot = members.max(by: { $0.value < $1.value }) else { continue }
            let mean = members.map(\.value).reduce(0, +) / Double(members.count)
            let wanted = 2 * mean - hot.value
            let partner = members
                .filter { $0.key != hot.key }
                .min { abs($0.value - wanted) < abs($1.value - wanted) }
            out[group.id] = [hot.key] + (partner.map { [$0.key] } ?? [])
        }
        return out
    }

    /// True when every chosen key of every group is among the valid readings in `raw`.
    static func reducedReadIsComplete(
        _ raw: [(key: String, value: Double)], representatives: [String: [String]]
    ) -> Bool {
        let read = Set(raw.map(\.key))
        return representatives.values.allSatisfy { keys in keys.allSatisfy(read.contains) }
    }

    /// Re-picks the reduced key set from a full read. A group with no valid key in it is left out,
    /// as the full read leaves it out, until a later full read finds one.
    private func updateRepresentatives(from raw: [(key: String, value: Double)]) {
        let picked = Self.representativeKeys(from: raw)
        representatives = picked
        averageOffsets = [:]
        for group in Self.groups {
            guard let keys = picked[group.id] else { continue }
            let all = raw.filter { group.matches($0.key) }.map(\.value)
            let reps = raw.filter { keys.contains($0.key) }.map(\.value)
            averageOffsets[group.id] = all.reduce(0, +) / Double(all.count) - reps.reduce(0, +) / Double(reps.count)
        }
        let wanted = Set(representatives.values.joined())
        reducedKeys = temperatureKeys.filter { wanted.contains($0.key) }
    }

    /// Enumerates the SMC once to find which temperature and power keys this Mac has.
    private func discover(_ smc: SMCConnection) {
        didDiscover = true
        var temps: [(key: String, info: SMCKeyInfo)] = []
        var values: [(key: String, value: Double)] = []
        for index in 0..<smc.keyCount() {
            guard let key = smc.key(at: index), key.hasPrefix("T"),
                  let info = smc.keyInfo(key), info.dataType == "flt " || info.dataType == "sp78",
                  let value = smc.readValue(key, info: info), Self.validTemperatureRange.contains(value) else {
                continue
            }
            temps.append((key, info))
            values.append((key, value))
        }
        temperatureKeys = temps.sorted { $0.key < $1.key }
        temperatureSensorCount = temperatureKeys.count
        availablePowerKeys = Self.powerKeys.compactMap { spec in smc.keyInfo(spec.key).map { (spec, $0) } }
        updateRepresentatives(from: values)
        lastFullRead = Date()
    }
}
