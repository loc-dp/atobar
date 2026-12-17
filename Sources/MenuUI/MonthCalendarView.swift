import Foundation
import SettingsKit
import TimeWeatherKit
#if os(macOS)
import SwiftUI

public struct MonthCalendarView: View {
    public let firstDayOfWeek: Int
    public let showWeekNumbers: Bool
    public let events: [CalendarEventItem]
    @Binding public var selectedDate: Date
    @State private var displayedMonth: Date = AppClock.now

    public init(
        firstDayOfWeek: Int,
        showWeekNumbers: Bool,
        events: [CalendarEventItem],
        selectedDate: Binding<Date>
    ) {
        self.firstDayOfWeek = firstDayOfWeek
        self.showWeekNumbers = showWeekNumbers
        self.events = events
        self._selectedDate = selectedDate
    }

    public var body: some View {
        let rows = CalendarGridGenerator.generateMonth(for: displayedMonth, firstWeekday: firstDayOfWeek)
        let headers = CalendarGridGenerator.weekdayHeaders(firstWeekday: firstDayOfWeek)

        VStack(spacing: 6) {
            HStack {
                Text(monthTitle(displayedMonth)).font(.caption.bold())
                Spacer()
                Button(action: { shiftMonth(-1) }) {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless)
                Button("Today") {
                    displayedMonth = AppClock.now
                    selectedDate = AppClock.now
                }
                .font(.caption2)
                .buttonStyle(.borderless)
                Button(action: { shiftMonth(1) }) {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.borderless)
            }

            HStack(spacing: 2) {
                if showWeekNumbers {
                    Text("Wk")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(width: 22)
                }
                ForEach(headers, id: \.self) { h in
                    Text(h)
                        .font(.caption2.bold())
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }

            ForEach(rows) { row in
                HStack(spacing: 2) {
                    if showWeekNumbers {
                        Text("\(row.weekNumber)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .frame(width: 22)
                    }
                    ForEach(row.days) { cell in
                        let hasEvent = events.contains { Calendar.current.isDate($0.startDate, inSameDayAs: cell.date) }
                        let isSelected = Calendar.current.isDate(cell.date, inSameDayAs: selectedDate)
                        Button(action: { selectedDate = cell.date }) {
                            VStack(spacing: 1) {
                                Text("\(cell.dayNumber)")
                                    .font(.caption2)
                                    .fontWeight(cell.isToday ? .bold : .regular)
                                    .foregroundColor(
                                        cell.isToday ? .white : (cell.isCurrentMonth ? .primary : .secondary.opacity(0.5))
                                    )
                                Circle()
                                    .fill(hasEvent ? Color.accentColor : Color.clear)
                                    .frame(width: 3, height: 3)
                            }
                            .frame(maxWidth: .infinity, minHeight: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(cell.isToday ? Color.accentColor : (isSelected ? Color.secondary.opacity(0.2) : Color.clear))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        .cornerRadius(8)
    }

    private func shiftMonth(_ delta: Int) {
        if let next = Calendar.current.date(byAdding: .month, value: delta, to: displayedMonth) {
            displayedMonth = next
        }
    }

    private func monthTitle(_ date: Date) -> String {
        DateFormatCache.string(from: date, format: "MMMM yyyy")
    }
}
#endif
