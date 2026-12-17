import Foundation
import SettingsKit

/// `atobar://` control links. Any web page can open one, so the parser accepts only the exact forms below
/// and everything else, however close, is no request at all.
///
///     atobar://limit/80        atobar://topup[/stop]        atobar://discharge[/stop]
///     atobar://calibrate[/stop]   atobar://sailing/on|off   atobar://magsafe/system|off|green|amber|automatic
///
/// The host is matched without regard to case, as hosts are; the words after it are lowercase only.
public enum BatteryLink {
    public static let scheme = "atobar"

    /// What to do with a link that parsed, given what is true now.
    public enum Admission: Equatable, Sendable {
        /// Do nothing, and say nothing.
        case ignore
        /// The battery has not been checked yet: keep the link and look again.
        case wait
        /// Control is not on, so nothing starts or changes.
        case controlOff
        case run
    }

    public static func request(for url: URL) -> BatteryRequest? {
        guard !url.isFileURL, hostIsPlainASCII(url.absoluteString),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme,
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil,
              let host = parts.host?.lowercased()
        else { return nil }

        // "/80" and "/80/" both give ["80"]; an empty piece anywhere else ("//") is not a link.
        var words = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if words.first == "" { words.removeFirst() }
        if words.last == "" { words.removeLast() }
        guard !words.contains("") else { return nil }

        switch (host, words) {
        case ("limit", let rest) where rest.count == 1:
            return limit(rest[0])
        case ("topup", []): return .topUp
        case ("topup", ["stop"]): return .stopTopUp
        case ("discharge", []): return .discharge
        case ("discharge", ["stop"]): return .stopDischarge
        case ("calibrate", []): return .calibrate
        case ("calibrate", ["stop"]): return .stopCalibration
        case ("sailing", ["on"]): return .sailing(true)
        case ("sailing", ["off"]): return .sailing(false)
        case ("magsafe", let rest) where rest.count == 1:
            return BatteryLEDMode(rawValue: rest[0]).map(BatteryRequest.light)
        default: return nil
        }
    }

    /// `URLComponents` decodes and normalises a host, so `%6Cimit` and a fullwidth `ｌimit` would read as `limit`.
    /// A link is what was typed: the host must be plain ASCII letters, as written.
    private static func hostIsPlainASCII(_ text: String) -> Bool {
        guard let separator = text.range(of: "://") else { return false }
        let host = text[separator.upperBound...].prefix { !"/?#".contains($0) }
        return !host.isEmpty && host.utf8.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
    }

    /// Plain digits with no sign or leading zero, inside the range the limit setting accepts.
    private static func limit(_ word: String) -> BatteryRequest? {
        guard word.utf8.count <= 3, word.utf8.allSatisfy({ (48...57).contains($0) }),
              let percent = Int(word), String(percent) == word,
              BatteryPreferences.limitRange.contains(percent)
        else { return nil }
        return .setLimit(percent)
    }

    /// Discharging and calibrating use up charge and take hours, so a link never starts them unasked.
    public static func needsConfirmation(_ request: BatteryRequest) -> Bool {
        switch request {
        case .discharge, .calibrate: return true
        default: return false
        }
    }

    /// Links are off unless the user turned them on, and they never turn battery control on: without control
    /// a link only says so. Before the first battery check the answer is not known yet.
    public static func admission(
        controlLinks: Bool, availability: BatteryControlState.Availability, controlEnabled: Bool
    ) -> Admission {
        guard controlLinks else { return .ignore }
        switch availability {
        case .checking: return .wait
        case .unsupported: return .ignore
        case .off: return .controlOff
        case .on: return controlEnabled ? .run : .controlOff
        }
    }
}
