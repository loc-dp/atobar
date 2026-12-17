import Foundation

public enum FuzzyClockFormatter {
    private static let hourWords = [
        "twelve", "one", "two", "three", "four", "five",
        "six", "seven", "eight", "nine", "ten", "eleven"
    ]

    public static func format(_ date: Date, timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let hour24 = cal.component(.hour, from: date)
        let minute = cal.component(.minute, from: date)

        let rounded = ((minute + 2) / 5) * 5
        let effectiveHour24 = (rounded == 60) ? (hour24 + 1) % 24 : hour24
        let effectiveMin = rounded % 60

        if effectiveMin == 0 {
            if effectiveHour24 == 0 { return "midnight" }
            if effectiveHour24 == 12 { return "noon" }
            return "\(hourWords[effectiveHour24 % 12]) o'clock"
        }

        let displayHour = hourWords[effectiveHour24 % 12]
        let nextHour = hourWords[(effectiveHour24 + 1) % 12]

        switch effectiveMin {
        case 5: return "five past \(displayHour)"
        case 10: return "ten past \(displayHour)"
        case 15: return "quarter past \(displayHour)"
        case 20: return "twenty past \(displayHour)"
        case 25: return "twenty-five past \(displayHour)"
        case 30: return "half past \(displayHour)"
        case 35: return "twenty-five to \(nextHour)"
        case 40: return "twenty to \(nextHour)"
        case 45: return "quarter to \(nextHour)"
        case 50: return "ten to \(nextHour)"
        case 55: return "five to \(nextHour)"
        default: return "\(displayHour) o'clock"
        }
    }
}
