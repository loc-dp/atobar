import Foundation
#if os(macOS)
import IOKit
#endif

/// Reads the system-wide "never sleep" setting. Needs no root, so the app can look before it asks the
/// helper for a change, and the helper uses the same reader.
public enum SystemSleepSetting {
    /// The name of the setting, for reading and for writing.
    package static let key = "SleepDisabled"

    /// True when the Mac is set to never sleep. Nil only when IOPMrootDomain cannot be read.
    public static func isDisabled() -> Bool? {
        isDisabled(in: rootDomainProperties())
    }

    /// macOS may leave the key out until it is first set, so a missing key means that sleep is allowed.
    static func isDisabled(in properties: [String: Any]?) -> Bool? {
        guard let properties else { return nil }
        return properties[key] as? Bool ?? false
    }

    /// The whole entry, because reading the one key cannot tell a failed read from a missing key.
    private static func rootDomainProperties() -> [String: Any]? {
        #if os(macOS)
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS else {
            return nil
        }
        return properties?.takeRetainedValue() as? [String: Any]
        #else
        return nil
        #endif
    }
}
