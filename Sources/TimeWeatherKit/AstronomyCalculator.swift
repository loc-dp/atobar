import Foundation

public struct AstronomyInfo: Equatable, Sendable {
    public let sunrise: Date?
    public let sunset: Date?
    public let moonIlluminationPercent: Double
    public let moonPhaseName: String

    public init(sunrise: Date?, sunset: Date?, moonIlluminationPercent: Double, moonPhaseName: String) {
        self.sunrise = sunrise
        self.sunset = sunset
        self.moonIlluminationPercent = moonIlluminationPercent
        self.moonPhaseName = moonPhaseName
    }
}

public enum AstronomyCalculator {
    private static let synodicMonthDays = 29.53058867

    /// The eight phases in order from new moon. They are English keys: the popover shows them through `L()`.
    public static let moonPhaseNames = [
        "New Moon", "Waxing Crescent", "First Quarter", "Waxing Gibbous",
        "Full Moon", "Waning Gibbous", "Last Quarter", "Waning Crescent"
    ]

    public static func calculate(
        date: Date,
        latitude: Double,
        longitude: Double,
        timeZone: TimeZone = .current
    ) -> AstronomyInfo {
        let moonAge = lunarAgeDays(for: date)
        let phaseRatio = moonAge / synodicMonthDays
        let illumination = ((1.0 - cos(2.0 * .pi * phaseRatio)) / 2.0) * 100.0
        let phaseName = moonPhaseLabel(ratio: phaseRatio)

        let rise = solarEvent(date: date, latitude: latitude, longitude: longitude, timeZone: timeZone, isSunrise: true)
        let set = solarEvent(date: date, latitude: latitude, longitude: longitude, timeZone: timeZone, isSunrise: false)

        return AstronomyInfo(
            sunrise: rise,
            sunset: set,
            moonIlluminationPercent: illumination,
            moonPhaseName: phaseName
        )
    }

    private static func lunarAgeDays(for date: Date) -> Double {
        // Known new moon epoch: 2000-01-06 18:14 UTC (Unix 947182440)
        let daysSinceEpoch = (date.timeIntervalSince1970 - 947_182_440.0) / 86_400.0
        let mod = daysSinceEpoch.truncatingRemainder(dividingBy: synodicMonthDays)
        return mod >= 0 ? mod : mod + synodicMonthDays
    }

    private static func moonPhaseLabel(ratio: Double) -> String {
        switch ratio {
        case ..<0.0625, 0.9375...: return moonPhaseNames[0]
        case 0.0625..<0.1875: return moonPhaseNames[1]
        case 0.1875..<0.3125: return moonPhaseNames[2]
        case 0.3125..<0.4375: return moonPhaseNames[3]
        case 0.4375..<0.5625: return moonPhaseNames[4]
        case 0.5625..<0.6875: return moonPhaseNames[5]
        case 0.6875..<0.8125: return moonPhaseNames[6]
        default: return moonPhaseNames[7]
        }
    }

    private static func solarEvent(
        date: Date,
        latitude: Double,
        longitude: Double,
        timeZone: TimeZone,
        isSunrise: Bool
    ) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        guard let dayOfYear = cal.ordinality(of: .day, in: .year, for: date) else { return nil }

        let zenith = 90.833 * .pi / 180.0
        let lngHour = longitude / 15.0
        let t = Double(dayOfYear) + ((isSunrise ? 6.0 : 18.0) - lngHour) / 24.0
        let m = (0.9856 * t) - 3.289

        var l = m + (1.916 * sin(deg2rad(m))) + (0.020 * sin(2.0 * deg2rad(m))) + 282.634
        l = normalizeDegrees(l)

        var ra = rad2deg(atan(0.91764 * tan(deg2rad(l))))
        ra = normalizeDegrees(ra)
        let lQuad = floor(l / 90.0) * 90.0
        let raQuad = floor(ra / 90.0) * 90.0
        ra = (ra + (lQuad - raQuad)) / 15.0

        let sinDec = 0.39782 * sin(deg2rad(l))
        let cosDec = cos(asin(sinDec))
        let cosH = (cos(zenith) - (sinDec * sin(deg2rad(latitude)))) / (cosDec * cos(deg2rad(latitude)))

        guard cosH >= -1.0 && cosH <= 1.0 else { return nil }

        let hDeg = isSunrise ? (360.0 - rad2deg(acos(cosH))) : rad2deg(acos(cosH))
        let h = hDeg / 15.0
        let localMeanTime = h + ra - (0.06571 * t) - 6.622
        var utcHours = (localMeanTime - lngHour).truncatingRemainder(dividingBy: 24.0)
        if utcHours < 0 { utcHours += 24.0 }

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let startOfDay = utcCal.startOfDay(for: date)
        return startOfDay.addingTimeInterval(utcHours * 3600.0)
    }

    private static func deg2rad(_ d: Double) -> Double { d * .pi / 180.0 }
    private static func rad2deg(_ r: Double) -> Double { r * 180.0 / .pi }
    private static func normalizeDegrees(_ d: Double) -> Double {
        let m = d.truncatingRemainder(dividingBy: 360.0)
        return m >= 0 ? m : m + 360.0
    }
}
