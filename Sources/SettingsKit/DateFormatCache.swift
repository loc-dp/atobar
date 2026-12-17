import Foundation

/// Reuses `DateFormatter` objects, which are slow to create, across popover renders.
/// A formatter is keyed by its format, the current locale and the zone it formats in, so a
/// change of system locale or time zone picks a fresh formatter instead of a stale one.
public enum DateFormatCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var formatters: [String: DateFormatter] = [:]
    nonisolated(unsafe) private static var observing = false

    /// `date` formatted with a `dateFormat` pattern, in `timeZone` or the system zone when nil.
    public static func string(from date: Date, format: String, timeZone: TimeZone? = nil) -> String {
        render(date, key: "f|\(format)", timeZone: timeZone) { $0.dateFormat = format }
    }

    /// `date` in `locale`'s own order for a `template` such as "dM" (day first in Vietnamese).
    public static func string(from date: Date, template: String, timeZone: TimeZone? = nil, locale: Locale = .current) -> String {
        render(date, key: "p|\(template)", timeZone: timeZone, locale: locale) { $0.setLocalizedDateFormatFromTemplate(template) }
    }

    /// `date` in the locale's short time style (for example "14:05" or "2:05 PM").
    public static func shortTime(from date: Date, timeZone: TimeZone? = nil) -> String {
        render(date, key: "t|short", timeZone: timeZone) { $0.timeStyle = .short }
    }

    /// Number of cached formatters, for tests.
    static var cachedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return formatters.count
    }

    private static func render(
        _ date: Date, key: String, timeZone: TimeZone?, locale: Locale = .current, configure: (DateFormatter) -> Void
    ) -> String {
        let zone = timeZone ?? TimeZone.current
        let fullKey = "\(key)|\(locale.identifier)|\(zone.identifier)"
        lock.lock(); defer { lock.unlock() }
        startObservingLocked()
        let formatter: DateFormatter
        if let cached = formatters[fullKey] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = zone
            configure(formatter)
            formatters[fullKey] = formatter
        }
        return formatter.string(from: date)
    }

    /// Registers once, with the lock held. A change of locale settings such as 12/24-hour time
    /// may keep the locale identifier, so a change of locale or zone clears every formatter.
    private static func startObservingLocked() {
        guard !observing else { return }
        observing = true
        let center = NotificationCenter.default
        for name in [NSLocale.currentLocaleDidChangeNotification, Notification.Name.NSSystemTimeZoneDidChange] {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                lock.lock(); defer { lock.unlock() }
                formatters.removeAll()
            }
        }
    }
}
