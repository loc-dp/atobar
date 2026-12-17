import Foundation
#if os(macOS)
import IOKit
#endif

/// Data type and size the SMC reports for a key.
public struct SMCKeyInfo: Equatable, Sendable {
    public let dataType: String
    public let dataSize: Int

    public init(dataType: String, dataSize: Int) {
        self.dataType = dataType
        self.dataSize = dataSize
    }
}

/// What the SMC says about a key. "No such key" and "no answer" are kept apart, because a restore may skip
/// a key this Mac lacks but not one it could not ask about.
enum SMCKeyLookup: Equatable {
    case found(SMCKeyInfo)
    /// The SMC said that it has no such key.
    case missing
    /// The call failed or the SMC answered with anything else, so the key may well exist.
    case unanswered
}

/// Encoding and decoding of the SMC's numeric formats. Kept separate from the
/// IOKit connection so the conversions can be unit tested on any machine.
public enum SMCValueCodec {
    /// Decodes raw SMC bytes into a number. Returns nil for unsupported types.
    public static func decode(type: String, bytes: [UInt8]) -> Double? {
        switch type {
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let bits = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case "ui8 ":
            guard bytes.count >= 1 else { return nil }
            return Double(bytes[0])
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return Double(bigEndianUInt(bytes, count: 2))
        case "ui32":
            guard bytes.count >= 4 else { return nil }
            return Double(bigEndianUInt(bytes, count: 4))
        case "si8 ":
            guard bytes.count >= 1 else { return nil }
            return Double(Int8(bitPattern: bytes[0]))
        case "si16":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bigEndianUInt(bytes, count: 2))))
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(bigEndianUInt(bytes, count: 2)))) / 256.0
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            return Double(bigEndianUInt(bytes, count: 2)) / 4.0
        case "fp88":
            guard bytes.count >= 2 else { return nil }
            return Double(bigEndianUInt(bytes, count: 2)) / 256.0
        default:
            return nil
        }
    }

    /// Encodes a number into the byte layout of the given SMC type, or nil if unsupported.
    /// NaN and infinity are rejected by every type. Integer types clamp finite values to their range,
    /// while "flt " returns nil for values outside Float's finite range.
    public static func encode(type: String, size: Int, value: Double) -> [UInt8]? {
        guard value.isFinite else { return nil }
        var out: [UInt8]
        switch type {
        case "flt ":
            guard abs(value) <= Double(Float.greatestFiniteMagnitude) else { return nil }
            let bits = Float(value).bitPattern
            out = [UInt8(bits & 0xFF), UInt8((bits >> 8) & 0xFF), UInt8((bits >> 16) & 0xFF), UInt8((bits >> 24) & 0xFF)]
        case "ui8 ":
            out = [UInt8(clamping: roundedInt(value))]
        case "ui16":
            let v = UInt16(clamping: roundedInt(value))
            out = [UInt8(v >> 8), UInt8(v & 0xFF)]
        case "ui32":
            let v = UInt32(clamping: roundedInt(value))
            out = [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        case "fpe2":
            let v = UInt16(clamping: roundedInt(value * 4.0))
            out = [UInt8(v >> 8), UInt8(v & 0xFF)]
        default:
            return nil
        }
        guard out.count == size else { return nil }
        return out
    }

    /// Rounds to an Int without trapping on values outside Int's range (including infinity from overflow).
    private static func roundedInt(_ value: Double) -> Int {
        let rounded = value.rounded()
        if rounded >= Double(Int.max) { return Int.max }
        if rounded <= Double(Int.min) { return Int.min }
        return Int(rounded)
    }

    public static func fourCC(_ s: String) -> UInt32 {
        var res: UInt32 = 0
        for byte in s.utf8.prefix(4) {
            res = (res << 8) | UInt32(byte)
        }
        return res
    }

    public static func string(fromFourCC code: UInt32) -> String {
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((code >> UInt32($0)) & 0xFF))) }
        return String(chars)
    }

    private static func bigEndianUInt(_ bytes: [UInt8], count: Int) -> UInt64 {
        bytes.prefix(count).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}

/// Low-level connection to the AppleSMC driver. Reading works as a normal user;
/// writing (fan control, battery control) requires root.
public final class SMCConnection: SMCKeyAccess {
    #if os(macOS)
    private var connection: io_connect_t = 0
    #endif

    public init?() {
        #if os(macOS)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS, connection != 0 else {
            return nil
        }
        #else
        return nil
        #endif
    }

    deinit {
        #if os(macOS)
        if connection != 0 {
            IOServiceClose(connection)
        }
        #endif
    }

    /// Number of keys the SMC exposes.
    public func keyCount() -> Int {
        guard let value = readValue("#KEY") else { return 0 }
        return Int(value)
    }

    /// Name of the key at the given index, used to enumerate all keys.
    public func key(at index: Int) -> String? {
        #if os(macOS)
        var input = SMCParamStruct()
        input.data8 = SMCSelector.getKeyFromIndex
        input.data32 = UInt32(index)
        var output = SMCParamStruct()
        guard call(&input, &output), output.result == 0 else { return nil }
        return SMCValueCodec.string(fromFourCC: output.key)
        #else
        return nil
        #endif
    }

    /// Nil when the key does not exist or the SMC did not answer.
    public func keyInfo(_ key: String) -> SMCKeyInfo? {
        guard case .found(let info) = lookUp(key) else { return nil }
        return info
    }

    func lookUp(_ key: String) -> SMCKeyLookup {
        #if os(macOS)
        var input = SMCParamStruct()
        input.key = SMCValueCodec.fourCC(key)
        input.data8 = SMCSelector.getKeyInfo
        var output = SMCParamStruct()
        guard call(&input, &output) else { return .unanswered }
        return Self.lookup(result: output.result, keyInfo: output.keyInfo)
        #else
        return .unanswered
        #endif
    }

    public func readBytes(_ key: String) -> (info: SMCKeyInfo, bytes: [UInt8])? {
        guard let info = keyInfo(key) else { return nil }
        return readBytes(key, info: info)
    }

    /// Reads a key whose info is already known, skipping the extra info lookup.
    public func readBytes(_ key: String, info: SMCKeyInfo) -> (info: SMCKeyInfo, bytes: [UInt8])? {
        #if os(macOS)
        guard info.dataSize > 0, info.dataSize <= 32 else { return nil }
        var input = SMCParamStruct()
        input.key = SMCValueCodec.fourCC(key)
        input.keyInfo.dataSize = UInt32(info.dataSize)
        input.data8 = SMCSelector.readKey
        var output = SMCParamStruct()
        guard call(&input, &output), output.result == 0 else { return nil }
        let raw = withUnsafeBytes(of: output.bytes) { Array($0.prefix(info.dataSize)) }
        return (info, raw)
        #else
        return nil
        #endif
    }

    public func readValue(_ key: String) -> Double? {
        guard let res = readBytes(key) else { return nil }
        return SMCValueCodec.decode(type: res.info.dataType, bytes: res.bytes)
    }

    public func readValue(_ key: String, info: SMCKeyInfo) -> Double? {
        guard let res = readBytes(key, info: info) else { return nil }
        return SMCValueCodec.decode(type: res.info.dataType, bytes: res.bytes)
    }

    /// Writes a number to a key, encoded according to the key's own type. Requires root.
    @discardableResult
    public func writeValue(_ key: String, _ value: Double) -> Bool {
        guard let info = keyInfo(key),
              let encoded = SMCValueCodec.encode(type: info.dataType, size: info.dataSize, value: value) else {
            return false
        }
        return write(key, info: info, bytes: encoded)
    }

    /// Writes bytes to a key as they are. Refuses a length that differs from the key's own size, because
    /// the SMC would otherwise take a short or long write for a different value. Requires root.
    func writeRaw(_ key: String, _ bytes: [UInt8]) -> Bool {
        guard let info = keyInfo(key), info.dataSize == bytes.count else { return false }
        return write(key, info: info, bytes: bytes)
    }

    /// Bytes of a key without its type, for keys that are flags rather than numbers.
    func rawBytes(_ key: String) -> [UInt8]? {
        readBytes(key)?.bytes
    }

    private func write(_ key: String, info: SMCKeyInfo, bytes: [UInt8]) -> Bool {
        #if os(macOS)
        guard bytes.count == info.dataSize, bytes.count <= 32 else { return false }
        var input = SMCParamStruct()
        input.key = SMCValueCodec.fourCC(key)
        input.keyInfo.dataSize = UInt32(info.dataSize)
        input.data8 = SMCSelector.writeKey
        withUnsafeMutableBytes(of: &input.bytes) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        var output = SMCParamStruct()
        return call(&input, &output) && output.result == 0
        #else
        return false
        #endif
    }

    #if os(macOS)
    /// The SMC's result code for a key it does not have.
    private static let keyNotFound: UInt8 = 0x84

    static func lookup(result: UInt8, keyInfo: SMCKeyDataKeyInfo) -> SMCKeyLookup {
        switch result {
        case 0 where keyInfo.dataSize > 0:
            return .found(SMCKeyInfo(
                dataType: SMCValueCodec.string(fromFourCC: keyInfo.dataType),
                dataSize: Int(keyInfo.dataSize)
            ))
        case keyNotFound:
            return .missing
        default:
            return .unanswered
        }
    }

    private enum SMCSelector {
        static let readKey: UInt8 = 5
        static let writeKey: UInt8 = 6
        static let getKeyFromIndex: UInt8 = 8
        static let getKeyInfo: UInt8 = 9
    }

    private func call(_ input: inout SMCParamStruct, _ output: inout SMCParamStruct) -> Bool {
        guard connection != 0 else { return false }
        var outSize = MemoryLayout<SMCParamStruct>.size
        let kr = IOConnectCallStructMethod(
            connection,
            2, // kSMCHandleYPCEvent
            &input,
            MemoryLayout<SMCParamStruct>.size,
            &output,
            &outSize
        )
        return kr == KERN_SUCCESS
    }
    #endif
}

#if os(macOS)
// Mirrors the kernel's SMCParamStruct (80 bytes). Swift packs a nested struct's
// following field right after its size rather than its stride, so the key info
// block carries explicit padding to keep every later field at the C offset.
struct SMCKeyDataVers {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

struct SMCKeyDataPLimit {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}

struct SMCKeyDataKeyInfo {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
    var padding: (UInt8, UInt8, UInt8) = (0, 0, 0)
}

struct SMCParamStruct {
    var key: UInt32 = 0
    var vers = SMCKeyDataVers()
    var pLimitData = SMCKeyDataPLimit()
    var keyInfo = SMCKeyDataKeyInfo()
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}
#endif
