import Foundation

/// A release version such as `2.1.0` or `v2.1.0-beta.1`. Numeric parts compare as numbers, missing
/// parts count as 0 (`2.0` equals `2.0.0`), and a pre-release is older than its release.
public struct AppVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
    public let numbers: [Int]
    /// Dot-separated pre-release identifiers after the first `-`; empty for a release.
    public let preRelease: [String]

    /// Nil when the text has no leading number. A leading `v`/`V`, whitespace and `+build` metadata are ignored.
    public init?(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = s.first, first == "v" || first == "V" { s.removeFirst() }
        if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
        let core: Substring
        var pre: [String] = []
        if let dash = s.firstIndex(of: "-") {
            core = s[..<dash]
            pre = s[s.index(after: dash)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            if pre.contains(where: \.isEmpty) { return nil }
        } else {
            core = Substring(s)
        }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(part)
        }
        guard !parts.isEmpty, numbers.count == parts.count else { return nil }
        self.numbers = numbers
        self.preRelease = pre
    }

    public var description: String {
        let base = numbers.map(String.init).joined(separator: ".")
        return preRelease.isEmpty ? base : base + "-" + preRelease.joined(separator: ".")
    }

    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        compare(lhs, rhs) == 0
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        compare(lhs, rhs) < 0
    }

    private static func compare(_ a: AppVersion, _ b: AppVersion) -> Int {
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0
            let y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        // A version without pre-release identifiers is newer than one with them.
        if a.preRelease.isEmpty || b.preRelease.isEmpty {
            if a.preRelease.isEmpty && b.preRelease.isEmpty { return 0 }
            return a.preRelease.isEmpty ? 1 : -1
        }
        for i in 0..<min(a.preRelease.count, b.preRelease.count) {
            let x = a.preRelease[i], y = b.preRelease[i]
            if x == y { continue }
            switch (Int(x), Int(y)) {
            case let (p?, q?): return p < q ? -1 : 1
            case (.some, nil): return -1   // numeric identifiers sort before text
            case (nil, .some): return 1
            default: return x < y ? -1 : 1
            }
        }
        if a.preRelease.count == b.preRelease.count { return 0 }
        return a.preRelease.count < b.preRelease.count ? -1 : 1
    }
}
