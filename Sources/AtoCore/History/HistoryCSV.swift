import Foundation

/// Plain-text export of stored or live chart points. No AppKit: the save panel lives in MenuUI.
public enum HistoryCSV {
    /// Header "timestamp,<csvHeader…>" for `metrics` in `HistoryMetric.allCases` order; one line per row;
    /// timestamp ISO 8601 with offset in `timeZone` (e.g. 2026-12-10T14:05:00+07:00); empty cell for a
    /// missing value; numbers with at most 3 decimals, trailing zeros trimmed (12.5, 1048576, 0.333).
    /// Lines end with "\n".
    public static func make(rows: [HistoryRow], metrics: [HistoryMetric], timeZone: TimeZone) -> String {
        let columns = HistoryMetric.allCases.filter(metrics.contains)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"

        var out = (["timestamp"] + columns.map(\.csvHeader)).joined(separator: ",") + "\n"
        for row in rows {
            let time = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(row.ts)))
            let cells = columns.map { row.values[$0].map(number) ?? "" }
            out += ([time] + cells).joined(separator: ",") + "\n"
        }
        return out
    }

    /// RAM points to rows: the last value is `end`, earlier ones step back `secondsPerPoint`.
    /// Shorter series are right-aligned; missing positions have no value.
    public static func liveRows(_ series: [HistoryMetric: [Double]], secondsPerPoint: Double, end: Date) -> [HistoryRow] {
        let count = series.values.map(\.count).max() ?? 0
        return (0..<count).map { i in
            let stepsBack = Double(count - 1 - i)
            let ts = Int((end.timeIntervalSince1970 - stepsBack * secondsPerPoint).rounded())
            var values: [HistoryMetric: Double] = [:]
            for (metric, points) in series {
                let j = i - (count - points.count)
                if j >= 0 { values[metric] = points[j] }
            }
            return HistoryRow(ts: ts, values: values)
        }
    }

    /// "AtoBar-history-<shortLabel>-<yyyy-MM-dd>.csv"
    public static func suggestedFileName(range: HistoryRange, date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return "AtoBar-history-\(range.shortLabel)-\(formatter.string(from: date)).csv"
    }

    /// At most 3 decimals, trailing zeros and a bare point trimmed; a value that rounds to zero is "0".
    private static func number(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        var text = String(format: "%.3f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text == "-0" ? "0" : text
    }
}
