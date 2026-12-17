import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import SwiftUI

/// What the HUD shows right now. The controller feeds it the tile texts and assigns a property
/// only when its value differs, so the SwiftUI view re-renders only when the card would change.
@MainActor
final class HUDViewModel: ObservableObject {
    @Published var tiles: [HUDTile] = []
    /// The text of each tile in `tiles`.
    @Published var values: [HUDTile: String] = [:]
    @Published var opacity: Double = HUDPreferences().opacity
    @Published var layout: HUDLayout = HUDPreferences().layout
    @Published var textSize: HUDTextSize = HUDPreferences().textSize
    @Published var showsSparklines = HUDPreferences().showSparklines
    /// The recent history of each tile; empty while sparklines are off.
    @Published var series: [HUDTile: [Double]] = [:]
    /// Each tile's frame in the card, for finding the tile under a click. Not published: the
    /// card does not need to re-render when it is measured.
    var tileFrames: [HUDTile: CGRect] = [:]
    /// True while sampling is reduced or stopped: the values are not live.
    @Published var isStale = false
}

extension HUDTile {
    var symbolName: String {
        switch self {
        case .cpu: return "cpu"
        case .gpu: return "display"
        case .memory: return "memorychip"
        case .temperature: return "thermometer.medium"
        case .network: return "arrow.up.arrow.down"
        case .power: return "bolt.fill"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return "Memory"
        case .temperature: return "Temperature"
        case .network: return "Network"
        case .power: return "Power"
        }
    }

    /// The widest value the tile shows. The card sizes to this, so it keeps its width as values change.
    var widthTemplate: String {
        switch self {
        case .cpu, .gpu, .memory: return "100%"
        case .temperature: return "888°C"
        case .network: return "↓ 888MB ↑ 888MB"
        case .power: return "188.8 W"
        }
    }
}

extension HUDLayout {
    var title: LocalizedStringKey {
        switch self {
        case .horizontal: return "Horizontal"
        case .vertical: return "Vertical"
        }
    }
}

extension HUDTextSize {
    var title: LocalizedStringKey {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        }
    }
}

/// The tile frames, collected in the card's coordinate space.
private struct HUDTileFramesKey: PreferenceKey {
    static var defaultValue: [HUDTile: CGRect] = [:]
    static func reduce(value: inout [HUDTile: CGRect], nextValue: () -> [HUDTile: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// A history line for one tile. Drawn from the unit-square points of `HUDSparkline`.
private struct HUDSparklineShape: Shape {
    let points: [CGPoint]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (index, point) in points.enumerated() {
            let p = CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
            if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
}

/// The floating HUD card: one symbol and value per enabled tile, in a row or a column.
struct HUDView: View {
    @ObservedObject var model: HUDViewModel
    private static let space = "HUDCard"

    private var metrics: HUDMetrics { HUDMetrics.metrics(for: model.textSize) }
    private var showsSparklines: Bool { model.showsSparklines }
    private var isVertical: Bool { model.layout == .vertical }

    var body: some View {
        card
            .padding(.horizontal, 14)
            .padding(.vertical, isVertical || showsSparklines ? 10 : 0)
            .frame(minHeight: isVertical ? 0 : metrics.barHeight)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(model.opacity)
            .fixedSize()
            .coordinateSpace(name: Self.space)
            .onPreferenceChange(HUDTileFramesKey.self) { model.tileFrames = $0 }
    }

    @ViewBuilder private var card: some View {
        if isVertical {
            VStack(alignment: .leading, spacing: 8) { tiles }
        } else {
            HStack(spacing: 14) { tiles }
        }
    }

    private var tiles: some View {
        ForEach(model.tiles, id: \.self) { tile in
            tileView(tile)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: HUDTileFramesKey.self,
                            value: [tile: proxy.frame(in: .named(Self.space))]
                        )
                    }
                )
        }
    }

    private func tileView(_ tile: HUDTile) -> some View {
        HStack(spacing: 5) {
            Image(systemName: tile.symbolName)
                .font(.system(size: metrics.symbolFontSize, weight: .semibold))
                .foregroundStyle(.secondary)
                // Rows in a column line their values up.
                .frame(width: isVertical ? metrics.symbolFontSize * 1.5 : nil)
            if isVertical {
                valueText(tile)
                sparkline(tile)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    valueText(tile)
                    sparkline(tile)
                }
            }
        }
    }

    private func valueText(_ tile: HUDTile) -> some View {
        let value = model.values[tile] ?? "–"
        // The hidden template fixes the width; the real value is drawn over it.
        return Text(tile.widthTemplate)
            .hidden()
            .overlay(alignment: .leading) {
                Text(value)
                    .lineLimit(1)
                    .fixedSize()
                    .opacity(model.isStale ? 0.5 : 1)
            }
            .font(.system(size: metrics.valueFontSize, weight: .medium, design: .rounded))
            .monospacedDigit()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(tile.title))
            .accessibilityValue(Text(value))
    }

    @ViewBuilder private func sparkline(_ tile: HUDTile) -> some View {
        if showsSparklines {
            let values = model.series[tile] ?? []
            let points = HUDSparkline.points(values: values, bounds: tile.sparklineBounds(for: values))
            HUDSparklineShape(points: points)
                .stroke(.secondary, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                .frame(width: metrics.sparklineWidth, height: metrics.sparklineHeight)
                .opacity(model.isStale ? 0.5 : 1)
                .accessibilityHidden(true)
        }
    }
}
#endif
