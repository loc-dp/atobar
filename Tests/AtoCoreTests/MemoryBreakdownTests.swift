import XCTest
@testable import AtoCore

final class MemoryBreakdownTests: XCTestCase {
    func testSpeculativePagesAreNotCountedInBothAppAndFree() {
        // free_count from the kernel is free + speculative pages.
        let b = MemorySampler.breakdown(
            activePages: 100, inactivePages: 50, speculativePages: 10, wirePages: 40,
            compressorPages: 5, purgeablePages: 8, externalPages: 20, freePages: 30,
            pageSize: 1000
        )
        XCTAssertEqual(b.app, (100 + 50 + 10 - (8 + 20)) * 1000)
        XCTAssertEqual(b.free, ((30 - 10) + 20 + 8) * 1000, "free pages without the speculative ones, plus cache")
        XCTAssertEqual(b.cached, 28_000)
        XCTAssertEqual(b.wired, 40_000)
        XCTAssertEqual(b.compressed, 5_000)
    }

    func testFreeNeverUnderflowsWhenSpeculativeExceedsFreeCount() {
        let b = MemorySampler.breakdown(
            activePages: 1, inactivePages: 1, speculativePages: 5, wirePages: 0,
            compressorPages: 0, purgeablePages: 0, externalPages: 0, freePages: 3, pageSize: 1000
        )
        XCTAssertEqual(b.free, 0)
    }
}
