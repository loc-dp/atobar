import Foundation
import SettingsKit
import AtoCore
#if os(macOS)
import SwiftUI

public struct FanCurveEditorView: View {
    @Binding public var points: [FanCurvePoint]
    /// Labels show this unit; the points themselves stay in Celsius.
    public var temperatureUnit: TemperatureUnit
    /// Live reading of the sensor the rule follows, in Celsius. Draws a dashed vertical line.
    public var currentTemperatureCelsius: Double?
    /// Live fan speed, printed beside the dashed line.
    public var currentRPM: Double?

    private let minTemp: Double = 30
    private let maxTemp: Double = 100
    /// Gridlines every 10 C; the labels sit on every second one.
    private let temperatureGrid: [Double] = Array(stride(from: 30.0, through: 100.0, by: 10.0))
    private let percentGrid: [Double] = [0, 25, 50, 75, 100]
    /// Room around the plot for the axis labels.
    private let leftInset: CGFloat = 34
    private let bottomInset: CGFloat = 20
    private let topInset: CGFloat = 14
    private let rightInset: CGFloat = 8

    public init(
        points: Binding<[FanCurvePoint]>,
        temperatureUnit: TemperatureUnit = .celsius,
        currentTemperatureCelsius: Double? = nil,
        currentRPM: Double? = nil
    ) {
        self._points = points
        self.temperatureUnit = temperatureUnit
        self.currentTemperatureCelsius = currentTemperatureCelsius
        self.currentRPM = currentRPM
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Custom Fan Curve").font(.caption.bold())
                Spacer()
                Button("+ Point") {
                    points.append(FanCurvePoint(temperatureCelsius: 70, rpmPercent: 60))
                    points.sort { $0.temperatureCelsius < $1.temperatureCelsius }
                }
                .font(.caption2)
            }

            GeometryReader { outer in
                let plot = CGSize(
                    width: max(1, outer.size.width - leftInset - rightInset),
                    height: max(1, outer.size.height - topInset - bottomInset)
                )
                ZStack(alignment: .topLeading) {
                    axisLabels(plot: plot)
                    plotArea(size: plot)
                        .frame(width: plot.width, height: plot.height)
                        .offset(x: leftInset, y: topInset)
                }
            }
            .frame(height: 150)

            ForEach($points) { $point in
                HStack {
                    Text("\(StatUnitFormatter.formatTemperature(point.temperatureCelsius, unit: temperatureUnit)) → \(Int(point.rpmPercent))%")
                        .font(.caption2)
                        .monospacedDigit()
                    Slider(value: $point.rpmPercent, in: 0...100, step: 5)
                    if points.count > 2 {
                        Button("×") {
                            let removedID = point.id
                            points.removeAll { $0.id == removedID }
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private func plotArea(size: CGSize) -> some View {
        let sorted = points.sorted { $0.temperatureCelsius < $1.temperatureCelsius }
        return ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.08))

            // Gridlines.
            Path { path in
                for t in temperatureGrid {
                    let x = xPosition(t, width: size.width)
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                for p in percentGrid {
                    let y = yPosition(p, height: size.height)
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            }
            .stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)

            Path { path in
                guard sorted.count > 1 else { return }
                for (i, pt) in sorted.enumerated() {
                    let pos = pointPosition(pt, in: size)
                    if i == 0 { path.move(to: pos) }
                    else { path.addLine(to: pos) }
                }
            }
            .stroke(Color.accentColor, lineWidth: 2)

            if let current = currentTemperatureCelsius, current >= minTemp, current <= maxTemp {
                let x = xPosition(current, width: size.width)
                Path { path in
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                .stroke(Color.orange, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }

            ForEach($points) { $point in
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 12, height: 12)
                    .position(pointPosition(point, in: size))
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let temp = minTemp + (Double(value.location.x / max(1, size.width)) * (maxTemp - minTemp))
                                let rpm = 100.0 - (Double(value.location.y / max(1, size.height)) * 100.0)
                                point.temperatureCelsius = min(maxTemp, max(minTemp, temp.rounded()))
                                point.rpmPercent = min(100, max(0, rpm.rounded()))
                            }
                    )
            }
        }
    }

    /// Axis labels outside the plot, plus the live readout above the dashed line.
    @ViewBuilder
    private func axisLabels(plot: CGSize) -> some View {
        ForEach(Array(temperatureGrid.enumerated()).filter { $0.offset % 2 == 0 }, id: \.element) { _, t in
            Text(String(format: "%.0f", temperatureUnit.fromCelsius(t)) + temperatureUnit.symbol)
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.secondary)
                .position(x: leftInset + xPosition(t, width: plot.width), y: topInset + plot.height + bottomInset / 2 + 2)
        }
        ForEach([0.0, 50.0, 100.0], id: \.self) { p in
            Text("\(Int(p))%")
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: leftInset - 4, alignment: .trailing)
                .position(x: (leftInset - 4) / 2, y: topInset + yPosition(p, height: plot.height))
        }
        if let current = currentTemperatureCelsius, current >= minTemp, current <= maxTemp {
            let text = StatUnitFormatter.formatTemperature(current, unit: temperatureUnit)
                + (currentRPM.map { " · \(Int($0.rounded())) rpm" } ?? "")
            let labelWidth: CGFloat = currentRPM == nil ? 50 : 110
            let x = leftInset + xPosition(current, width: plot.width)
            Text(text)
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.orange)
                .lineLimit(1)
                .frame(width: labelWidth)
                .position(
                    x: min(leftInset + plot.width - labelWidth / 2 + rightInset, max(leftInset + labelWidth / 2, x)),
                    y: topInset / 2
                )
        }
    }

    private func xPosition(_ celsius: Double, width: CGFloat) -> CGFloat {
        CGFloat(min(1, max(0, (celsius - minTemp) / (maxTemp - minTemp)))) * width
    }

    private func yPosition(_ percent: Double, height: CGFloat) -> CGFloat {
        height - CGFloat(min(1, max(0, percent / 100.0))) * height
    }

    private func pointPosition(_ pt: FanCurvePoint, in size: CGSize) -> CGPoint {
        CGPoint(x: xPosition(pt.temperatureCelsius, width: size.width), y: yPosition(pt.rpmPercent, height: size.height))
    }
}
#endif
