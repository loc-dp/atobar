import Combine
import Foundation
import SettingsKit
#if os(macOS)
import EventKit
#endif

public struct CalendarEventItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let startDate: Date
    public let endDate: Date
    public let isAllDay: Bool
    public let calendarName: String

    public init(id: String, title: String, startDate: Date, endDate: Date, isAllDay: Bool, calendarName: String) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.isAllDay = isAllDay
        self.calendarName = calendarName
    }
}

public struct WorldClockReading: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let cityName: String
    public let formattedTime: String
    public let offsetLabel: String
    public let astronomy: AstronomyInfo?
    public let timeZoneIdentifier: String
    /// Sunrise and sunset in the city's zone, in the same 12/24-hour format as `formattedTime`;
    /// nil when the city has no coordinate or no sunrise/sunset that day.
    public let sunriseText: String?
    public let sunsetText: String?

    public init(id: UUID, cityName: String, formattedTime: String, offsetLabel: String, astronomy: AstronomyInfo?,
                timeZoneIdentifier: String, sunriseText: String? = nil, sunsetText: String? = nil) {
        self.id = id
        self.cityName = cityName
        self.formattedTime = formattedTime
        self.offsetLabel = offsetLabel
        self.astronomy = astronomy
        self.timeZoneIdentifier = timeZoneIdentifier
        self.sunriseText = sunriseText
        self.sunsetText = sunsetText
    }
}

@MainActor
public final class TimeCalendarService: ObservableObject {
    @Published public private(set) var events: [CalendarEventItem] = []
    @Published public private(set) var calendarAuthorized: Bool = false
    /// Set by `loadDemo`: the fixed events stay, and the real calendar is never read or asked for.
    private var isDemo = false

    #if os(macOS)
    private let eventStore = EKEventStore()
    #endif

    public init() {
        #if os(macOS)
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(macOS 14.0, *) {
            calendarAuthorized = (status == .fullAccess)
        } else {
            calendarAuthorized = (status == .authorized)
        }
        #endif
    }

    public func requestCalendarAccess(lookaheadDays: Int) {
        #if os(macOS)
        guard !isDemo else { return }
        if #available(macOS 14.0, *) {
            eventStore.requestFullAccessToEvents { [weak self] granted, _ in
                Task { @MainActor [weak self] in
                    self?.calendarAuthorized = granted
                    if granted { self?.refreshEvents(lookaheadDays: lookaheadDays) }
                }
            }
        } else {
            eventStore.requestAccess(to: .event) { [weak self] granted, _ in
                Task { @MainActor [weak self] in
                    self?.calendarAuthorized = granted
                    if granted { self?.refreshEvents(lookaheadDays: lookaheadDays) }
                }
            }
        }
        #endif
    }

    /// Preview and marketing renders only.
    /// Shows fixed events instead of reading the calendar. It never asks for calendar access, and
    /// later refreshes keep these events.
    public func loadDemo(events: [CalendarEventItem], authorized: Bool) {
        isDemo = true
        self.events = events
        calendarAuthorized = authorized
    }

    public func refreshEvents(lookaheadDays: Int) {
        #if os(macOS)
        guard calendarAuthorized, !isDemo else { return }
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: max(1, lookaheadDays), to: start) ?? start.addingTimeInterval(86400 * 7)
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        let items = eventStore.events(matching: predicate).map { ev in
            CalendarEventItem(
                id: Self.eventRowID(eventIdentifier: ev.eventIdentifier, startDate: ev.startDate),
                title: ev.title ?? "(No Title)",
                startDate: ev.startDate,
                endDate: ev.endDate,
                isAllDay: ev.isAllDay,
                calendarName: ev.calendar?.title ?? ""
            )
        }
        events = Self.earliest(items)
        #endif
    }

    /// A row ID unique per occurrence: every occurrence of a recurring event shares one
    /// `eventIdentifier`, so the start time is part of the ID.
    nonisolated static func eventRowID(eventIdentifier: String?, startDate: Date) -> String {
        "\(eventIdentifier ?? UUID().uuidString)@\(startDate.timeIntervalSince1970)"
    }

    /// The `limit` events that start first. EventKit does not return them in date order, so
    /// cutting the list before sorting would drop early events. Ties break on title, then ID,
    /// so the cut is the same on every refresh.
    nonisolated static func earliest(_ items: [CalendarEventItem], limit: Int = 20) -> [CalendarEventItem] {
        let ordered = items.sorted {
            if $0.startDate != $1.startDate { return $0.startDate < $1.startDate }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.id < $1.id
        }
        return Array(ordered.prefix(limit))
    }

    public nonisolated static func worldClocks(cities: [WorldClockCity], timeFormat: TimeFormatPreference, now: Date = AppClock.now) -> [WorldClockReading] {
        let localOffset = TimeZone.current.secondsFromGMT(for: now)
        let format = (timeFormat == .twelveHour) ? "h:mm a" : "HH:mm"

        return cities.compactMap { city in
            guard let tz = TimeZone(identifier: city.timeZoneIdentifier) else { return nil }
            let offsetLabel = offsetLabel(seconds: tz.secondsFromGMT(for: now) - localOffset)
            let df: (Date) -> String = { DateFormatCache.string(from: $0, format: format, timeZone: tz) }

            let astro = CityCoordinates.coordinate(for: city).map {
                AstronomyCalculator.calculate(date: now, latitude: $0.latitude, longitude: $0.longitude, timeZone: tz)
            }
            return WorldClockReading(
                id: city.id,
                cityName: city.name,
                formattedTime: df(now),
                offsetLabel: offsetLabel,
                astronomy: astro,
                timeZoneIdentifier: city.timeZoneIdentifier,
                sunriseText: astro?.sunrise.map(df),
                sunsetText: astro?.sunset.map(df)
            )
        }
    }

    /// "Same time", "6 hours ahead" or "5:30 hours ahead"; the hours and minutes form is used
    /// when the offset is not a whole number of hours.
    nonisolated static func offsetLabel(seconds: Int) -> String {
        let totalMinutes = Int((Double(seconds) / 60.0).rounded())
        if totalMinutes == 0 { return L("Same time") }
        let hours = abs(totalMinutes) / 60
        let minutes = abs(totalMinutes) % 60
        let ahead = totalMinutes > 0
        if minutes != 0 {
            return ahead ? LF("%d:%02d hours ahead", hours, minutes) : LF("%d:%02d hours behind", hours, minutes)
        }
        if hours == 1 { return ahead ? L("1 hour ahead") : L("1 hour behind") }
        return ahead ? LF("%d hours ahead", hours) : LF("%d hours behind", hours)
    }
}
