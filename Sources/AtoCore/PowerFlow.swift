import Foundation

/// The readings behind the Power Flow card: what the adapter delivers, what the Mac uses, which way the battery
/// moves, and the rails that make up the use. Every number is a reading; a missing sensor is nil, never an estimate.
public struct PowerFlow: Equatable, Sendable {
    public struct Rail: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case gpu, cpu, neuralEngine, memory
        }

        public var kind: Kind
        public var watts: Double

        public init(kind: Kind, watts: Double) {
            self.kind = kind
            self.watts = watts
        }
    }

    /// `PDTR`. 0 while AtoBar holds the adapter cut; nil when the key does not exist.
    public var adapterWatts: Double?
    /// `PSTR`: what the whole system draws.
    public var systemWatts: Double?
    /// Positive into the battery, negative out of it; nil when the key or the direction is unknown.
    public var batteryWatts: Double?
    public var isAdapterPaused: Bool
    /// GPU, CPU, Neural Engine and memory, in that order, each only once its channel has read above 0.
    public var rails: [Rail]

    public init(
        adapterWatts: Double? = nil, systemWatts: Double? = nil, batteryWatts: Double? = nil,
        isAdapterPaused: Bool = false, rails: [Rail] = []
    ) {
        self.adapterWatts = adapterWatts
        self.systemWatts = systemWatts
        self.batteryWatts = batteryWatts
        self.isAdapterPaused = isAdapterPaused
        self.rails = rails
    }

    /// Below this many watts the registry's sign says nothing.
    private static let noDirection = 0.05
    /// Above this many watts `PPBR` shows a battery that moves.
    private static let movingBattery = 0.1

    /// nil when this Mac has none of `PDTR`, `PSTR` and `PPBR`.
    ///
    /// `PPBR` gives the size of the battery's power and the registry gives the direction: `PPBR` alone may not
    /// carry a sign. Without a direction the battery has no number.
    public static func make(battery: BatterySample, sensors: SensorsSample, gpuWatts: Double?, energy: EnergyRails) -> PowerFlow? {
        let adapter = sensors.reading(id: "PDTR")?.value
        let system = sensors.reading(id: "PSTR")?.value
        let batteryKey = sensors.reading(id: "PPBR")?.value
        guard adapter != nil || system != nil || batteryKey != nil else { return nil }

        var signed: Double?
        if let direction = battery.batteryWatts {
            let magnitude = abs(batteryKey ?? direction)
            if abs(direction) < noDirection, magnitude > movingBattery {
                // The registry rests while the key moves: its sign is rounding noise, so the direction is unknown.
                signed = nil
            } else {
                // 0 stays +0.0: an idle battery must not read -0.0.
                signed = magnitude == 0 ? 0 : (direction >= 0 ? magnitude : -magnitude)
            }
        }

        let rails: [Rail] = [
            gpuWatts.map { Rail(kind: .gpu, watts: $0) },
            energy.cpu.map { Rail(kind: .cpu, watts: $0) },
            energy.neuralEngine.map { Rail(kind: .neuralEngine, watts: $0) },
            energy.memory.map { Rail(kind: .memory, watts: $0) }
        ].compactMap { $0 }

        return PowerFlow(
            adapterWatts: adapter, systemWatts: system, batteryWatts: signed,
            isAdapterPaused: battery.adapterPausedByAtoBar, rails: rails
        )
    }
}
