import CoreGraphics
import Foundation
import SettingsKit

/// Sizes the HUD draws with for one text size. `medium` equals the HUD's original look.
public struct HUDMetrics: Equatable, Sendable {
    public var valueFontSize: CGFloat
    public var symbolFontSize: CGFloat
    /// Height of a card without sparklines in the horizontal layout.
    public var barHeight: CGFloat
    public var sparklineHeight: CGFloat
    public var sparklineWidth: CGFloat

    public static func metrics(for size: HUDTextSize) -> HUDMetrics {
        switch size {
        case .small:
            return HUDMetrics(valueFontSize: 11, symbolFontSize: 10, barHeight: 38, sparklineHeight: 12, sparklineWidth: 44)
        case .medium:
            return HUDMetrics(valueFontSize: 13, symbolFontSize: 12, barHeight: 44, sparklineHeight: 14, sparklineWidth: 52)
        case .large:
            return HUDMetrics(valueFontSize: 17, symbolFontSize: 15, barHeight: 54, sparklineHeight: 18, sparklineWidth: 64)
        }
    }
}

/// Which tile a click landed on, from the tiles' frames in the card's own coordinates.
public enum HUDHitTest {
    /// `slop` widens every frame, so a click in the gap between two tiles still picks the nearer
    /// one. A click outside every widened frame (the card's margin) picks none.
    public static func tile(at point: CGPoint, frames: [HUDTile: CGRect], slop: CGFloat = 7) -> HUDTile? {
        var best: (tile: HUDTile, distance: CGFloat)?
        for (tile, frame) in frames {
            let widened = frame.insetBy(dx: -slop, dy: -slop)
            guard widened.contains(point) else { continue }
            // Distance from the point to the tile's centre decides when widened frames overlap.
            let distance = hypot(point.x - frame.midX, point.y - frame.midY)
            if let current = best, current.distance <= distance { continue }
            best = (tile, distance)
        }
        return best?.tile
    }
}

/// Tells a click from a drag for a press on the HUD. Points are in the view's own coordinates.
public struct HUDPressTracker: Equatable, Sendable {
    /// Movement beyond this many points, in either direction, makes the press a drag.
    public static let dragThreshold: CGFloat = 3

    private var start: CGPoint?
    private var dragging = false

    public init() {}

    /// A new press; forgets any earlier one.
    public mutating func down(at point: CGPoint) {
        start = point
        dragging = false
    }

    /// The pointer moved with the button held. True exactly once per press: when the movement
    /// first exceeds the threshold, which is when the window drag should start.
    public mutating func moved(to point: CGPoint) -> Bool {
        guard let start, !dragging else { return false }
        guard abs(point.x - start.x) > Self.dragThreshold || abs(point.y - start.y) > Self.dragThreshold else {
            return false
        }
        dragging = true
        return true
    }

    /// The button was released. Returns where the click was, or nil when the press became a drag,
    /// had no start, or ended outside `bounds`.
    public mutating func up(at point: CGPoint, in bounds: CGRect) -> CGPoint? {
        defer { start = nil; dragging = false }
        guard start != nil, !dragging, bounds.contains(point) else { return nil }
        return point
    }
}

/// The history each tile's sparkline draws, and how it maps onto the sparkline's box.
public extension HUDTile {
    /// The recent per-sample series of this tile, read from the history the app already keeps.
    func sparklineSeries(from history: HistoryStore) -> [Double] {
        switch self {
        case .cpu: return history.cpu.values(.minute)
        case .gpu: return history.gpu.values(.minute)
        case .memory: return history.memory.values(.minute)
        case .temperature: return history.temperature.values(.minute)
        case .network: return history.netDown.values(.minute)
        case .power: return history.systemPower.values(.minute)
        }
    }

    /// The value range the sparkline spans: percentages use 0...100 so a line reads the same as
    /// the value; other tiles fit their own recent data.
    func sparklineBounds(for values: [Double]) -> ClosedRange<Double> {
        switch self {
        case .cpu, .gpu, .memory:
            return 0...100
        case .network:
            return 0...max(values.max() ?? 0, 1)
        case .temperature, .power:
            guard let low = values.min(), let high = values.max() else { return 0...1 }
            return low...high
        }
    }
}

/// Turns a series into points in the unit square, x from 0 (oldest) to 1 (newest) and y from 0
/// (top, the range's high end) to 1 (bottom, its low end), ready to scale into a view.
public enum HUDSparkline {
    public static func points(values: [Double], bounds: ClosedRange<Double>) -> [CGPoint] {
        let finite = values.filter(\.isFinite)
        guard finite.count >= 2 else { return [] }
        let span = bounds.upperBound - bounds.lowerBound
        let lastIndex = Double(finite.count - 1)
        return finite.enumerated().map { index, value in
            let x = Double(index) / lastIndex
            // A flat range draws a line through the middle.
            let level = span > 0 ? min(max((value - bounds.lowerBound) / span, 0), 1) : 0.5
            return CGPoint(x: x, y: 1 - level)
        }
    }
}
