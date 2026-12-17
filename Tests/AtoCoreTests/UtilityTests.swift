import XCTest
@testable import AtoCore

final class UtilityTests: XCTestCase {
    private func volume(
        mountPath: String = "/Volumes/T7",
        isInternal: Bool,
        isRemovable: Bool = false,
        isEjectable: Bool = false
    ) -> DiskVolumeStat {
        DiskVolumeStat(
            id: mountPath,
            name: "T7",
            mountPath: mountPath,
            totalBytes: 1_000,
            freeBytes: 500,
            purgeableBytes: 0,
            isInternal: isInternal,
            isRemovable: isRemovable,
            isEjectable: isEjectable
        )
    }

    func testCanEjectExternal() {
        XCTAssertTrue(volume(isInternal: false, isEjectable: true).canEject)
        XCTAssertTrue(volume(isInternal: false, isRemovable: true).canEject)
    }

    func testCannotEjectInternal() {
        XCTAssertFalse(volume(isInternal: true, isEjectable: true).canEject)
    }

    func testCannotEjectRoot() {
        XCTAssertFalse(volume(mountPath: "/", isInternal: false, isEjectable: true).canEject)
    }

    func testCannotEjectFixedExternal() {
        XCTAssertFalse(volume(isInternal: false).canEject)
    }

    func testDefaultsAreNotEjectable() {
        let plain = DiskVolumeStat(id: "/", name: "Macintosh HD", mountPath: "/", totalBytes: 1, freeBytes: 1, purgeableBytes: 0)
        XCTAssertTrue(plain.isInternal)
        XCTAssertFalse(plain.canEject)
    }

    func testFlagsSurviveCodableRoundTrip() throws {
        let original = volume(isInternal: false, isRemovable: true, isEjectable: true)
        let decoded = try JSONDecoder().decode(DiskVolumeStat.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
        XCTAssertTrue(decoded.canEject)
    }

    // MARK: ChartRangeStats

    func testRangeStatsFullData() throws {
        let s = try XCTUnwrap(ChartRangeStats.compute(values: [1, 2, 3, 4], slots: 4, slotRange: 1...2))
        XCTAssertEqual(s, ChartRangeStats(min: 2, average: 2.5, peak: 3, count: 2))
    }

    func testRangeStatsRightAligned() {
        // 2 values in 60 slots occupy slots 58 and 59
        XCTAssertEqual(
            ChartRangeStats.compute(values: [5, 7], slots: 60, slotRange: 50...59),
            ChartRangeStats(min: 5, average: 6, peak: 7, count: 2)
        )
    }

    func testRangeStatsBeforeDataIsNil() {
        XCTAssertNil(ChartRangeStats.compute(values: [5, 7], slots: 60, slotRange: 0...10))
    }

    func testRangeStatsSingleSlot() {
        XCTAssertEqual(
            ChartRangeStats.compute(values: [5, 7], slots: 60, slotRange: 59...59),
            ChartRangeStats(min: 7, average: 7, peak: 7, count: 1)
        )
    }

    func testRangeStatsUsesOnlyRecentSlots() {
        // 70 values in 60 slots: only the last 60 are drawn, so slot 0 is values[10].
        let values = (0..<70).map(Double.init)
        XCTAssertEqual(
            ChartRangeStats.compute(values: values, slots: 60, slotRange: 0...0),
            ChartRangeStats(min: 10, average: 10, peak: 10, count: 1)
        )
    }

    func testRangeStatsEmptyValuesIsNil() {
        XCTAssertNil(ChartRangeStats.compute(values: [], slots: 60, slotRange: 0...59))
    }

    func testRangeStatsSkipsNil() throws {
        let values: [Double?] = [1, nil, 3]
        let s = try XCTUnwrap(ChartRangeStats.compute(values: values, slots: 3, slotRange: 0...2))
        XCTAssertEqual(s, ChartRangeStats(min: 1, average: 2, peak: 3, count: 2))
    }

    func testRangeStatsAllNilIsNil() {
        let values: [Double?] = [nil, nil, nil]
        XCTAssertNil(ChartRangeStats.compute(values: values, slots: 3, slotRange: 0...2))
    }
}
