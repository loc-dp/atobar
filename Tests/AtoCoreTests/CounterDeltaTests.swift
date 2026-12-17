import XCTest
@testable import AtoCore

final class CounterDeltaTests: XCTestCase {
    func testWrapping32NormalGrowth() {
        XCTAssertEqual(CounterDelta.wrapping32(current: 5_000, previous: 1_000), 4_000)
        XCTAssertEqual(CounterDelta.wrapping32(current: 7, previous: 7), 0)
    }

    func testWrapping32SpansTheWrap() {
        // 4 GiB - 100 -> 50 is 150 bytes, not a huge unsigned underflow.
        XCTAssertEqual(CounterDelta.wrapping32(current: 50, previous: 0xFFFF_FF9C), 150)
        XCTAssertEqual(CounterDelta.wrapping32(current: 0, previous: 0xFFFF_FFFF), 1)
    }

    func testWrapping32TreatsALargeModularDeltaAsAReset() {
        // 1 GB -> 1 000 bytes: the counter dropped (interface bounce); the modular delta is ~3.3 GB.
        XCTAssertEqual(CounterDelta.wrapping32(current: 1_000, previous: 1_000_000_000), 0)
        // 2.5 GB -> 1 000 bytes is a plausible wrap (~1.8 GB moved) and is kept.
        XCTAssertEqual(CounterDelta.wrapping32(current: 1_000, previous: 2_500_000_000), 1_794_968_296)
        // Exactly 2 GiB is still kept; one byte more is a reset.
        XCTAssertEqual(CounterDelta.wrapping32(current: 1 << 31, previous: 0), 1 << 31)
        XCTAssertEqual(CounterDelta.wrapping32(current: (1 << 31) + 1, previous: 0), 0)
    }

    func testResettingNormalGrowth() {
        XCTAssertEqual(CounterDelta.resetting(current: 10_000_000_000, previous: 4_000_000_000), 6_000_000_000)
        XCTAssertEqual(CounterDelta.resetting(current: 9, previous: 9), 0)
    }

    func testResettingFallingTotalIsZero() {
        XCTAssertEqual(CounterDelta.resetting(current: 100, previous: 5_000_000_000), 0)
    }
}

final class InterfaceCounterTrackerTests: XCTestCase {
    func testFirstReadingCountsAsZero() {
        var tracker = InterfaceCounterTracker()
        let first = tracker.advance(name: "en0", rx: 3_000_000_000, tx: 5)
        XCTAssertEqual(first, .init(rxDelta: 0, txDelta: 0, totalRx: 0, totalTx: 0))
    }

    func testTotalsKeepGrowingAcrossA32BitWrap() {
        var tracker = InterfaceCounterTracker()
        _ = tracker.advance(name: "en0", rx: 0xFFFF_FF00, tx: 100)
        // rx wraps past 2^32; tx moves normally.
        let wrapped = tracker.advance(name: "en0", rx: 0x100, tx: 600)
        XCTAssertEqual(wrapped.rxDelta, 0x200)
        XCTAssertEqual(wrapped.totalRx, 0x200)
        XCTAssertEqual(wrapped.totalTx, 500)
        let next = tracker.advance(name: "en0", rx: 0x300, tx: 700)
        XCTAssertEqual(next.totalRx, 0x400)
        XCTAssertEqual(next.totalTx, 600)
    }

    func testTotalExceeds32BitRangeAcrossManyWraps() {
        var tracker = InterfaceCounterTracker()
        var raw: UInt64 = 0
        var last = tracker.advance(name: "en0", rx: raw, tx: 0)
        for _ in 0..<5 {
            raw = (raw + 1_500_000_000) & 0xFFFF_FFFF
            last = tracker.advance(name: "en0", rx: raw, tx: 0)
        }
        XCTAssertEqual(last.totalRx, 5 * 1_500_000_000)
        XCTAssertGreaterThan(last.totalRx, UInt64(UInt32.max))
    }

    func testInterfacesAreTrackedSeparatelyAndResetCountsAsZero() {
        var tracker = InterfaceCounterTracker()
        _ = tracker.advance(name: "en0", rx: 1_000, tx: 0)
        _ = tracker.advance(name: "en1", rx: 9_000, tx: 0)
        XCTAssertEqual(tracker.advance(name: "en0", rx: 1_500, tx: 0).totalRx, 500)
        // A counter that drops by more than half the range is an interface reset, not a wrap.
        let reset = tracker.advance(name: "en1", rx: 100, tx: 0)
        XCTAssertEqual(reset.rxDelta, 0)
        XCTAssertEqual(reset.totalRx, 0)
    }
}
