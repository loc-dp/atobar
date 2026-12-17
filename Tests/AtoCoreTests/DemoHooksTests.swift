import Foundation
import XCTest
import SettingsKit
import TimeWeatherKit
@testable import AtoCore

@MainActor
final class DemoHooksTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeCoordinator() -> TelemetryCoordinator {
        let store = SettingsStore(fileURL: tempDir.appendingPathComponent("config.json"))
        return TelemetryCoordinator(settingsStore: store, historyStore: nil)
    }

    /// `count` distinct values per series so a wrong series or wrong slice shows up.
    private func histories(count: Int) -> DemoHistories {
        func series(_ offset: Double) -> [Double] { (0..<count).map { offset + Double($0) } }
        return DemoHistories(
            cpu: series(0), gpu: series(1000), memory: series(2000), memoryUsed: series(3000),
            diskRead: series(4000), diskWrite: series(5000), netDown: series(6000), netUp: series(7000)
        )
    }

    func testLoadDemoSetsSnapshotAndHistories() {
        let coordinator = makeCoordinator()
        var demo = TelemetrySnapshot()
        demo.cpu.totalPercent = 42
        let input = histories(count: 150)

        coordinator.loadDemo(snapshot: demo, histories: input)

        XCTAssertEqual(coordinator.snapshot, demo)
        XCTAssertEqual(coordinator.cpuHistory.capacity, 120)
        XCTAssertEqual(coordinator.cpuHistory.values(), Array(input.cpu.suffix(120)))
        XCTAssertEqual(coordinator.gpuHistory.values(), Array(input.gpu.suffix(120)))
        XCTAssertEqual(coordinator.memoryHistory.values(), Array(input.memory.suffix(120)))
        XCTAssertEqual(coordinator.memoryUsedHistory.values(), Array(input.memoryUsed.suffix(120)))
        XCTAssertEqual(coordinator.diskReadHistory.values(), Array(input.diskRead.suffix(120)))
        XCTAssertEqual(coordinator.diskWriteHistory.values(), Array(input.diskWrite.suffix(120)))
        XCTAssertEqual(coordinator.netDownHistory.values(), Array(input.netDown.suffix(120)))
        XCTAssertEqual(coordinator.netUpHistory.values(), Array(input.netUp.suffix(120)))
    }

    func testLoadDemoReplacesEarlierHistoryAndKeepsShortInputs() {
        let coordinator = makeCoordinator()
        coordinator.loadDemo(snapshot: TelemetrySnapshot(), histories: histories(count: 150))
        let short = histories(count: 10)

        coordinator.loadDemo(snapshot: TelemetrySnapshot(), histories: short)

        XCTAssertEqual(coordinator.cpuHistory.values(), short.cpu)
    }

    func testLoadDemoDoesNotStartSampling() {
        let coordinator = makeCoordinator()
        var demo = TelemetrySnapshot()
        demo.cpu.totalPercent = 42
        coordinator.loadDemo(snapshot: demo, histories: histories(count: 5))
        let right = coordinator.snapshot

        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        XCTAssertEqual(coordinator.snapshot, right)
        XCTAssertEqual(coordinator.cpuHistory.values().count, 5)
    }

    func testLoadDemoReplacesThePopoverChartHistory() {
        let coordinator = makeCoordinator()
        var live = HistoryStore()
        for i in 0..<3600 { live.cpu.append(Double(i % 100)) }
        live.ping.append(12)

        coordinator.loadDemo(snapshot: TelemetrySnapshot(), histories: histories(count: 5), live: live)

        XCTAssertEqual(coordinator.history.cpu.values(.hour), live.cpu.values(.hour))
        XCTAssertEqual(coordinator.history.cpu.values(.minute), live.cpu.values(.minute))
        XCTAssertEqual(coordinator.history.ping.values(.minute), [12])
    }

    func testLoadDemoWithoutLiveHistoryKeepsTheChartHistory() {
        let coordinator = makeCoordinator()

        coordinator.loadDemo(snapshot: TelemetrySnapshot(), histories: histories(count: 5))

        XCTAssertTrue(coordinator.history.cpu.values(.minute).isEmpty)
    }

    func testWeatherLoadDemo() {
        let service = WeatherService()
        var current = WeatherSnapshot()
        current.locationName = "Demo City"
        current.temperatureCelsius = 21

        service.loadDemo(current: current, status: .off)

        XCTAssertEqual(service.current, current)
        XCTAssertEqual(service.locationStatus, .off)
    }

    func testCalendarLoadDemo() {
        let service = TimeCalendarService()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let events = [
            CalendarEventItem(id: "a", title: "Standup", startDate: start, endDate: start.addingTimeInterval(900),
                              isAllDay: false, calendarName: "Work")
        ]

        service.loadDemo(events: events, authorized: true)

        XCTAssertEqual(service.events, events)
        XCTAssertTrue(service.calendarAuthorized)
    }

    func testCalendarDemoIgnoresRefresh() {
        let service = TimeCalendarService()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let events = [
            CalendarEventItem(id: "a", title: "Standup", startDate: start, endDate: start.addingTimeInterval(900),
                              isAllDay: false, calendarName: "Work")
        ]
        service.loadDemo(events: events, authorized: true)

        // A popover refreshes events when it opens; in demo mode that must not read the real calendar.
        service.refreshEvents(lookaheadDays: 7)

        XCTAssertEqual(service.events, events)
        XCTAssertTrue(service.calendarAuthorized)
    }
}
