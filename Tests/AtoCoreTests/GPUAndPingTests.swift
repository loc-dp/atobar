import XCTest
@testable import AtoCore

final class GPUMemoryTests: XCTestCase {
    func testAllocatedTotalBoundsInUse() {
        XCTAssertEqual(GPUMemory.total(inUse: 2_000, allocated: 8_000, free: nil), 8_000)
        XCTAssertEqual(GPUMemory.total(inUse: 9_000, allocated: 8_000, free: nil), 9_000)
    }

    func testFreeFallbackAddsToInUse() {
        XCTAssertEqual(GPUMemory.total(inUse: 3_000, allocated: nil, free: 5_000), 8_000)
        // The old max(free, inUse) would have said 5_000 here.
        XCTAssertNotEqual(GPUMemory.total(inUse: 3_000, allocated: nil, free: 5_000), 5_000)
    }

    func testAllocatedWinsOverFree() {
        XCTAssertEqual(GPUMemory.total(inUse: 1_000, allocated: 4_000, free: 9_000), 4_000)
    }

    func testNeitherReportedFallsBackToInUseAndFreeSumSaturates() {
        XCTAssertEqual(GPUMemory.total(inUse: 700, allocated: nil, free: nil), 700)
        XCTAssertEqual(GPUMemory.total(inUse: UInt64.max, allocated: nil, free: 1), UInt64.max)
    }
}

#if os(macOS)
final class PingResolveTests: XCTestCase {
    func testIPv4LiteralResolvesToItself() throws {
        let addr = try XCTUnwrap(NetworkSampler.resolveIPv4(host: "127.0.0.1"))
        XCTAssertEqual(UInt32(bigEndian: addr.sin_addr.s_addr), 0x7F00_0001)
    }

    func testIPv6OnlyHostReportsNoAddress() {
        XCTAssertNil(NetworkSampler.resolveIPv4(host: "::1"))
    }

    func testEmptyHostReportsNoAddress() {
        XCTAssertNil(NetworkSampler.resolveIPv4(host: ""))
    }
}
#endif
