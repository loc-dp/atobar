import Foundation
#if os(macOS)
import SwiftUI

/// The values the slider stops at, in ascending order.
enum ChargeLimitSteps {
    /// A tie goes to the lower one.
    static func nearest(to percent: Double, in choices: [Int]) -> Int? {
        choices.min { abs(Double($0) - percent) < abs(Double($1) - percent) }
    }

    static func next(after limit: Int, by offset: Int, in choices: [Int]) -> Int {
        guard let current = nearest(to: Double(limit), in: choices), let index = choices.firstIndex(of: current) else {
            return limit
        }
        return choices[min(max(index + offset, 0), choices.count - 1)]
    }
}

/// The limit the user has just set, until the state has it. The thumb must not jump back to an older state,
/// but has to follow a change made elsewhere.
struct PendingLimit: Equatable {
    private(set) var value: Int?
    /// What the state may still show on its way to `value`.
    private var older: Set<Int> = []

    func shown(_ current: Int) -> Int { value ?? current }

    /// False when there is nothing to send.
    mutating func send(_ limit: Int, current: Int) -> Bool {
        guard limit != shown(current) else { return false }
        older.insert(current)
        if let value { older.insert(value) }
        older.remove(limit)
        value = limit
        return true
    }

    mutating func stateChanged(to limit: Int) {
        if !older.contains(limit) { forget() }
    }

    /// The state has the last word when no answer comes.
    mutating func forget() { self = PendingLimit() }
}

/// The charge limit on the battery's own scale: the bar is the battery from 0 to 100% and the thumb is the
/// limit, which stops only where this Mac accepts one. A system slider has no room for the battery behind it.
struct ChargeLimitSlider: View {
    let limit: Int
    let choices: [Int]
    let percent: Int?
    let tint: Color
    let onChange: (Int) -> Void
    @State private var pending = PendingLimit()
    @GestureState private var dragged: Int?

    private static let thumb = CGSize(width: 8, height: 16)
    private static let barHeight: CGFloat = 6
    /// With more choices than this, dots for all of them would make a line.
    private static let mostStops = 10
    /// How long the state may take to follow.
    private static let patience: UInt64 = 2_000_000_000

    private var shown: Int { dragged ?? pending.shown(limit) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Limit").font(.system(size: 11, weight: .medium))
                Spacer()
                Text(verbatim: "\(shown)%")
                    .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
            }
            GeometryReader { geo in
                bar(width: geo.size.width)
            }
            .frame(height: Self.thumb.height)
            .contentShape(Rectangle())
            .contentShape(.focusEffect, Capsule())
            .keyboardFocusable()
            .onMoveCommand { direction in
                switch direction {
                case .left, .down: move(by: -1)
                case .right, .up: move(by: 1)
                @unknown default: break
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Charge limit")
        .accessibilityValue(Text(verbatim: "\(shown)%"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(by: 1)
            case .decrement: move(by: -1)
            @unknown default: break
            }
        }
        .onChange(of: limit) { pending.stateChanged(to: $0) }
        .task(id: pending) {
            guard pending.value != nil else { return }
            try? await Task.sleep(nanoseconds: Self.patience)
            if !Task.isCancelled { pending.forget() }
        }
    }

    private func bar(width: CGFloat) -> some View {
        // The thumb stays inside the bar at 100%.
        let travel = max(1, width - Self.thumb.width)
        let x = { (percent: Int) in CGFloat(percent) / 100 * travel }
        return ZStack(alignment: .leading) {
            CapacityBar(fraction: Double(percent ?? 0) / 100, color: tint, height: Self.barHeight)
            if choices.count <= Self.mostStops {
                ForEach(choices, id: \.self) { choice in
                    Circle()
                        .fill(Color.primary.opacity(0.3))
                        .frame(width: 2, height: 2)
                        .offset(x: x(choice) + (Self.thumb.width - 2) / 2)
                }
            }
            RoundedRectangle(cornerRadius: Self.thumb.width / 2)
                .fill(Color.white)
                .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                .frame(width: Self.thumb.width, height: Self.thumb.height)
                .offset(x: x(shown))
        }
        .frame(height: Self.thumb.height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($dragged) { value, dragged, _ in dragged = choice(at: value.location.x, travel) }
                .onEnded { value in choice(at: value.location.x, travel).map(send) }
        )
    }

    private func choice(at x: CGFloat, _ travel: CGFloat) -> Int? {
        ChargeLimitSteps.nearest(to: Double((x - Self.thumb.width / 2) / travel) * 100, in: choices)
    }

    private func move(by offset: Int) {
        send(ChargeLimitSteps.next(after: shown, by: offset, in: choices))
    }

    private func send(_ value: Int) {
        if pending.send(value, current: limit) { onChange(value) }
    }
}

private extension View {
    /// Like the system's controls: only with keyboard navigation turned on. Otherwise it would take the focus
    /// as soon as the popover opens.
    @ViewBuilder func keyboardFocusable() -> some View {
        if #available(macOS 14, *) {
            focusable(interactions: .activate)
        } else {
            focusable()
        }
    }
}
#endif
