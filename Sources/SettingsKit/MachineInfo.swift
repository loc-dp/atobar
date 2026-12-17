import Foundation

/// The machine identity shown in views (Settings › About › This Mac). Views read `effective`, so a
/// renderer can set `override` to show demo values instead of the real Mac's.
public struct MachineInfo: Sendable, Equatable {
    public var modelName: String
    public var chipName: String
    public var macOSVersion: String

    public init(modelName: String, chipName: String, macOSVersion: String) {
        self.modelName = modelName
        self.chipName = chipName
        self.macOSVersion = macOSVersion
    }

    /// Reads this Mac. A value that cannot be read shows as "--".
    public static var current: MachineInfo {
        MachineInfo(
            modelName: sysctlString("hw.model") ?? "--",
            chipName: sysctlString("machdep.cpu.brand_string") ?? "--",
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }

    /// When set, `effective` returns it instead of the real machine. Set once at start-up, before
    /// any view is built.
    public static var override: MachineInfo?

    public static var effective: MachineInfo { override ?? current }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer)
        return value.isEmpty ? nil : value
    }
}
