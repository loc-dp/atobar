#if os(macOS)
import XCTest
@testable import MenubarKit
import SettingsKit

final class StatusItemPositionMatchTests: XCTestCase {
    private typealias Segment = StatusItemPositionMatch.Segment

    // Status windows on a primary display 0...1000 wide: cpu at 800...850, memory at 900...950.
    private let primary: [Segment] = [
        Segment(id: .cpu, minX: 800, maxX: 850, screenMaxX: 1000),
        Segment(id: .memory, minX: 900, maxX: 950, screenMaxX: 1000)
    ]

    func testPointerOnPrimaryDisplayMatchesTheSegmentUnderIt() {
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 820, pointerScreenMaxX: 1000, segments: primary), .cpu)
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 930, pointerScreenMaxX: 1000, segments: primary), .memory)
    }

    func testPointerOnSecondaryDisplayUsesOffsetFromItsOwnRightEdge() {
        // A secondary display to the right spans 1000...3000. Its copy of memory sits 50 to 100
        // from the right edge, at x 2900...2950. A raw x comparison would pick the nearest window on
        // the primary display, which is wrong.
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 2930, pointerScreenMaxX: 3000, segments: primary), .memory)
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 2820, pointerScreenMaxX: 3000, segments: primary), .cpu)
    }

    func testPointerOnSecondaryDisplayToTheLeft() {
        // Secondary display spans -2000...0; the pointer is 70 from its right edge.
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: -70, pointerScreenMaxX: 0, segments: primary), .memory)
    }

    func testSegmentsOnDifferentScreensAreMeasuredFromTheirOwnScreen() {
        let segments = [
            Segment(id: .cpu, minX: 2800, maxX: 2850, screenMaxX: 3000),
            Segment(id: .memory, minX: 900, maxX: 950, screenMaxX: 1000)
        ]
        // 70 from the right edge of whichever screen holds the pointer: memory's range 50...100.
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 930, pointerScreenMaxX: 1000, segments: segments), .memory)
        // 170 from the right edge: cpu's range 150...200.
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 2830, pointerScreenMaxX: 3000, segments: segments), .cpu)
    }

    func testPointerBetweenSegmentsPicksTheNearest() {
        // 860 is 10 right of cpu (maxX 850) and 40 left of memory (minX 900).
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 860, pointerScreenMaxX: 1000, segments: primary), .cpu)
        XCTAssertEqual(StatusItemPositionMatch.nearest(pointerX: 890, pointerScreenMaxX: 1000, segments: primary), .memory)
    }

    func testTiesAreResolvedIndependentlyOfInputOrder() {
        // Two windows that overlap at the pointer: distance 0 for both.
        let a = Segment(id: .cpu, minX: 800, maxX: 860, screenMaxX: 1000)
        let b = Segment(id: .memory, minX: 840, maxX: 900, screenMaxX: 1000)
        let forward = StatusItemPositionMatch.nearest(pointerX: 850, pointerScreenMaxX: 1000, segments: [a, b])
        let reversed = StatusItemPositionMatch.nearest(pointerX: 850, pointerScreenMaxX: 1000, segments: [b, a])
        XCTAssertEqual(forward, reversed)
        // The segment nearer the right edge wins.
        XCTAssertEqual(forward, .memory)
    }

    func testScreenIndexIncludesTheTopEdge() {
        let frames = [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1000, y: 0, width: 2000, height: 1000)]
        XCTAssertEqual(StatusItemPositionMatch.screenIndex(containing: CGPoint(x: 500, y: 800), in: frames), 0)
        XCTAssertEqual(StatusItemPositionMatch.screenIndex(containing: CGPoint(x: 2000, y: 1000), in: frames), 1)
        XCTAssertEqual(StatusItemPositionMatch.screenIndex(containing: CGPoint(x: 500, y: 400), in: frames), 0)
        XCTAssertNil(StatusItemPositionMatch.screenIndex(containing: CGPoint(x: 500, y: 801), in: [frames[0]]))
    }

    func testNoSegmentsGivesNil() {
        XCTAssertNil(StatusItemPositionMatch.nearest(pointerX: 10, pointerScreenMaxX: 100, segments: []))
    }
}
#endif
