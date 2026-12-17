import Foundation

/// Collects whether decoding had to replace or drop something in a settings file.
/// Pass one through `JSONDecoder.userInfo[.settingsDecodeReport]`; a missing key is not a repair.
public final class SettingsDecodeReport {
    public internal(set) var repaired = false

    public init() {}
}

extension CodingUserInfoKey {
    public static let settingsDecodeReport = CodingUserInfoKey(rawValue: "atobar.settingsDecodeReport")!
}

extension Decoder {
    var settingsDecodeReport: SettingsDecodeReport? {
        userInfo[.settingsDecodeReport] as? SettingsDecodeReport
    }
}

/// Consumes one array element of any shape so a failed element can be stepped over.
private struct SkippedElement: Decodable {
    init(from decoder: Decoder) throws {}
}

extension KeyedDecodingContainer {
    /// Absent key: `fallback`, silently. Present but undecodable: `fallback`, and the report is marked.
    func lenient<T: Decodable>(_ key: Key, default fallback: T, report: SettingsDecodeReport?) -> T {
        guard contains(key) else { return fallback }
        do {
            return try decode(T.self, forKey: key)
        } catch {
            report?.repaired = true
            return fallback
        }
    }

    /// Absent or null key: nil, silently. Present but undecodable: nil, and the report is marked.
    func lenientOptional<T: Decodable>(_ key: Key, report: SettingsDecodeReport?) -> T? {
        guard contains(key) else { return nil }
        do {
            if try decodeNil(forKey: key) { return nil }
            return try decode(T.self, forKey: key)
        } catch {
            report?.repaired = true
            return nil
        }
    }

    /// Absent key: `fallback`, silently. Each element decodes on its own; one that throws is dropped
    /// and marks the report. Present but not an array: `fallback`, and the report is marked.
    func lossyArray<T: Decodable>(_ key: Key, default fallback: [T], report: SettingsDecodeReport?) -> [T] {
        guard contains(key) else { return fallback }
        guard var elements = try? nestedUnkeyedContainer(forKey: key) else {
            report?.repaired = true
            return fallback
        }
        var result: [T] = []
        while !elements.isAtEnd {
            if let element = try? elements.decode(T.self) {
                result.append(element)
            } else {
                report?.repaired = true
                // A failed decode leaves the index in place; step over the bad element.
                if (try? elements.decode(SkippedElement.self)) == nil { break }
            }
        }
        return result
    }
}
