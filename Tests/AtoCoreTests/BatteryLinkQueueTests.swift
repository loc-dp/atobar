@testable import RulesKit
import XCTest

final class BatteryLinkQueueTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func drain(_ queue: inout BatteryLinkQueue, now: Date) -> [BatteryRequest] {
        var taken: [BatteryRequest] = []
        while let next = queue.first(now: now) {
            taken.append(next)
            queue.removeFirst()
        }
        return taken
    }

    func testLinksComeOutInOrderAndOnlyOnce() {
        var queue = BatteryLinkQueue()
        queue.enqueue(.topUp, now: at(0))
        queue.enqueue(.setLimit(80), now: at(0))
        queue.enqueue(.topUp, now: at(1))
        XCTAssertEqual(drain(&queue, now: at(2)), [.topUp, .setLimit(80)])
        XCTAssertTrue(queue.isEmpty)
    }

    func testFirstLeavesTheLinkInPlaceUntilItIsRemoved() {
        var queue = BatteryLinkQueue()
        queue.enqueue(.topUp, now: at(0))
        XCTAssertEqual(queue.first(now: at(1)), .topUp)
        XCTAssertEqual(queue.first(now: at(2)), .topUp)
        queue.removeFirst()
        XCTAssertNil(queue.first(now: at(3)))
    }

    func testALinkOlderThanAMinuteIsDropped() {
        var queue = BatteryLinkQueue()
        queue.enqueue(.topUp, now: at(0))
        queue.enqueue(.stopTopUp, now: at(30))
        XCTAssertEqual(queue.first(now: at(59)), .topUp)
        XCTAssertEqual(drain(&queue, now: at(60)), [.stopTopUp], "the first is 60 s old")
        XCTAssertTrue(queue.isEmpty)
    }

    func testCancellingDropsQueuedConfirmationsButNotOtherLinks() {
        var queue = BatteryLinkQueue()
        queue.enqueue(.discharge, now: at(0))
        queue.enqueue(.calibrate, now: at(0))
        queue.enqueue(.setLimit(90), now: at(0))
        queue.cancelled(now: at(1))
        XCTAssertEqual(drain(&queue, now: at(2)), [.setLimit(90)])
    }

    func testAfterCancellingTheSameLinkIsRefusedForFiveMinutes() {
        var queue = BatteryLinkQueue()
        queue.enqueue(.discharge, now: at(0))
        XCTAssertEqual(queue.first(now: at(0)), .discharge)
        queue.removeFirst()
        queue.cancelled(now: at(0))

        queue.enqueue(.discharge, now: at(1))
        XCTAssertTrue(queue.isEmpty, "1 s later")
        queue.enqueue(.discharge, now: at(4 * 60))
        XCTAssertTrue(queue.isEmpty, "4 minutes later")
        queue.enqueue(.discharge, now: at(6 * 60))
        XCTAssertEqual(queue.first(now: at(6 * 60)), .discharge, "6 minutes later")
    }

    func testTheCooldownCoversEveryLinkThatAsksAndNoOtherLink() {
        var queue = BatteryLinkQueue()
        queue.cancelled(now: at(0))
        queue.enqueue(.discharge, now: at(10))
        queue.enqueue(.calibrate, now: at(10))
        queue.enqueue(.topUp, now: at(10))
        queue.enqueue(.stopCalibration, now: at(10))
        queue.enqueue(.light(.green), now: at(10))
        XCTAssertEqual(drain(&queue, now: at(11)), [.topUp, .stopCalibration, .light(.green)])
    }

    func testCancellingAgainRestartsTheCooldown() {
        var queue = BatteryLinkQueue()
        queue.cancelled(now: at(0))
        queue.cancelled(now: at(6 * 60))
        queue.enqueue(.calibrate, now: at(10 * 60))
        XCTAssertTrue(queue.isEmpty)
        queue.enqueue(.calibrate, now: at(12 * 60))
        XCTAssertFalse(queue.isEmpty)
    }

    func testConfirmingForgetsCopiesOpenedWhileTheAlertWasUp() {
        var queue = BatteryLinkQueue()
        queue.enqueue(.discharge, now: at(0))
        queue.enqueue(.topUp, now: at(0))
        queue.confirmed(.discharge)
        XCTAssertEqual(drain(&queue, now: at(1)), [.topUp])
    }
}
