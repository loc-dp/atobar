import Foundation
import XCTest
import AtoCore
import AtoDemo
@testable import MenuUI
import SettingsKit
import TimeWeatherKit

/// Text that reaches the screen through `L(variable)` is invisible to `Scripts/check-strings.py`,
/// which only sees `L("literal")`. These tests hold the vi bundle to every such key.
final class VietnameseStringsTests: XCTestCase {
    private static let vi: [String: String] = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Bundle/Localization/vi.lproj/Localizable.strings")
        return (NSDictionary(contentsOf: url) as? [String: String]) ?? [:]
    }()

    private func assertTranslated(_ keys: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(Self.vi.isEmpty, "vi.lproj/Localizable.strings did not load", file: file, line: line)
        for key in keys {
            XCTAssertNotNil(Self.vi[key], "no Vietnamese for \"\(key)\"", file: file, line: line)
        }
    }

    /// As the owner reads them.
    func testBatteryWordingInVietnamese() {
        let wanted: [String: String] = [
            "Top Up is waiting: %@": "Đang chờ để sạc đầy: %@",
            "Discharge is waiting: %@": "Đang chờ để xả pin: %@",
            "Calibration is waiting: %@": "Đang chờ để hiệu chuẩn: %@",
            "Paused: battery is hot": "Đã tạm dừng sạc: pin nóng",
            "Limit not confirmed": "Chưa xác nhận được giới hạn",
            "Amber": "Cam",
            "macOS Optimized Battery Charging holds the battery until %@": "Sạc pin tối ưu của macOS đang giữ pin đến %@",
            "macOS Optimized Battery Charging holds the battery": "Sạc pin tối ưu của macOS đang giữ pin",
            "Turn Off Optimized Charging": "Tắt sạc pin tối ưu",
            "Top Up charges now.": "Sạc đầy sẽ sạc ngay.",
            "macOS did not turn on Optimized Battery Charging. Turn it on in System Settings › Battery.":
                "macOS không bật được Sạc pin tối ưu. Hãy bật trong Cài đặt hệ thống › Pin.",
            "This Mac can pause charging from %d%% up. Below that, “Disconnect power when hot”, under Advanced, runs it on the battery until it cools down or has lost %d points, never below %d%%.":
                "Máy Mac này chỉ tạm dừng sạc được khi pin từ %d%% trở lên. Dưới mức đó, “Ngắt nguồn khi nóng” trong mục Nâng cao cho máy chạy bằng pin đến khi pin nguội hoặc đã giảm %d điểm phần trăm, không bao giờ dưới %d%%.",
            "Let macOS optimize charging": "Để macOS tối ưu việc sạc",
            "macOS holds the battery at 80% when it expects you to stay plugged in. With an AtoBar limit you can leave this off.":
                "macOS giữ pin ở mức 80% khi dự đoán bạn sẽ cắm sạc lâu. Với giới hạn của AtoBar, bạn có thể để tắt.",
            "macOS did not turn off Optimized Battery Charging. Turn it off in System Settings › Battery.":
                "macOS không tắt được Sạc pin tối ưu. Hãy tắt trong Cài đặt hệ thống › Pin.",
            "macOS did not let AtoBar charge now. If the battery does not charge, turn off Optimized Battery Charging in System Settings › Battery.":
                "macOS không cho AtoBar sạc ngay. Nếu pin không sạc, hãy tắt Sạc pin tối ưu trong Cài đặt hệ thống › Pin.",
            "Top Up charges now. To stop this, turn off Optimized Battery Charging in System Settings › Battery.":
                "Sạc đầy sẽ sạc ngay. Để tắt việc giữ pin này, hãy tắt Sạc pin tối ưu trong Cài đặt hệ thống › Pin."
        ]
        for (key, value) in wanted { XCTAssertEqual(Self.vi[key], value, key) }
        let question = "It charges to 100%%, runs down to %d%%, charges to 100%% again, waits an hour, then returns to your limit. This takes about 8 hours or more. Keep the charger connected."
        XCTAssertTrue(Self.vi[question]?.contains("từ 8 giờ trở lên") == true)
        XCTAssertNotNil(Self.vi["The battery helper did not start."])
    }

    /// The Power Flow rows reach the screen through `L(variable)`.
    func testPowerFlowRowsAreTranslated() {
        let flows = [
            PowerFlow(adapterWatts: 30, batteryWatts: 18, rails: []),
            PowerFlow(adapterWatts: 0, batteryWatts: -9, isAdapterPaused: true, rails: []),
            PowerFlow(adapterWatts: nil, batteryWatts: 0, rails: []),
            PowerFlow(adapterWatts: 5, batteryWatts: nil, rails: [
                PowerFlow.Rail(kind: .gpu, watts: 1), PowerFlow.Rail(kind: .cpu, watts: 1),
                PowerFlow.Rail(kind: .neuralEngine, watts: 1), PowerFlow.Rail(kind: .memory, watts: 1)
            ])
        ]
        assertTranslated(flows.flatMap(PowerFlowLogic.rows).map(\.title) + ["Power Flow"])
        XCTAssertEqual(Self.vi["Power Flow"], "Luồng điện")
        XCTAssertEqual(Self.vi["Adapter (paused by AtoBar)"], "Bộ sạc (AtoBar đang tạm ngắt)")
    }

    func testMoonPhasesAreTranslated() {
        XCTAssertEqual(AstronomyCalculator.moonPhaseNames.count, 8)
        assertTranslated(AstronomyCalculator.moonPhaseNames)
    }

    func testEveryPhaseTheCalculatorReturnsIsAListedName() {
        let utc = TimeZone(identifier: "UTC")!
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let names = Set((0..<30).map { day in
            AstronomyCalculator.calculate(
                date: start.addingTimeInterval(Double(day) * 86_400), latitude: 21, longitude: 105, timeZone: utc
            ).moonPhaseName
        })
        XCTAssertTrue(names.isSubset(of: Set(AstronomyCalculator.moonPhaseNames)), "\(names)")
    }

    @MainActor
    func testWeatherConditionsAreTranslated() {
        let labels = Set((-1...100).map { WeatherService.mapWMO($0).label })
        assertTranslated(labels.sorted() + [WeatherSnapshot().conditionText])
    }

    func testDefaultRuleNamesAreTranslated() {
        assertTranslated(AppSettings.defaultRules().map(\.name))
    }

    func testInstallerErrorsTheUserCanMeetAreTranslated() {
        assertTranslated([
            FanHelperInstallerError.bundledHelperMissing, .helperChanged, .batteryNotRestored
        ].map(\.description))
    }

    func testPopoverLabelsShownThroughLAreTranslated() {
        assertTranslated(["Swap"])
    }

    func testChargingCardTextIsTranslated() {
        assertTranslated([
            "Charging (card title)", "Enable", "Cancel", "Top Up", "Discharge", "Calibrate…", "Stop",
            "MagSafe light", "System", "Off", "Green", "Amber", "Automatic",
            "Amber while charging, green while holding, off while discharging."
        ])
    }

    func testRunOnChargerTextIsTranslated() {
        assertTranslated([
            "Run on the charger", "Running on the charger at %d%%",
            "Holds the battery where it is, or at the next level macOS offers above it, so the Mac runs on the charger. The limit and Sailing wait while it is on.",
            "Holds the battery where it is so the Mac runs on the charger. The limit and Sailing wait while it is on.",
            "Choose another option to change them.",
            "Run on the charger needs it too.", "Run on the charger needs the AtoBar helper."
        ])
        XCTAssertEqual(Self.vi["Run on the charger"], "Chạy bằng bộ sạc")
        XCTAssertEqual(Self.vi["Running on the charger at %d%%"], "Đang chạy bằng bộ sạc ở %d%%")
        XCTAssertTrue(
            Self.vi["Holds the battery where it is, or at the next level macOS offers above it, so the Mac runs on the charger. The limit and Sailing wait while it is on."]?
                .contains("từ bộ sạc") == true
        )
    }

    /// The Power item's value picker reaches the screen through `SettingsNames.name`, i.e. `L(variable)`.
    func testPowerMenubarValueNamesAreTranslated() {
        assertTranslated(PowerMenubarValue.allCases.map { SettingsNames.name($0.rawValue) })
        XCTAssertEqual(Self.vi["Battery power (W)"], "Công suất pin (W)")
        XCTAssertEqual(Self.vi["Percentage and limit"], "Phần trăm và giới hạn")
    }

    func testTheRegroupedBatteryPaneIsTranslated() {
        assertTranslated([
            "When plugged in", "When the limit is reached", "Hold at the limit", "Let it drop, charge again at %d%%",
            "Protection", "Pause charging when hotter than", "Choose a temperature under Protection first.",
            "Automation", "Edit…", "Done", "Advanced", "None", "%d on", "%d on, %d off", "%d of %d"
        ])
        XCTAssertEqual(Self.vi["Let it drop, charge again at %d%%"], "Cho pin giảm, sạc lại khi còn %d%%")
        XCTAssertNotEqual(Self.vi["Automation"], Self.vi["Automatic"], "both are in the pane")
        XCTAssertEqual(Self.vi["Run on the charger"], "Chạy bằng bộ sạc")
    }

    func testSailingHasOneNameInVietnamese() {
        XCTAssertEqual(Self.vi["Sailing"], "Dao động")
        XCTAssertEqual(Self.vi["Sailing %d–%d%%"], "Dao động %d–%d%%")
    }

    /// The demo must use the app's own keys, or the vi screenshots show English the app never shows.
    @MainActor
    func testDemoTextUsesTranslatedKeys() {
        let weather = DemoServices.weather().current
        assertTranslated([weather.conditionText])
        let sensors = DemoTelemetry.snapshot().sensors.sensors.map(\.label)
            .filter { !["CPU", "GPU", "SSD"].contains($0) }
        assertTranslated(sensors)
    }

    func testDefaultRuleNamesDisplayTranslatedButCustomNamesStay() {
        let translate: (String) -> String = { "vi:" + $0 }
        for rule in AppSettings.defaultRules() {
            XCTAssertEqual(rule.displayName(translate: translate), "vi:" + rule.name)
        }
        let custom = RuleDefinition(name: "My GPU alarm", metric: .cpuUsage, op: .above)
        XCTAssertEqual(custom.displayName(translate: translate), "My GPU alarm")
    }

    func testForecastDayIsDayFirstInVietnamese() {
        let day = DailyForecast(id: "2026-12-10", dayLabel: "12-10", highCelsius: 27, lowCelsius: 19, weatherCode: 2, precipChancePercent: 10)
        XCTAssertEqual(day.localizedDayLabel(locale: Locale(identifier: "vi_VN")), "10/12")
        XCTAssertEqual(day.localizedDayLabel(locale: Locale(identifier: "vi")), "10/12")
        XCTAssertEqual(day.localizedDayLabel(locale: Locale(identifier: "en_US")), "12/10")
    }

    func testForecastDayFallsBackToTheRawLabel() {
        let day = DailyForecast(id: "tomorrow", dayLabel: "12-11", highCelsius: 1, lowCelsius: 0, weatherCode: 0, precipChancePercent: 0)
        XCTAssertEqual(day.localizedDayLabel(locale: Locale(identifier: "vi")), "12-11")
    }
}

final class DemoCalendarTitleTests: XCTestCase {
    func testEnglishTitlesAreUnchanged() {
        XCTAssertEqual(DemoServices.events(language: "en").map(\.title),
                       ["Design review", "Lunch with the team", "Release planning"])
    }

    func testVietnameseRunGetsVietnameseTitlesAtTheSameTimes() {
        let en = DemoServices.events(language: "en")
        let vi = DemoServices.events(language: "vi")
        XCTAssertEqual(vi.map(\.title), ["Review thiết kế", "Ăn trưa cùng nhóm", "Họp kế hoạch phát hành"])
        XCTAssertEqual(vi.map(\.id), en.map(\.id))
        XCTAssertEqual(vi.map(\.startDate), en.map(\.startDate))
        XCTAssertEqual(DemoServices.events(language: "vi"), vi)
    }

    func testOtherLanguagesFallBackToEnglish() {
        XCTAssertEqual(DemoServices.events(language: "fr").map(\.title), DemoServices.events(language: "en").map(\.title))
    }
}
