import Foundation

/// The "now" that clocks, calendars and history charts show. A renderer sets `override` to draw a
/// fixed time instead of the wall clock; the app never sets it.
public enum AppClock {
    /// When set, `now` returns it. Set once at start-up, before any view is built.
    public static var override: Date?

    public static var now: Date { override ?? Date() }
}
