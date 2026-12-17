import Foundation
#if os(macOS)
import IOKit

/// Reads one property of a registry entry. Cheaper than `IORegistryEntryCreateCFProperties`,
/// which copies and bridges the entry's whole property dictionary.
func ioRegistryProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}
#endif
