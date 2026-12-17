import XCTest
@testable import AtoCore

final class LiveWindowShiftTests: XCTestCase {
    func testNoNewSamplesKeepsIndex() {
        XCTAssertEqual(LiveWindowShift.shifted(index: 30, by: 0), 30)
        XCTAssertEqual(LiveWindowShift.shifted(range: 10...20, by: 0), 10...20)
    }

    func testOneNewSampleMovesIndexLeft() {
        XCTAssertEqual(LiveWindowShift.shifted(index: 30, by: 1), 29)
        XCTAssertEqual(LiveWindowShift.shifted(range: 10...20, by: 1), 9...19)
    }

    func testSeveralNewSamplesMoveIndexLeft() {
        XCTAssertEqual(LiveWindowShift.shifted(index: 30, by: 5), 25)
        XCTAssertEqual(LiveWindowShift.shifted(range: 10...20, by: 5), 5...15)
    }

    func testPinScrollingOffTheStartIsDropped() {
        XCTAssertEqual(LiveWindowShift.shifted(index: 0, by: 0), 0)
        XCTAssertEqual(LiveWindowShift.shifted(index: 0, by: 1), nil)
        XCTAssertEqual(LiveWindowShift.shifted(index: 3, by: 4), nil)
    }

    func testSelectionPartlyScrolledOffIsCutAndFullyScrolledOffIsDropped() {
        XCTAssertEqual(LiveWindowShift.shifted(range: 2...6, by: 4), 0...2)
        XCTAssertEqual(LiveWindowShift.shifted(range: 2...6, by: 6), 0...0)
        XCTAssertEqual(LiveWindowShift.shifted(range: 2...6, by: 7), nil)
    }

    func testNewSamplesCountedOnFullWindow() {
        let old: [Double?] = [1, 2, 3, 4]
        XCTAssertEqual(LiveWindowShift.newSamples(old: old, new: old, capacity: 4), 0)
        XCTAssertEqual(LiveWindowShift.newSamples(old: old, new: [2, 3, 4, 5], capacity: 4), 1)
        XCTAssertEqual(LiveWindowShift.newSamples(old: old, new: [4, 5, 6, 7], capacity: 4), 3)
    }

    func testNewSamplesCountedWhileWindowStillFills() {
        XCTAssertEqual(LiveWindowShift.newSamples(old: [1, 2], new: [1, 2, 3], capacity: 4), 1)
        XCTAssertEqual(LiveWindowShift.newSamples(old: [1, 2], new: [1, 2, 3, 4], capacity: 4), 2)
        // Fills and overflows in one step: two more than fit.
        XCTAssertEqual(LiveWindowShift.newSamples(old: [1, 2, 3], new: [3, 4, 5, 6], capacity: 4), 3)
    }

    func testUnrelatedDataIsReadAsAFullReplacement() {
        // Nothing overlaps, so every slot is a new sample and any pin scrolls off.
        XCTAssertEqual(LiveWindowShift.newSamples(old: [1, 2, 3, 4], new: [9, 8, 7, 6], capacity: 4), 4)
    }

    func testImpossibleSizeChangeIsUnknown() {
        XCTAssertNil(LiveWindowShift.newSamples(old: [1, 2, 3], new: [1, 2], capacity: 4))
        XCTAssertNil(LiveWindowShift.newSamples(old: [1], new: [1, 2, 3, 4, 5], capacity: 4))
    }

    func testFlatDataUsesTheExpectedCount() {
        let flat = [Double?](repeating: 0, count: 4)
        XCTAssertEqual(LiveWindowShift.newSamples(old: flat, new: flat, capacity: 4, expected: 0), 0)
        XCTAssertEqual(LiveWindowShift.newSamples(old: flat, new: flat, capacity: 4, expected: 1), 1)
        // A tie goes to the smaller count.
        XCTAssertEqual(LiveWindowShift.newSamples(old: flat, new: flat, capacity: 4, expected: -1), 0)
    }

    func testGapsCompareEqual() {
        XCTAssertEqual(LiveWindowShift.newSamples(old: [1, nil, 3], new: [nil, 3, 4], capacity: 3), 1)
    }

    func testPinFollowsItsSampleAcrossSeveralTicks() {
        var window: [Double?] = (0..<5).map { Double($0) }
        var pin: Int? = 3                       // the sample valued 3
        for next in 5..<7 {
            let new = Array((window + [Double(next)]).suffix(5))
            let k = LiveWindowShift.newSamples(old: window, new: new, capacity: 5)!
            pin = pin.flatMap { LiveWindowShift.shifted(index: $0, by: k) }
            window = new
        }
        XCTAssertEqual(pin, 1)
        XCTAssertEqual(window[pin!], 3)
    }

    func testSlotIndexRoundsAndClamps() {
        XCTAssertEqual(LiveWindowShift.slotIndex(forPosition: 12.4, slots: 60), 12)
        XCTAssertEqual(LiveWindowShift.slotIndex(forPosition: 12.6, slots: 60), 13)
        XCTAssertEqual(LiveWindowShift.slotIndex(forPosition: -5, slots: 60), 0)
        XCTAssertEqual(LiveWindowShift.slotIndex(forPosition: 400, slots: 60), 59)
        XCTAssertEqual(LiveWindowShift.slotIndex(forPosition: 1e300, slots: 60), 59)
    }

    func testSlotIndexIgnoresNonFinitePositions() {
        XCTAssertNil(LiveWindowShift.slotIndex(forPosition: .nan, slots: 60))
        XCTAssertNil(LiveWindowShift.slotIndex(forPosition: .infinity, slots: 60))
        XCTAssertNil(LiveWindowShift.slotIndex(forPosition: -.infinity, slots: 60))
    }

    func testNearestSlotPrefersTheSlotItselfThenTheClosestWithData() {
        let filled: Set<Int> = [280, 283, 287]
        func nearest(_ index: Int) -> Int? {
            LiveWindowShift.nearestSlot(to: index, slots: 288) { filled.contains($0) }
        }
        XCTAssertEqual(nearest(287), 287)
        XCTAssertEqual(nearest(286), 287)
        XCTAssertEqual(nearest(284), 283)
        XCTAssertEqual(nearest(276), 280)
        XCTAssertNil(nearest(275), "more than 4 of 288 slots away")
    }

    func testNearestSlotStaysInsideTheWindow() {
        XCTAssertEqual(LiveWindowShift.nearestSlot(to: 0, slots: 288) { $0 == 3 }, 3)
        XCTAssertNil(LiveWindowShift.nearestSlot(to: 287, slots: 288) { $0 > 287 })
        XCTAssertNil(LiveWindowShift.nearestSlot(to: 0, slots: 288) { $0 < 0 })
    }

    /// On a live window one slot is already several points wide, so nothing is snapped.
    func testNearestSlotDoesNotSnapWideSlots() {
        XCTAssertEqual(LiveWindowShift.nearestSlot(to: 30, slots: 60) { $0 == 30 }, 30)
        XCTAssertNil(LiveWindowShift.nearestSlot(to: 30, slots: 60) { $0 == 31 })
    }
}
