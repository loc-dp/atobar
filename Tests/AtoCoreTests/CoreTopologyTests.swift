import XCTest
@testable import AtoCore

final class CoreTopologyTests: XCTestCase {
    private func map(_ ranges: [(ClosedRange<Int>, String)]) -> [Int: String] {
        var result: [Int: String] = [:]
        for (range, type) in ranges {
            for id in range { result[id] = type }
        }
        return result
    }

    func testM3ProEfficiencyFirst() {
        let types = map([(0...5, "E"), (6...10, "P")])
        let kinds = CoreTopology.kinds(clusterTypes: types, totalCores: 11, perfLevel1Count: 6)
        XCTAssertEqual(kinds.count, 11)
        XCTAssertTrue(kinds[0...5].allSatisfy { $0 == .efficiency })
        XCTAssertTrue(kinds[6...10].allSatisfy { $0 == .performance })
    }

    func testM1Layout() {
        let types = map([(0...3, "E"), (4...7, "P")])
        let kinds = CoreTopology.kinds(clusterTypes: types, totalCores: 8, perfLevel1Count: 4)
        XCTAssertEqual(kinds, [.efficiency, .efficiency, .efficiency, .efficiency,
                               .performance, .performance, .performance, .performance])
    }

    func testThreeTierKeepsMiddleSeparate() {
        let types = map([(0...3, "E"), (4...7, "M"), (8...9, "P")])
        let kinds = CoreTopology.kinds(clusterTypes: types, totalCores: 10, perfLevel1Count: nil)
        XCTAssertEqual(kinds.filter { $0 == .efficiency }.count, 4)
        XCTAssertEqual(kinds.filter { $0 == .middle }.count, 4)
        XCTAssertEqual(kinds.filter { $0 == .performance }.count, 2)
        XCTAssertEqual(CoreTopology.displayOrder(kinds), [8, 9, 4, 5, 6, 7, 0, 1, 2, 3])
    }

    func testUnknownLetterIsNeitherPerformanceNorEfficiency() {
        let types = map([(0...1, "E"), (2...3, "X"), (4...5, "P")])
        let kinds = CoreTopology.kinds(clusterTypes: types, totalCores: 6, perfLevel1Count: nil)
        XCTAssertEqual(kinds, [.efficiency, .efficiency, .other, .other, .performance, .performance])
        XCTAssertEqual(CoreTopology.displayOrder(kinds), [4, 5, 0, 1, 2, 3])
    }

    func testTwoTierChipHasNoMiddleOrOther() {
        let types = map([(0...3, "E"), (4...7, "P")])
        let kinds = CoreTopology.kinds(clusterTypes: types, totalCores: 8, perfLevel1Count: nil)
        XCTAssertFalse(kinds.contains(.middle))
        XCTAssertFalse(kinds.contains(.other))
    }

    func testCoreLoadSampleDecodesLegacyBoolOnly() throws {
        let json = #"{"id":2,"isPerformanceCore":false,"user":1,"system":2,"nice":0}"#
        let core = try JSONDecoder().decode(CoreLoadSample.self, from: Data(json.utf8))
        XCTAssertEqual(core.kind, .efficiency)
        let m = CoreLoadSample(id: 1, kind: .middle, user: 1, system: 0, nice: 0)
        let round = try JSONDecoder().decode(CoreLoadSample.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(round, m)
        XCTAssertFalse(round.isPerformanceCore)
    }

    func testIdsMissingFromNonEmptyMapArePerformance() {
        let kinds = CoreTopology.kinds(clusterTypes: [0: "E"], totalCores: 3, perfLevel1Count: nil)
        XCTAssertEqual(kinds, [.efficiency, .performance, .performance])
    }

    func testEmptyMapFallsBackToPerfLevel1() {
        let kinds = CoreTopology.kinds(clusterTypes: [:], totalCores: 11, perfLevel1Count: 6)
        XCTAssertEqual(kinds.count, 11)
        XCTAssertTrue(kinds[0..<6].allSatisfy { $0 == .efficiency })
        XCTAssertTrue(kinds[6..<11].allSatisfy { $0 == .performance })
    }

    func testEmptyMapNoPerfLevelsIsAllPerformance() {
        let kinds = CoreTopology.kinds(clusterTypes: [:], totalCores: 8, perfLevel1Count: nil)
        XCTAssertEqual(kinds, Array(repeating: CoreKind.performance, count: 8))
    }

    func testDisplayOrderPutsPerformanceFirst() {
        let types = map([(0...5, "E"), (6...10, "P")])
        let kinds = CoreTopology.kinds(clusterTypes: types, totalCores: 11, perfLevel1Count: 6)
        XCTAssertEqual(CoreTopology.displayOrder(kinds), [6, 7, 8, 9, 10, 0, 1, 2, 3, 4, 5])
    }

    /// Hardware check: only asserts when the device tree exposes cluster types.
    func testReadClusterTypesMatchesHardwareWhenAvailable() throws {
        let types = CoreTopology.readClusterTypes()
        try XCTSkipIf(types.isEmpty, "No cluster-type in device tree on this machine")
        XCTAssertFalse(types.keys.contains { $0 < 0 })
        XCTAssertTrue(types.values.allSatisfy { !$0.isEmpty })
    }
}
