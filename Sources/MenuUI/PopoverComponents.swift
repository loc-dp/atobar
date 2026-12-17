import Foundation
import AtoCore
#if os(macOS)
import AppKit
import Charts
import CoreLocation
import Darwin
import SettingsKit
import SwiftUI

// Shared building blocks for the module popovers. Every module is assembled
// from these, which keeps type, spacing, color and chart style consistent.
//
// Visual rules:
// - Headline numbers are large with a smaller, dimmer unit.
// - Severity color goes on a verdict word, a dot or one bar, never a whole card.
// - Charts: thin line, fading fill, at most three dashed gridlines.

enum PopoverMetrics {
    static let width: CGFloat = 340
    static let cardRadius: CGFloat = 12
    static let cardPadding: CGFloat = 12
    static let sectionSpacing: CGFloat = 10
}

// MARK: - Containers

/// Rounded, faintly filled container that groups related information.
struct PopoverCard<Content: View>: View {
    var title: String?
    var trailing: String?
    var trailingColor: Color = .secondary
    /// When set, the header gets a magnifying-glass button that toggles this flag (a search field).
    var searchActive: Binding<Bool>? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || trailing != nil {
                HStack(alignment: .firstTextBaseline) {
                    if let title {
                        Text(L(title).uppercased())
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.5)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let searchActive {
                        Button {
                            searchActive.wrappedValue.toggle()
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(searchActive.wrappedValue ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L(searchActive.wrappedValue ? "Close search" : "Search processes"))
                    }
                    if let trailing {
                        Text(L(trailing))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(trailingColor)
                            .lineLimit(1)
                    }
                }
            }
            content
        }
        .padding(PopoverMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: PopoverMetrics.cardRadius, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: PopoverMetrics.cardRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
}

/// Icon tile, module name and subtitle on the left; the headline value on the right.
struct MetricHeader: View {
    let symbol: String
    let title: String
    let subtitle: String
    let value: String
    var valueColor: Color = .primary
    var tint: Color = .accentColor

    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(L(title))
                    .font(AtoBrand.heading(13, bold: false))
                    .lineLimit(1)
                Text(L(subtitle))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            ValueWithUnit(value: value, color: valueColor, size: 24)
        }
    }
}

struct IconTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .fill(tint.opacity(0.16))
            )
    }
}

// MARK: - Numbers

/// Splits "47%" or "15.2 KB/s" into a big number and a smaller, dimmer unit.
struct ValueWithUnit: View {
    let value: String
    var color: Color = .primary
    var size: CGFloat = 24

    static func split(_ value: String) -> (number: String, unit: String) {
        let numeric = value.prefix { $0.isNumber || $0 == "." || $0 == "," || $0 == "-" }
        guard !numeric.isEmpty, numeric.contains(where: \.isNumber) else { return (value, "") }
        return (String(numeric), value.dropFirst(numeric.count).trimmingCharacters(in: .whitespaces))
    }

    var body: some View {
        let parts = Self.split(value)
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(L(parts.number))
                .font(.system(size: size, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(color)
            if !parts.unit.isEmpty {
                Text(parts.unit)
                    .font(.system(size: size * 0.5, weight: .medium, design: .rounded))
                    .foregroundStyle(color == .primary ? Color.secondary : color.opacity(0.8))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

struct StatItem: Identifiable {
    var id: String { label }
    let label: String
    let value: String
    var dot: Color?
    var valueColor: Color = .primary
}

/// Compact grid of label/value pairs, with an optional color dot tying a value to a chart series.
struct StatGrid: View {
    let items: [StatItem]
    var columns: Int = 3

    var body: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: columns),
            alignment: .leading,
            spacing: 8
        ) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if let dot = item.dot {
                            Circle().fill(dot).frame(width: 6, height: 6)
                        }
                        Text(L(item.label))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Text(L(item.value))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(item.valueColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
    }
}

/// Two or three headline stats side by side, separated by hairlines ("Now | Avg").
struct PairStats: View {
    let items: [StatItem]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 0.5, height: 30)
                        .padding(.horizontal, 12)
                }
                VStack(alignment: .leading, spacing: 1) {
                    ValueWithUnit(value: item.value, color: item.valueColor, size: 18)
                    HStack(spacing: 4) {
                        if let dot = item.dot {
                            Circle().fill(dot).frame(width: 6, height: 6)
                        }
                        Text(L(item.label))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// Dense one-line readout such as "15.1 W · 20.1 V · 0.55 A".
struct StatStrip: View {
    let parts: [String]

    var body: some View {
        Text(parts.filter { !$0.isEmpty }.joined(separator: "  ·  "))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Verdicts

/// One-word assessment and its color, used instead of coloring whole cards.
struct Verdict {
    let title: String
    let color: Color

    static func latency(_ ms: Double) -> Verdict {
        switch ms {
        case ..<30: return Verdict(title: "Excellent", color: .green)
        case ..<70: return Verdict(title: "Good", color: .green)
        case ..<150: return Verdict(title: "Fair", color: .orange)
        default: return Verdict(title: "Poor", color: .red)
        }
    }

    static func wifiSignal(rssi: Int) -> Verdict {
        switch rssi {
        case (-60)...: return Verdict(title: "Excellent", color: .green)
        case (-70)...: return Verdict(title: "Good", color: .green)
        case (-80)...: return Verdict(title: "Fair", color: .orange)
        default: return Verdict(title: "Weak", color: .red)
        }
    }

    static func temperature(_ celsius: Double) -> Verdict {
        switch celsius {
        case ..<75: return Verdict(title: "Normal", color: .green)
        case ..<90: return Verdict(title: "Warm", color: .orange)
        default: return Verdict(title: "Hot", color: .red)
        }
    }

    static func memoryPressure(level: Int) -> Verdict {
        switch level {
        case 4: return Verdict(title: "Critical", color: .red)
        case 2: return Verdict(title: "Warning", color: .orange)
        default: return Verdict(title: "Normal", color: .green)
        }
    }

    static func batteryHealth(_ percent: Double) -> Verdict {
        switch percent {
        case 80...: return Verdict(title: "Normal", color: .green)
        case 60..<80: return Verdict(title: "Service soon", color: .orange)
        default: return Verdict(title: "Service", color: .red)
        }
    }

    static func load(_ perCore: Double) -> Verdict {
        switch perCore {
        case ..<0.7: return Verdict(title: "Light", color: .green)
        case ..<1.0: return Verdict(title: "Busy", color: .orange)
        default: return Verdict(title: "Overloaded", color: .red)
        }
    }
}

/// Label, a one-word verdict in its severity color, and the raw value.
struct VerdictRow: View {
    let label: String
    let verdict: Verdict
    let value: String

    var body: some View {
        HStack(spacing: 6) {
            Text(L(label))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Circle().fill(verdict.color).frame(width: 6, height: 6)
            Text(L(verdict.title))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(verdict.color)
            Text(L(value))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .trailing)
        }
    }
}

enum Severity {
    static func color(_ value: Double, warn: Double, critical: Double) -> Color {
        if value >= critical { return .red }
        if value >= warn { return .orange }
        return .primary
    }

    static func fill(_ value: Double, warn: Double, critical: Double) -> Color {
        if value >= critical { return .red }
        if value >= warn { return .yellow }
        return .green
    }
}

// MARK: - History range

/// Shared chart window; every picker and chart reads the same stored value.
enum HistoryRangeStorage {
    static let key = "atobar.popover.historyRange"
}

/// Small segmented control placed under a chart: 1m / 5m / 1h, plus 24h / 7d / 30d while history is kept.
struct HistoryRangePicker: View {
    /// False when history is off: only the live windows are offered.
    var offersStoredRanges = true
    @AppStorage(HistoryRangeStorage.key) private var rangeRaw = HistoryRange.minute.rawValue

    private var ranges: [HistoryRange] { offersStoredRanges ? HistoryRange.allCases : HistoryRange.liveRanges }

    /// A stored window the picker does not offer reads as 1h, as `ChartContext` draws it.
    private var selection: Binding<String> {
        Binding(
            get: {
                let stored = HistoryRange(rawValue: rangeRaw) ?? .minute
                return (ranges.contains(stored) ? stored : HistoryRange.hour).rawValue
            },
            set: { rangeRaw = $0 }
        )
    }

    var body: some View {
        Picker("", selection: selection) {
            ForEach(ranges) { range in
                Text(range.shortLabel).tag(range.rawValue)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.mini)
        // Its own width: the control draws past a narrower frame, into the card's padding.
        .fixedSize()
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// "avg 38% · peak 62%" over a window.
func trendSummary(_ values: [Double], format: (Double) -> String) -> String? {
    guard !values.isEmpty else { return nil }
    let avg = values.reduce(0, +) / Double(values.count)
    return LF("avg %@ · peak %@", format(avg), format(values.max() ?? 0))
}

/// Same over slots that may be empty; gaps do not count.
func trendSummary(_ values: [Double?], format: (Double) -> String) -> String? {
    trendSummary(values.compactMap { $0 }, format: format)
}

func historyWindowLabel(_ range: HistoryRange, sampleInterval: Double) -> String {
    switch range {
    case .day: return L("Last 24 hours")
    case .week: return L("Last 7 days")
    case .month: return L("Last 30 days")
    case .minute, .fiveMinutes, .hour: break
    }
    let seconds = Double(TieredHistory.pointsPerRange * range.samplesPerPoint) * sampleInterval
    if seconds >= 3600 { return LF("last %d h", Int(seconds / 3600)) }
    if seconds >= 60 { return LF("last %d min", Int(seconds / 60)) }
    return LF("last %d s", Int(seconds))
}

// MARK: - Charts

struct ChartSeries: Identifiable, Equatable {
    let id: String
    /// nil slots are gaps: no mark, and the line breaks there.
    let values: [Double?]
    let color: Color

    init(id: String, values: [Double?], color: Color) {
        self.id = id
        self.values = values
        self.color = color
    }

    init(id: String, values: [Double], color: Color) {
        self.init(id: id, values: values.map { Optional($0) }, color: color)
    }
}

/// A dashed reference line drawn over a chart's own series, such as the battery's charge limit.
enum ChartGuide {
    /// The guide for `values`, nil when there is nothing to draw. The chart draws it in its own colour.
    static func series(id: String, _ values: [Double?]) -> ChartSeries? {
        hasLine(values) ? ChartSeries(id: id, values: values, color: .secondary) : nil
    }

    /// Whether anything is worth drawing: a guide of only gaps would be an empty layer.
    static func hasLine(_ values: [Double?]) -> Bool {
        values.contains { $0 != nil }
    }

    /// The limit line for a battery chart of `length` slots.
    ///
    /// A stored window reads the recorded column. A live window cannot: its limit ring skips ticks
    /// that have no limit, so it does not line up with the battery series. It draws the limit in
    /// force now across the whole window, and nothing when there is none.
    static func limitLine(persistent: Bool, recorded: [Double?], current: Int?, length: Int) -> [Double?] {
        guard !persistent else { return recorded }
        return Array(repeating: current.map(Double.init), count: length)
    }
}

/// Clock-time labels for a chart read from the history database.
struct ChartClock: Equatable {
    enum Style { case day, week, month }

    let tier: HistoryTier
    /// Slots folded into one displayed mark.
    let group: Int
    let style: Style
    let twelveHour: Bool

    /// "14:05", "Tue 14:05" or "Tue 3 Dec 14:05" (12-hour: "2:05 PM") for mark `index` of `marks`.
    func label(index: Int, marks: Int, end: Date) -> String {
        let time = twelveHour ? "h:mm a" : "HH:mm"
        let format: String
        switch style {
        case .day: format = time
        case .week: format = "EEE " + time
        case .month: format = "EEE d MMM " + time
        }
        return DateFormatCache.string(from: HistorySlots.markDate(index: index, marks: marks, tier: tier, group: group, end: end), format: format)
    }
}

/// How a chart words the time of a hovered mark: seconds back for live windows, a clock time for stored ones.
struct ChartTiming: Equatable {
    /// Seconds between points of a live window.
    var secondsPerPoint: Double = 1
    /// Set for the windows read from the history database.
    var clock: ChartClock?
    /// The newest bucket of the stored window; hovered times count back from it. Nil falls back to the present.
    var alignedAt: Date?
}

/// What a chart card's "Export CSV…" writes: that card's persisted metrics over the window it shows.
@MainActor
struct ChartExport {
    let metrics: [HistoryMetric]
    let range: HistoryRange
    let recorder: HistoryRecorder
    /// Seconds between points of a live window (1m, 5m, 1h); unused for stored ones.
    let secondsPerPoint: Double
    /// The in-memory points of those metrics as of when the export runs; filled for the live windows (1m, 5m, 1h) only.
    let live: [HistoryMetric: [Double]]

    func run() {
        let metrics = metrics
        let zone = TimeZone.current
        let name = HistoryCSV.suggestedFileName(range: range, date: Date(), timeZone: zone)
        switch range {
        case .minute, .fiveMinutes, .hour:
            let rows = HistoryCSV.liveRows(live, secondsPerPoint: secondsPerPoint, end: Date())
            HistoryExport.save(csv: HistoryCSV.make(rows: rows, metrics: metrics, timeZone: zone), suggestedName: name)
        case .day, .week, .month:
            // No rows still gives a header-only file, so an empty window is visible rather than silent.
            HistoryExport.exportStored(recorder: recorder, range: range, metrics: metrics)
        }
    }
}

/// The apps behind the marks of a stored chart.
struct ChartApps {
    /// One list per mark, highest first.
    let marks: [[AppUsage]]
    /// The whole Mac's value per mark, on the same scale as the apps. When set, the part the listed
    /// apps do not explain gets its own row, so no app is blamed for it.
    var totals: [Double?]?
    let format: (Double) -> String

    func apps(at index: Int) -> [AppUsage] { marks.indices.contains(index) ? marks[index] : [] }

    /// The total less the listed apps; nil when unknown or too small to show.
    func rest(at index: Int) -> Double? {
        guard let totals, totals.indices.contains(index), let total = totals[index] else { return nil }
        let rest = total - apps(at: index).reduce(0) { $0 + $1.value }
        return rest >= 0.5 ? rest : nil
    }
}

/// Strip chart: newest point at the right edge, gradient fill, hover readout.
struct HistoryChart: View {
    let series: [ChartSeries]
    /// Fixed top of the scale (e.g. 100 for percentages); nil scales to the data.
    var maxValue: Double?
    var height: CGFloat = 76
    var showAxis = true
    /// Hover time wording.
    var timing = ChartTiming()
    var axisLabel: (Double) -> String = { String(format: "%.0f", $0) }
    /// Formats hovered values; defaults to `axisLabel`.
    var valueLabel: ((Double) -> String)?
    /// Adds "Export CSV…" to the context menu when set. A closure so the export (which copies the
    /// live arrays) is built only when the menu item runs, not on every body evaluation.
    var export: (@MainActor () -> ChartExport)?
    /// Names the top app on hover and lists the apps under the chart while a time is pinned.
    var apps: ChartApps?
    /// A dashed line over the series (the charge limit). It takes no part in hovering, pinning or
    /// the scale of the chart.
    var guide: ChartSeries?

    @State private var hoverIndex: Int?
    /// Slot index fixed by a click; the readout and rule stay there until clicked again.
    @State private var pinnedIndex: Int?
    /// Slot range chosen by dragging; the readout shows its min / avg / peak.
    @State private var selection: ClosedRange<Int>?
    /// What the live window held at the last redraw, to count the samples that arrived since.
    @State private var liveWindow: LiveWindowRead?
    /// The moment a pin or range on a stored window was set on, and the read it was set against.
    @State private var storedAnchor: StoredAnchor?

    /// The live values of the last redraw, and the time up to which arrivals have been counted
    /// (it breaks ties when flat data fits several counts).
    private struct LiveWindowRead {
        let values: [Double?]
        let anchor: Date
    }

    /// Indexes are always worked out from the first read, not from the last move, so rounding to
    /// whole marks does not add up while the popover stays open.
    private struct StoredAnchor: Equatable {
        let alignedAt: Date
        let pinnedIndex: Int?
        let selection: ClosedRange<Int>?
    }

    private static let liveSlots = TieredHistory.pointsPerRange
    /// A drag shorter than this (in points) counts as a click.
    private static let dragThreshold: CGFloat = 3

    private struct Point: Identifiable {
        let id: String
        let series: String
        /// One id per unbroken run, so a gap breaks the line instead of being bridged.
        let segment: String
        let index: Int
        let value: Double
        /// Alone between gaps: a line cannot show it, so it gets a dot.
        let isolated: Bool
    }

    /// Stored windows draw one slot per displayed mark; live ones a fixed 60.
    private var slots: Int {
        guard timing.clock != nil else { return Self.liveSlots }
        return max(2, series.map(\.values.count).max() ?? 0)
    }

    private func recent(_ s: ChartSeries) -> ArraySlice<Double?> {
        s.values.suffix(slots)
    }

    private var points: [Point] { Self.points(of: series, slots: slots) }

    private static func points(of list: [ChartSeries], slots: Int) -> [Point] {
        list.flatMap { s -> [Point] in
            // Right-align so new samples enter from the right edge.
            let values = s.values.suffix(slots)
            let offset = slots - values.count
            var run = 0
            var previousPresent = false
            var result: [Point] = []
            for (i, entry) in values.enumerated() {
                guard let v = entry else {
                    if previousPresent { run += 1 }
                    previousPresent = false
                    continue
                }
                let before = i > 0 ? values[values.startIndex + i - 1] : nil
                let after = i + 1 < values.count ? values[values.startIndex + i + 1] : nil
                result.append(Point(
                    id: "\(s.id)-\(i)", series: s.id, segment: "\(s.id)#\(run)",
                    index: offset + i, value: max(0, v), isolated: before == nil && after == nil
                ))
                previousPresent = true
            }
            return result
        }
    }

    private var domain: ClosedRange<Double> {
        let peak = max(series.flatMap(\.values).compactMap { $0 }.max() ?? 0, 1)
        return 0...(maxValue ?? peak * 1.15)
    }

    private func value(of s: ChartSeries, at index: Int) -> Double? {
        let values = recent(s)
        let i = index - (slots - values.count)
        guard i >= 0, i < values.count else { return nil }
        return values[values.startIndex + i]
    }

    /// Stored window whose first read has not landed yet.
    private var isLoading: Bool {
        timing.clock != nil && series.allSatisfy { $0.values.isEmpty }
    }

    /// The pinned slot wins over the hovered one.
    private var shownIndex: Int? { pinnedIndex ?? hoverIndex }

    /// The slot under `x`; nil when the plot gives no finite position (a zero-width plot).
    private func slotIndex(atX x: CGFloat, proxy: ChartProxy, geo: GeometryProxy) -> Int? {
        let originX = geo[proxy.plotAreaFrame].origin.x
        let value: Double = proxy.value(atX: x - originX) ?? 0
        return LiveWindowShift.slotIndex(forPosition: value, slots: slots)
    }

    /// `index`, or the closest slot with data when the pointer is just beside one.
    private func dataIndex(near index: Int) -> Int? {
        LiveWindowShift.nearestSlot(to: index, slots: slots) { candidate in
            series.contains { value(of: $0, at: candidate) != nil }
        }
    }

    private func handleDragChanged(_ drag: DragGesture.Value, proxy: ChartProxy, geo: GeometryProxy) {
        guard hypot(drag.translation.width, drag.translation.height) >= Self.dragThreshold else { return }
        guard let a = slotIndex(atX: drag.startLocation.x, proxy: proxy, geo: geo),
              let b = slotIndex(atX: drag.location.x, proxy: proxy, geo: geo) else { return }
        pinnedIndex = nil
        selection = min(a, b)...max(a, b)
        anchorStoredMarks()
    }

    private func handleDragEnded(_ drag: DragGesture.Value, proxy: ChartProxy, geo: GeometryProxy) {
        guard hypot(drag.translation.width, drag.translation.height) < Self.dragThreshold else { return }
        guard let index = slotIndex(atX: drag.location.x, proxy: proxy, geo: geo) else { return }
        if let selection {
            // A click inside the range keeps it; outside clears it.
            if !selection.contains(index) { self.selection = nil }
        } else if let target = dataIndex(near: index) {
            pinnedIndex = pinnedIndex == target ? nil : target
        }
        anchorStoredMarks()
    }

    private func anchorStoredMarks() {
        guard timing.clock != nil, let alignedAt = timing.alignedAt, pinnedIndex != nil || selection != nil else {
            storedAnchor = nil
            return
        }
        storedAnchor = StoredAnchor(alignedAt: alignedAt, pinnedIndex: pinnedIndex, selection: selection)
    }

    /// Keeps the pin or range on the moment it was set on when a newer read moves the marks.
    private func followStoredWindow(to alignedAt: Date?) {
        guard let clock = timing.clock, let alignedAt, let anchor = storedAnchor else { return }
        func moved(_ index: Int) -> Int? {
            HistorySlots.movedMark(index, marks: slots, tier: clock.tier, group: clock.group, from: anchor.alignedAt, to: alignedAt)
        }
        pinnedIndex = anchor.pinnedIndex.flatMap(moved)
        selection = anchor.selection.flatMap { range in
            // The start may have left the window while the end is still in it.
            moved(range.upperBound).map { (moved(range.lowerBound) ?? 0)...$0 }
        }
    }

    private func clearInteraction() {
        hoverIndex = nil
        pinnedIndex = nil
        selection = nil
        liveWindow = nil
        storedAnchor = nil
    }

    /// The first series on a live window, the one whose scrolling the pin follows.
    private var liveValues: [Double?]? {
        timing.clock == nil ? series.first?.values : nil
    }

    /// A live window moves left one sample at a time, so a pinned or selected slot index is
    /// moved with it to stay on the same sample, and dropped once that sample scrolls off the start.
    /// Stored windows move only when a new read lands; see `followStoredWindow`.
    private func followLiveWindow(to values: [Double?]?) {
        guard let values else { liveWindow = nil; return }
        guard let last = liveWindow else {
            liveWindow = LiveWindowRead(values: values, anchor: Date())
            return
        }
        let spp = max(timing.secondsPerPoint, 0.001)
        let expected = Int((Date().timeIntervalSince(last.anchor) / spp).rounded())
        let advanced = LiveWindowShift.newSamples(
            old: last.values, new: values, capacity: Self.liveSlots, expected: expected
        )
        if pinnedIndex != nil || selection != nil {
            if let advanced {
                pinnedIndex = pinnedIndex.flatMap { LiveWindowShift.shifted(index: $0, by: advanced) }
                selection = selection.flatMap { LiveWindowShift.shifted(range: $0, by: advanced) }
            } else {
                // The data is not a continuation of what the pin was set on.
                pinnedIndex = nil
                selection = nil
            }
        }
        let anchor = advanced.map { last.anchor.addingTimeInterval(Double($0) * spp) } ?? Date()
        liveWindow = LiveWindowRead(values: values, anchor: anchor)
    }

    private func copyCurrentValue() {
        guard let latest = series.first.flatMap({ recent($0).compactMap { $0 }.last }) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString((valueLabel ?? axisLabel)(latest), forType: .string)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            plot
            if let apps, let pinnedIndex, selection == nil {
                PinnedAppsList(title: timeLabel(pinnedIndex), apps: apps, index: pinnedIndex)
            }
        }
    }

    private var plot: some View {
        Chart {
            ForEach(points) { point in
                let color = series.first { $0.id == point.series }?.color ?? .accentColor
                AreaMark(
                    x: .value("Time", point.index),
                    yStart: .value("Base", 0),
                    yEnd: .value("Value", point.value),
                    series: .value("Series", point.segment)
                )
                .foregroundStyle(
                    LinearGradient(colors: [color.opacity(0.4), color.opacity(0.03)], startPoint: .top, endPoint: .bottom)
                )
                .interpolationMethod(.monotone)
                LineMark(
                    x: .value("Time", point.index),
                    y: .value("Value", point.value),
                    series: .value("Series", point.segment)
                )
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                .interpolationMethod(.monotone)
                if point.isolated {
                    PointMark(x: .value("Time", point.index), y: .value("Value", point.value))
                        .symbolSize(10)
                        .foregroundStyle(color)
                }
            }
            // Over the series: held at the limit, the line lies right on it and would cover it.
            if let guide {
                ForEach(Self.points(of: [guide], slots: slots)) { point in
                    LineMark(
                        x: .value("Time", point.index),
                        y: .value("Limit", point.value),
                        series: .value("Series", point.segment)
                    )
                    .foregroundStyle(Color.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .interpolationMethod(.stepEnd)
                    .accessibilityLabel(L("Charge limit"))
                    .accessibilityValue(axisLabel(point.value))
                }
            }
            if let selection {
                RectangleMark(
                    xStart: .value("From", selection.lowerBound),
                    xEnd: .value("To", selection.upperBound)
                )
                .foregroundStyle(Color.accentColor.opacity(0.12))
            } else if let shownIndex {
                RuleMark(x: .value("Hover", shownIndex))
                    .foregroundStyle(Color.primary.opacity(pinnedIndex == nil ? 0.35 : 0.6))
                    .lineStyle(StrokeStyle(lineWidth: pinnedIndex == nil ? 0.75 : 1.25))
            }
        }
        .chartYScale(domain: domain)
        .chartXScale(domain: 0...(slots - 1))
        .chartXAxis(.hidden)
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    .foregroundStyle(Color.primary.opacity(0.15))
                if showAxis {
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(axisLabel(v))
                                .font(.system(size: 8).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let index = slotIndex(atX: location.x, proxy: proxy, geo: geo) else { return }
                            hoverIndex = dataIndex(near: index)
                        case .ended:
                            hoverIndex = nil
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { handleDragChanged($0, proxy: proxy, geo: geo) }
                            .onEnded { handleDragEnded($0, proxy: proxy, geo: geo) }
                    )
            }
        }
        .overlay(alignment: .topLeading) {
            if let selection {
                rangeReadout(selection)
            } else if let shownIndex {
                hoverReadout(shownIndex)
            }
        }
        .overlay {
            if isLoading {
                Text("Loading history…")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
        }
        .contextMenu {
            Button(L("Copy current value")) { copyCurrentValue() }
            if let export {
                Button(L("Export CSV…")) { export().run() }
            }
        }
        .onDisappear { clearInteraction() }
        .onAppear { liveWindow = liveValues.map { LiveWindowRead(values: $0, anchor: Date()) } }
        .onChange(of: liveValues) { followLiveWindow(to: $0) }
        .onChange(of: timing.alignedAt) { followStoredWindow(to: $0) }
        // A new window re-slots the chart, so an index from the old one would point at the wrong time.
        .onChange(of: slots) { _ in clearInteraction() }
        // 24h and 7d both give 288 marks and 1m and 5m both 60 slots, so the window itself is a reset key too.
        .onChange(of: timing.clock) { _ in clearInteraction() }
        .onChange(of: timing.secondsPerPoint) { _ in clearInteraction() }
        .frame(height: height)
    }

    @ViewBuilder
    private func rangeReadout(_ range: ClosedRange<Int>) -> some View {
        if let first = series.first,
           let stats = ChartRangeStats.compute(values: first.values, slots: slots, slotRange: range) {
            let format = valueLabel ?? axisLabel
            Text(LF("min %@ · avg %@ · peak %@", format(stats.min), format(stats.average), format(stats.peak)))
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }

    /// A clock time on stored windows, seconds or minutes back on live ones.
    private func timeLabel(_ index: Int) -> String {
        if let clock = timing.clock {
            return clock.label(index: index, marks: slots, end: timing.alignedAt ?? Date())
        }
        let secondsAgo = Double(slots - 1 - index) * timing.secondsPerPoint
        return secondsAgo < 1 ? "now"
            : secondsAgo >= 120 ? "-\(Int(secondsAgo / 60))m"
            : "-\(Int(secondsAgo))s"
    }

    private func hoverReadout(_ index: Int) -> some View {
        let format = valueLabel ?? axisLabel
        return HStack(spacing: 6) {
            // Only the app name may be cut short.
            Text(timeLabel(index)).foregroundStyle(.secondary).fixedSize()
            ForEach(series) { s in
                if let v = value(of: s, at: index) {
                    HStack(spacing: 3) {
                        Circle().fill(s.color).frame(width: 5, height: 5)
                        Text(format(v)).fixedSize()
                    }
                }
            }
            // While pinned, the list under the chart says more.
            if pinnedIndex == nil, let apps, let top = apps.apps(at: index).first {
                Text(verbatim: "\(top.name) \(apps.format(top.value))")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .font(.system(size: 9, weight: .medium).monospacedDigit())
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// The apps behind one pinned moment of a stored chart.
private struct PinnedAppsList: View {
    let title: String
    let apps: ChartApps
    let index: Int

    var body: some View {
        let top = apps.apps(at: index)
        VStack(alignment: .leading, spacing: 3) {
            Text(LF("Top apps at %@", title))
                .foregroundStyle(.secondary)
            if top.isEmpty {
                Text("No app data for this time.")
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(top, id: \.key) { app in
                    row(name: app.name, value: apps.format(app.value)) {
                        Image(nsImage: app.bundlePath.map(ProcessIconCache.icon(forBundle:)) ?? ProcessIconCache.fallback)
                            .resizable()
                    }
                }
                if let rest = apps.rest(at: index) {
                    row(name: L("Other, including macOS processes"), value: apps.format(rest)) { Color.clear }
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size: 10).monospacedDigit())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(name: String, value: String, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 5) {
            icon().frame(width: 12, height: 12).accessibilityHidden(true)
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Text(verbatim: value)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Equality lets `.equatable()` skip the body of a chart whose inputs did not change. A stored window
/// (24h, 7d, 30d) holds up to 300 marks that change only when a database read lands, while the popover
/// re-evaluates every tick. A live window changes every tick, so it re-renders as before.
///
/// Every input that affects the output is compared, so the live-window pin logic (`onChange` of the
/// live values) still sees every data change. Two inputs are closures, which are not comparable:
/// - `axisLabel` and `valueLabel` change with the unit settings, so they are compared by what they
///   print for a few probe values.
/// - `export` is only called when the menu item runs and reads the live history then, so it is left
///   out. What it captures (range, recorder, sample interval) is derived from `timing`, which is
///   compared, so a retained older closure still exports the window being shown.
extension HistoryChart: Equatable {
    static func == (lhs: HistoryChart, rhs: HistoryChart) -> Bool {
        lhs.maxValue == rhs.maxValue
            && lhs.height == rhs.height
            && lhs.showAxis == rhs.showAxis
            && lhs.timing == rhs.timing
            && (lhs.export == nil) == (rhs.export == nil)
            && lhs.series == rhs.series
            && lhs.guide == rhs.guide
            && lhs.apps?.marks == rhs.apps?.marks
            && lhs.apps?.totals == rhs.apps?.totals
            && lhs.labelFingerprint == rhs.labelFingerprint
    }

    /// Values spanning percent, rate and byte scales, so a unit change shows in at least one output.
    private static let labelProbes: [Double] = [0, 1, 90, 2048, 3_000_000]

    private var labelFingerprint: [String] {
        let hover = valueLabel ?? axisLabel
        return Self.labelProbes.flatMap { [axisLabel($0), hover($0), apps?.format($0) ?? ""] }
    }
}

/// One series with its own scale: label, current value and peak above a compact chart.
/// Used instead of a mirrored chart so the smaller direction (usually upload) stays visible.
struct SeriesPanel: View {
    let label: String
    let current: String
    let values: [Double?]
    let color: Color
    var floor: Double = 1024
    var height: CGFloat = 40
    var timing = ChartTiming()
    var export: (@MainActor () -> ChartExport)?
    let format: (Double) -> String

    var body: some View {
        let peak = values.compactMap { $0 }.max() ?? 0
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(L(label))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("peak \(format(peak))")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.tertiary)
                ValueWithUnit(value: current, size: 15)
                    .frame(minWidth: 70, alignment: .trailing)
            }
            HistoryChart(
                series: [ChartSeries(id: label, values: values, color: color)],
                maxValue: max(peak * 1.15, floor),
                height: height,
                showAxis: false,
                timing: timing,
                axisLabel: format,
                export: export
            )
            .equatable()
        }
    }
}

/// Tiny trend line with no axes, for tiles and table rows.
struct Sparkline: View {
    let values: [Double]
    var color: Color = .accentColor
    var maxValue: Double?
    var filled = true
    /// false scales between the series' min and max, so slow drifts (memory) stay visible.
    var fromZero = true

    var body: some View {
        GeometryReader { geo in
            let hi = maxValue ?? (values.max() ?? 0)
            let lo = fromZero ? 0 : (values.min() ?? 0)
            let span = hi - lo
            let step = values.count > 1 ? geo.size.width / CGFloat(values.count - 1) : 0
            let pts: [CGPoint] = values.enumerated().map { i, v in
                // A flat series sits in the middle instead of pinned to the top.
                let f = span > max(abs(hi) * 0.002, 0.0001) ? (v - lo) / span : 0.5
                return CGPoint(
                    x: CGFloat(i) * step,
                    y: geo.size.height - geo.size.height * CGFloat(min(1, max(0, f)))
                )
            }
            ZStack {
                if filled, let last = pts.last, pts.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: geo.size.height))
                        pts.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: last.x, y: geo.size.height))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [color.opacity(0.3), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                }
                Path { p in
                    guard let first = pts.first else { return }
                    p.move(to: first)
                    pts.dropFirst().forEach { p.addLine(to: $0) }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.1, lineJoin: .round))
            }
        }
    }
}

/// Selectable metric tile; the selected one drives the chart below the row.
struct MetricTile: Identifiable {
    let id: String
    let label: String
    let value: String
    let values: [Double]
    let color: Color
    var maxValue: Double?
}

struct MetricTileRow: View {
    let tiles: [MetricTile]
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 6) {
            ForEach(tiles) { tile in
                let selected = tile.id == selection
                Button {
                    selection = tile.id
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L(tile.label))
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(selected ? tile.color : .secondary)
                            .lineLimit(1)
                        ValueWithUnit(value: tile.value, size: 14)
                        Sparkline(values: Array(tile.values.suffix(30)), color: tile.color, maxValue: tile.maxValue)
                            .frame(height: 12)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(selected ? tile.color.opacity(0.12) : Color.primary.opacity(0.04))
                    )
                    .overlay(alignment: .bottom) {
                        if selected {
                            Capsule().fill(tile.color).frame(height: 2).padding(.horizontal, 8)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Open arc gauge (about 290°, opening at the bottom) with severity zones,
/// a knob at the value and an upright readout in the middle.
struct ArcGauge: View {
    let value: Double
    let range: ClosedRange<Double>
    let label: String
    var caption: String?
    var captionColor: Color = .secondary
    /// Values where the arc turns orange and red.
    var warn: Double
    var critical: Double
    var size: CGFloat = 78

    var body: some View {
        ZStack {
            ArcGaugeRing(value: value, range: range, warn: warn, critical: critical, size: size)
                .rotationEffect(.degrees(90))
            VStack(spacing: 0) {
                ValueWithUnit(value: label, size: size * 0.23)
                if let caption {
                    Text(L(caption))
                        .font(.system(size: max(9, size * 0.12), weight: .medium))
                        .foregroundStyle(captionColor)
                }
            }
            .offset(y: size * 0.03)
        }
        .frame(width: size, height: size)
    }
}

/// Track, severity fill and knob, drawn with the opening facing right
/// (the gauge rotates it 90° so the opening faces down).
private struct ArcGaugeRing: View {
    let value: Double
    let range: ClosedRange<Double>
    let warn: Double
    let critical: Double
    let size: CGFloat

    private let startTrim = 0.1
    private let endTrim = 0.9

    private func trim(for v: Double) -> Double {
        let span = range.upperBound - range.lowerBound
        let f = span > 0 ? (min(range.upperBound, max(range.lowerBound, v)) - range.lowerBound) / span : 0
        return startTrim + f * (endTrim - startTrim)
    }

    var body: some View {
        let lineWidth = size * 0.09
        let warnStop = trim(for: warn)
        let critStop = trim(for: critical)
        let valueTrim = trim(for: value)
        ZStack {
            Circle()
                .trim(from: startTrim, to: endTrim)
                .stroke(Color.primary.opacity(0.09), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            Circle()
                .trim(from: startTrim, to: valueTrim)
                .stroke(
                    AngularGradient(
                        stops: [
                            .init(color: .green, location: 0),
                            .init(color: .green, location: max(0, warnStop - 0.05)),
                            .init(color: .orange, location: warnStop),
                            .init(color: .orange, location: max(warnStop, critStop - 0.04)),
                            .init(color: .red, location: critStop),
                            .init(color: .red, location: 1)
                        ],
                        center: .center
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
            Circle()
                .fill(Color.white)
                .frame(width: lineWidth * 1.15, height: lineWidth * 1.15)
                .shadow(color: .black.opacity(0.35), radius: 1)
                .offset(x: (size - lineWidth) / 2)
                .rotationEffect(.degrees(valueTrim * 360))
        }
        .padding(lineWidth / 2)
        .frame(width: size, height: size)
    }
}

// MARK: - Bars

/// Diagonal stripes, for capacity that is reclaimable or reserved rather than used.
struct HatchPattern: Shape {
    var spacing: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        var p = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            p.move(to: CGPoint(x: x, y: rect.maxY))
            p.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return p
    }
}

struct UsageSegment: Identifiable {
    var id: String { label }
    let label: String
    let fraction: Double
    let color: Color
    var detail: String = ""
    /// Drawn striped: capacity in use but reclaimable on demand.
    var hatched = false
}

/// One horizontal bar split into colored segments, with a legend underneath.
struct SegmentedUsageBar: View {
    let segments: [UsageSegment]
    var showLegend = true
    var legendColumns: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                HStack(spacing: 1.5) {
                    ForEach(segments) { seg in
                        let width = max(0, geo.size.width * CGFloat(min(1, max(0, seg.fraction))) - 1.5)
                        if seg.hatched {
                            ZStack {
                                Rectangle().fill(seg.color.opacity(0.15))
                                HatchPattern().stroke(seg.color.opacity(0.85), lineWidth: 1)
                            }
                            .frame(width: width)
                            .clipped()
                        } else {
                            Rectangle().fill(seg.color).frame(width: width)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            }
            .frame(height: 9)
            if showLegend {
                StatGrid(
                    items: segments.map { StatItem(label: $0.label, value: $0.detail, dot: $0.color) },
                    columns: legendColumns ?? min(4, max(1, segments.count))
                )
            }
        }
    }
}

/// Thin capacity bar used for volumes, batteries and fans.
struct CapacityBar: View {
    let fraction: Double
    var color: Color = .accentColor
    /// Extra striped part after the solid fill (e.g. purgeable disk space).
    var hatchedFraction: Double = 0
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            let solid = geo.size.width * CGFloat(min(1, max(0, fraction)))
            let hatched = geo.size.width * CGFloat(min(1, max(0, hatchedFraction)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                if hatched > 0 {
                    HatchPattern(spacing: 3)
                        .stroke(color.opacity(0.75), lineWidth: 1)
                        .frame(width: solid + hatched)
                        .clipShape(Capsule())
                }
                if fraction > 0.001 {
                    Capsule()
                        .fill(color)
                        .frame(width: max(height * 0.6, solid))
                }
            }
        }
        .frame(height: height)
    }
}

/// Large battery outline with fill level, striped empty part and a bolt when on power.
struct BatteryGlyph: View {
    let fraction: Double
    let charging: Bool
    var color: Color = .green
    var width: CGFloat = 64

    var body: some View {
        let height = width * 0.46
        HStack(spacing: 2) {
            ZStack {
                RoundedRectangle(cornerRadius: height * 0.24, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.35), lineWidth: 1.5)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        HatchPattern(spacing: 4)
                            .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                        RoundedRectangle(cornerRadius: height * 0.14, style: .continuous)
                            .fill(color)
                            .frame(width: max(3, geo.size.width * CGFloat(min(1, max(0, fraction)))))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: height * 0.14, style: .continuous))
                }
                .padding(3.5)
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: height * 0.55, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.35), radius: 1)
                }
            }
            .frame(width: width, height: height)
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.primary.opacity(0.35))
                .frame(width: 3, height: height * 0.36)
        }
    }
}

// MARK: - Processes

/// What a process list needs from a row: a stable id for history, the PID whose icon to show,
/// the name, and what the row's actions act on.
protocol ProcessRowSource {
    var rowID: String { get }
    var rowPID: Int32 { get }
    var rowName: String { get }
    var rowMemberCount: Int { get }
    var rowChildren: [ProcessStat] { get }
    var rowSubject: ProcessActionSubject { get }
}

extension ProcessGroup: ProcessRowSource {
    var rowID: String { id }
    var rowPID: Int32 { primaryPID }
    var rowName: String { displayName }
    var rowMemberCount: Int { memberCount }
    var rowChildren: [ProcessStat] { children }
    var rowSubject: ProcessActionSubject { .group(self) }
}

extension ProcessStat: ProcessRowSource {
    var rowID: String { ProcessGroup.standaloneID(pid: pid) }
    var rowPID: Int32 { pid }
    var rowName: String { name }
    var rowMemberCount: Int { 1 }
    var rowChildren: [ProcessStat] { [] }
    var rowSubject: ProcessActionSubject { .process(self) }
}

struct ProcessRowModel: Identifiable {
    /// Group id (bundle path or `pid:<pid>`); history follows it across helper PID changes.
    let id: String
    /// Process whose icon the row shows.
    let primaryPID: Int32
    let name: String
    let value: String
    /// 0...1 relative to the busiest row; drawn as a faint bar behind the row.
    let fraction: Double
    /// Recent values for the inline trend line.
    var history: [Double] = []
    /// Processes folded into this row; the disclosure shows above 1.
    var memberCount = 1
    /// Helpers shown when expanded (at most `ProcessGrouping.maxChildren`).
    var children: [ProcessRowModel] = []
    /// Members that exist but are not listed in `children`.
    var hiddenChildCount = 0
    /// What Quit, Force Quit, Reveal and Copy act on.
    var subject: ProcessActionSubject?

    var isExpandable: Bool { memberCount > 1 && !children.isEmpty }
}

/// Top processes with app icons, inline trend and a proportional bar behind each row. Apps with
/// helpers expand to them; every row has Quit, Force Quit, Reveal and Copy.
struct ProcessList: View {
    let rows: [ProcessRowModel]
    var tint: Color = .accentColor
    var sparklineFromZero = true
    /// Space kept for this many rows, so the popover does not change height (and jump)
    /// every second as processes come and go.
    var reservedRows = 6
    /// Shown in place of the rows when there are none; nil for "Collecting…".
    var emptyMessage: String? = nil

    @State private var expanded: Set<String> = []
    @StateObject private var actions = ProcessActionsUI()

    /// One row: 16 pt icon + 2×3 pt padding, plus the 2 pt stack spacing.
    fileprivate static let rowHeight: CGFloat = 22
    fileprivate static let childRowHeight: CGFloat = 20
    fileprivate static let moreLineHeight: CGFloat = 14
    private static let spacing: CGFloat = 2

    private var shownRows: ArraySlice<ProcessRowModel> { rows.prefix(reservedRows) }

    private var reservedHeight: CGFloat {
        CGFloat(reservedRows) * Self.rowHeight + CGFloat(max(0, reservedRows - 1)) * Self.spacing
    }

    /// Children add height only while their row is expanded.
    private var expandedHeight: CGFloat {
        shownRows.filter { $0.isExpandable && expanded.contains($0.id) }.reduce(0) { sum, row in
            sum + CGFloat(row.children.count) * (Self.childRowHeight + Self.spacing)
                + (row.hiddenChildCount > 0 ? Self.moreLineHeight + Self.spacing : 0)
        }
    }

    var body: some View {
        VStack(spacing: Self.spacing) {
            if rows.isEmpty {
                Group {
                    if let emptyMessage { Text(L(emptyMessage)) } else { Text("Collecting…") }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(shownRows) { row in
                let isOpen = row.isExpandable && expanded.contains(row.id)
                VStack(spacing: Self.spacing) {
                    ProcessRowView(row: row, tint: tint, sparklineFromZero: sparklineFromZero,
                                   isChild: false, isOpen: isOpen, actions: actions) {
                        guard row.isExpandable else { return }
                        withAnimation(.easeOut(duration: 0.15)) {
                            if expanded.contains(row.id) { expanded.remove(row.id) } else { expanded.insert(row.id) }
                        }
                    }
                    if isOpen {
                        ForEach(row.children) { child in
                            ProcessRowView(row: child, tint: tint, sparklineFromZero: sparklineFromZero,
                                           isChild: true, isOpen: false, actions: actions, onTap: {})
                        }
                        if row.hiddenChildCount > 0 {
                            Text(LF("%d more", row.hiddenChildCount))
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, minHeight: Self.moreLineHeight,
                                       maxHeight: Self.moreLineHeight, alignment: .leading)
                                .padding(.leading, 5 + 16 + 10)
                        }
                    }
                }
            }
        }
        .frame(height: reservedHeight + expandedHeight, alignment: .top)
    }
}

/// One line of a process list: a group or process row, or (indented) one of an app's helpers.
private struct ProcessRowView: View {
    let row: ProcessRowModel
    let tint: Color
    let sparklineFromZero: Bool
    let isChild: Bool
    let isOpen: Bool
    @ObservedObject var actions: ProcessActionsUI
    let onTap: () -> Void

    @State private var hovering = false

    /// Size of the borderless "…" menu button (measured), reserved while it is not built.
    private static let actionsMenuWidth: CGFloat = 20
    private static let actionsMenuHeight: CGFloat = 14

    var body: some View {
        HStack(spacing: 7) {
            if !isChild {
                // Always 10 pt wide so icons line up whether or not the row expands.
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 10)
                    .opacity(row.isExpandable ? 1 : 0)
                Image(nsImage: ProcessIconCache.icon(for: row.primaryPID))
                    .resizable()
                    .frame(width: 16, height: 16)
            }
            Text(row.name)
                .font(.system(size: isChild ? 10.5 : 11))
                .lineLimit(1)
                .truncationMode(.middle)
            if row.memberCount > 1 {
                Text("· \(row.memberCount)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            if isChild {
                Text(String(row.primaryPID))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            Spacer(minLength: 6)
            if let message = actions.failures[row.id]?.message {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .lineLimit(1)
            } else {
                if row.history.count > 2 {
                    Sparkline(values: row.history, color: tint, filled: false, fromZero: sparklineFromZero)
                        .frame(width: 40, height: 12)
                }
                Text(row.value)
                    .font(.system(size: isChild ? 10.5 : 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 58, alignment: .trailing)
            }
            if let subject = row.subject {
                // The "…" menu exists only while the row is hovered: SwiftUI builds a Menu's items
                // when it renders, which would ask the planner about every row on every tick.
                // The placeholder keeps the row's layout the same.
                Group {
                    if hovering {
                        Menu {
                            ProcessActionMenuItems(subject: subject, rowID: row.id, actions: actions)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 14)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(L("More actions"))
                    } else {
                        Color.clear
                    }
                }
                .frame(width: Self.actionsMenuWidth, height: Self.actionsMenuHeight)
            }
        }
        .padding(.horizontal, 5)
        .padding(.leading, isChild ? 16 : 0)
        .background(alignment: .leading) {
            if !isChild {
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(tint.opacity(0.12))
                        .frame(width: geo.size.width * CGFloat(min(1, max(0, row.fraction))))
                }
            }
        }
        .frame(height: isChild ? ProcessList.childRowHeight : ProcessList.rowHeight)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onTap)
        .contextMenu {
            if let subject = row.subject {
                ProcessActionMenuItems(subject: subject, rowID: row.id, actions: actions)
            }
        }
    }
}

/// App icons for process IDs. Helper processes resolve to their parent .app bundle.
@MainActor
enum ProcessIconCache {
    private static var cache: [Int32: NSImage] = [:]
    private static var bundleCache: [String: NSImage] = [:]
    static let fallback: NSImage = NSWorkspace.shared.icon(for: .unixExecutable)
    /// Marketing renders only: the icon for each demo PID. While set, no PID or bundle path is
    /// looked up on this Mac; `fixedBundleIcons` and the generic app icon stand in for bundles.
    static var fixedIcons: [Int32: NSImage]?
    static var fixedBundleIcons: [String: NSImage] = [:]
    static let genericAppIcon: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)

    /// The Finder icon of a bundle path, fetched once per path.
    static func icon(forBundle path: String) -> NSImage {
        if fixedIcons != nil { return fixedBundleIcons[path] ?? genericAppIcon }
        if let cached = bundleCache[path] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        if bundleCache.count > 200 { bundleCache.removeAll() }
        bundleCache[path] = icon
        return icon
    }

    static func icon(for pid: Int32) -> NSImage {
        if let fixedIcons { return fixedIcons[pid] ?? fallback }
        if let cached = cache[pid] { return cached }
        let icon = resolve(pid) ?? fallback
        if cache.count > 400 { cache.removeAll() }
        cache[pid] = icon
        return icon
    }

    private static func resolve(_ pid: Int32) -> NSImage? {
        if let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon {
            return icon
        }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        // Outermost .app so helpers show their app's icon.
        guard let appPath = ProcessAppResolver.outermostBundle(forExecutable: String(cString: buffer)) else { return nil }
        return NSWorkspace.shared.icon(forFile: appPath)
    }
}

/// Writes a string to the pasteboard and flips `isCopied` on for 1.4 s. A later copy restarts the
/// window, and an earlier timer never clears a newer "Copied".
@MainActor
final class CopyFeedback: ObservableObject {
    @Published private(set) var isCopied = false
    private var reset: Task<Void, Never>?

    func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        isCopied = true
        reset?.cancel()
        reset = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            self?.isCopied = false
        }
    }

    deinit { reset?.cancel() }
}

/// The "Copied" capsule shown in place of a value after a copy.
struct CopiedCapsule: View {
    var body: some View {
        Text(L("Copied"))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            .lineLimit(1)
    }
}

/// Label on the left, value on the right; for lists of facts (IP, SSID, health...).
/// With `copyValue`, the whole row is a button that copies it.
struct FactRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary
    var copyValue: String? = nil
    @StateObject private var feedback = CopyFeedback()
    @State private var hovering = false

    var body: some View {
        if let copyValue {
            Button { feedback.copy(copyValue) } label: { copyableRow }
                .buttonStyle(.plain)
                .help(L("Click to copy"))
                .onHover { inside in
                    guard inside != hovering else { return }
                    hovering = inside
                    if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
                .onDisappear {
                    if hovering { hovering = false; NSCursor.pop() }
                }
        } else {
            HStack {
                Text(L(label))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(L(value))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
    }

    /// Copyable values are data (SSID, IP addresses), so the value is shown verbatim, never translated.
    private var copyableRow: some View {
        HStack {
            Text(L(label))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if feedback.isCopied {
                CopiedCapsule()
            } else {
                Text(verbatim: value)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Wi-Fi name access

/// macOS only reveals the Wi-Fi network name to apps with Location access.
/// This asks for it on demand from the Network popover.
@MainActor
final class WiFiNameAccess: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = WiFiNameAccess()

    @Published private(set) var status: CLAuthorizationStatus
    private let manager = CLLocationManager()

    override init() {
        status = manager.authorizationStatus
        super.init()
        manager.delegate = self
    }

    var isDenied: Bool { status == .denied || status == .restricted }

    func request() {
        if isDenied {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                NSWorkspace.shared.open(url)
            }
        } else {
            manager.requestWhenInUseAuthorization()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let newStatus = manager.authorizationStatus
        Task { @MainActor in self.status = newStatus }
    }
}
#endif
