import Foundation
import AtoCore
import TimeWeatherKit

/// Weather and calendar services loaded with fixed content. Neither starts a fetch, timer,
/// location request or calendar-permission prompt.
public enum DemoServices {
    @MainActor
    public static func weather() -> WeatherService {
        let service = WeatherService()
        service.loadDemo(current: hanoi(), status: .ready)
        return service
    }

    @MainActor
    public static func calendar() -> TimeCalendarService {
        let service = TimeCalendarService()
        service.loadDemo(events: events(), authorized: true)
        return service
    }

    static func hanoi() -> WeatherSnapshot {
        var w = WeatherSnapshot()
        w.locationName = "Hanoi"
        w.temperatureCelsius = 24
        w.feelsLikeCelsius = 25
        w.highCelsius = 27
        w.lowCelsius = 19
        w.humidityPercent = 68
        w.dewPointCelsius = 18
        w.windSpeedKmh = 11
        w.pressureHpa = 1_017
        w.visibilityKm = 9
        w.precipChancePercent = 10
        w.weatherCode = 2
        w.conditionText = "Partly Cloudy" // WeatherService.mapWMO(2).label, the key the app translates
        w.symbolName = "cloud.sun.fill"
        w.updatedAt = DemoClock.now

        let hourlyTemps: [Double] = [24, 25, 26, 27, 27, 26, 25, 24, 23, 22, 21, 21]
        let hourlyCodes = [2, 2, 2, 1, 1, 2, 3, 3, 3, 2, 2, 1]
        let hourlyRain = [10, 10, 5, 5, 5, 10, 15, 20, 15, 10, 10, 5]
        w.hourly = (0..<12).map { i in
            let hour = 9 + i
            let day = hour >= 24 ? "2026-12-11" : "2026-12-10"
            let label = String(format: "%02d:00", hour % 24)
            return HourlyForecast(
                id: "\(day)T\(label)", timeLabel: label, temperatureCelsius: hourlyTemps[i],
                weatherCode: hourlyCodes[i], precipChancePercent: hourlyRain[i]
            )
        }

        let days = ["12-10", "12-11", "12-12", "12-13", "12-14", "12-15", "12-16"]
        let highs: [Double] = [27, 26, 24, 23, 25, 26, 27]
        let lows: [Double] = [19, 19, 18, 17, 17, 18, 19]
        let codes = [2, 3, 61, 3, 2, 1, 1]
        let rain = [10, 20, 55, 30, 10, 5, 5]
        w.daily = days.indices.map { i in
            DailyForecast(
                id: "2026-\(days[i])", dayLabel: days[i], highCelsius: highs[i], lowCelsius: lows[i],
                weatherCode: codes[i], precipChancePercent: rain[i]
            )
        }
        return w
    }

    /// The demo day's events, titled in `language` (the run's UI language by default) so a
    /// Vietnamese render shows Vietnamese titles. Any language other than "vi" gets English.
    public static func events(language: String = Bundle.main.preferredLocalizations.first ?? "en") -> [CalendarEventItem] {
        let now = DemoClock.now
        func at(_ minutes: Int) -> Date { now.addingTimeInterval(TimeInterval(minutes * 60)) }
        let vi = language.hasPrefix("vi")
        return [
            CalendarEventItem(id: "demo-event-1", title: vi ? "Review thiết kế" : "Design review",
                              startDate: at(19), endDate: at(64), isAllDay: false, calendarName: "Work"),
            CalendarEventItem(id: "demo-event-2", title: vi ? "Ăn trưa cùng nhóm" : "Lunch with the team",
                              startDate: at(169), endDate: at(229), isAllDay: false, calendarName: "Work"),
            CalendarEventItem(id: "demo-event-3", title: vi ? "Họp kế hoạch phát hành" : "Release planning",
                              startDate: at(319), endDate: at(364), isAllDay: false, calendarName: "Work")
        ]
    }
}
