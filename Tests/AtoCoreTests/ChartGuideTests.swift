import SwiftUI
import XCTest
@testable import MenuUI
@testable import AtoCore

/// The dashed guide line behind the battery chart: whether it is drawn, where its values come from,
/// and that a change in it makes the chart redraw.
final class ChartGuideTests: XCTestCase {
    private func chart(guide: ChartSeries?) -> HistoryChart {
        HistoryChart(
            series: [ChartSeries(id: "battery", values: [50, 60, 70] as [Double], color: .green)],
            maxValue: 100,
            guide: guide
        )
    }

    func testChartsThatDifferOnlyInGuideValuesAreNotEqual() {
        let at80 = ChartSeries(id: "limit", values: [80, 80, 80] as [Double], color: .green)
        let at90 = ChartSeries(id: "limit", values: [90, 90, 90] as [Double], color: .green)
        XCTAssertNotEqual(chart(guide: at80), chart(guide: at90))
        XCTAssertNotEqual(chart(guide: at80), chart(guide: nil))
        XCTAssertEqual(chart(guide: at80), chart(guide: at80))
        XCTAssertEqual(chart(guide: nil), chart(guide: nil))
    }

    func testHasLineNeedsAtLeastOneValue() {
        XCTAssertFalse(ChartGuide.hasLine([]))
        XCTAssertFalse(ChartGuide.hasLine([nil, nil]))
        XCTAssertTrue(ChartGuide.hasLine([nil, 80, 80]))
    }

    func testSeriesIsNilWithoutALine() {
        XCTAssertNil(ChartGuide.series(id: "limit", [nil, nil]))
        XCTAssertEqual(ChartGuide.series(id: "limit", [nil, 80])?.values, [nil, 80])
    }

    func testLiveWindowRepeatsTheCurrentLimitOverTheBatterySeries() {
        // The live limit ring skips ticks without a limit, so it does not line up with the battery
        // series; the current limit is drawn across the whole window instead.
        let recorded: [Double?] = [80, 80]
        XCTAssertEqual(
            ChartGuide.limitLine(persistent: false, recorded: recorded, current: 90, length: 4),
            [90, 90, 90, 90]
        )
        XCTAssertEqual(
            ChartGuide.limitLine(persistent: false, recorded: recorded, current: nil, length: 3),
            [nil, nil, nil]
        )
        XCTAssertFalse(ChartGuide.hasLine(ChartGuide.limitLine(persistent: false, recorded: recorded, current: nil, length: 3)))
        XCTAssertEqual(ChartGuide.limitLine(persistent: false, recorded: recorded, current: 80, length: 0), [])
    }

    func testStoredWindowKeepsTheRecordedColumn() {
        let recorded: [Double?] = [nil, 80, 80, nil, 90]
        // The limit in force now does not rewrite what was recorded.
        XCTAssertEqual(ChartGuide.limitLine(persistent: true, recorded: recorded, current: 70, length: 5), recorded)
        XCTAssertEqual(ChartGuide.limitLine(persistent: true, recorded: recorded, current: nil, length: 5), recorded)
        XCTAssertFalse(ChartGuide.hasLine(ChartGuide.limitLine(persistent: true, recorded: [nil, nil], current: 80, length: 2)))
    }

    func testBatteryChartExportsTheChargeLimit() {
        XCTAssertEqual(PowerLogic.batteryChartMetrics, [.batteryPercent, .onAC, .chargeLimit])
    }
}
