import XCTest
@testable import AtoCore

final class ProcessSearchTests: XCTestCase {
    private func stat(_ pid: Int32, _ name: String, cpu: Double = 0, mem: UInt64 = 0) -> ProcessStat {
        ProcessStat(pid: pid, name: name, cpuPercent: cpu, memoryBytes: mem)
    }

    private func group(
        _ id: String, _ name: String, primary: Int32, children: [ProcessStat], cpu: Double = 0, mem: UInt64 = 0
    ) -> ProcessGroup {
        ProcessGroup(
            id: id, displayName: name, bundlePath: id.hasPrefix("/") ? id : nil, bundleIdentifier: nil,
            primaryPID: primary, uid: 501, memberCount: children.count,
            cpuPercent: cpu, memoryBytes: mem, children: children
        )
    }

    private var safari: ProcessGroup {
        group("/Applications/Safari.app", "Safari", primary: 100, children: [
            stat(100, "Safari", cpu: 1), stat(101, "WebContent", cpu: 4), stat(102, "Networking", cpu: 2),
        ], cpu: 7, mem: 500)
    }

    private var node: ProcessGroup {
        group("pid:200", "node", primary: 200, children: [stat(200, "node", cpu: 30)], cpu: 30, mem: 900)
    }

    func testMatchesAppNameCaseInsensitively() {
        XCTAssertTrue(ProcessSearch.matches(safari, query: "saf"))
        XCTAssertTrue(ProcessSearch.matches(safari, query: "SAFARI"))
    }

    func testMatchesMemberName() {
        XCTAssertTrue(ProcessSearch.matches(safari, query: "webcontent"))
        XCTAssertFalse(ProcessSearch.matches(node, query: "webcontent"))
    }

    func testMatchesPIDExactlyOnly() {
        XCTAssertTrue(ProcessSearch.matches(safari, query: "101"))
        XCTAssertTrue(ProcessSearch.matches(safari, query: "100"))
        XCTAssertTrue(ProcessSearch.matches(node, query: " 200 "))
        // Not a prefix or substring of a PID.
        XCTAssertFalse(ProcessSearch.matches(safari, query: "10"))
        XCTAssertFalse(ProcessSearch.matches(node, query: "20"))
    }

    func testNoMatch() {
        XCTAssertFalse(ProcessSearch.matches(safari, query: "chrome"))
        XCTAssertFalse(ProcessSearch.matches(safari, query: "999"))
    }

    func testEmptyQueryMatchesNothing() {
        XCTAssertFalse(ProcessSearch.matches(safari, query: ""))
        XCTAssertFalse(ProcessSearch.matches(safari, query: "   "))
        XCTAssertNil(ProcessSearch.results(groups: [safari, node], query: ""))
        XCTAssertNil(ProcessSearch.results(groups: [safari, node], query: " \n"))
    }

    func testResultsKeepOnlyMatchesSortedPerMetric() throws {
        let other = group("pid:300", "node-gyp", primary: 300, children: [stat(300, "node-gyp", cpu: 1)], cpu: 1, mem: 2_000)
        let result = try XCTUnwrap(ProcessSearch.results(groups: [safari, node, other], query: " NODE "))
        XCTAssertEqual(result.query, "NODE")
        XCTAssertEqual(result.cpu.map(\.id), ["pid:200", "pid:300"])
        XCTAssertEqual(result.memory.map(\.id), ["pid:300", "pid:200"])
    }

    func testResultsIncludeIdleProcesses() throws {
        let idle = group("pid:400", "mdworker", primary: 400, children: [stat(400, "mdworker")])
        let result = try XCTUnwrap(ProcessSearch.results(groups: [idle], query: "mdworker"))
        XCTAssertEqual(result.cpu.map(\.id), ["pid:400"])
    }

    func testNoMatchGivesEmptyResult() throws {
        let result = try XCTUnwrap(ProcessSearch.results(groups: [safari, node], query: "zzz"))
        XCTAssertTrue(result.cpu.isEmpty)
        XCTAssertTrue(result.memory.isEmpty)
        XCTAssertEqual(result.totalMatches, 0)
    }

    func testMatchingChildStaysWithinTheTrimmedChildren() throws {
        var children = (1...15).map { stat(Int32(500 + $0), "helper\($0)", cpu: Double(100 - $0)) }
        children.append(stat(600, "needle", cpu: 0))
        let big = group("/Applications/Big.app", "Big", primary: 501, children: children, cpu: 500)
        let result = try XCTUnwrap(ProcessSearch.results(groups: [big], query: "needle"))
        let kept = try XCTUnwrap(result.cpu.first).children
        XCTAssertEqual(kept.count, ProcessGrouping.maxChildren)
        XCTAssertEqual(kept.first?.name, "needle")
    }

    func testResultsAreCapped() throws {
        let many = (1...(ProcessSearch.maxResults + 5)).map {
            group("pid:\($0)", "proc\($0)", primary: Int32($0), children: [stat(Int32($0), "proc\($0)")])
        }
        let result = try XCTUnwrap(ProcessSearch.results(groups: many, query: "proc"))
        XCTAssertEqual(result.cpu.count, ProcessSearch.maxResults)
        XCTAssertEqual(result.memory.count, ProcessSearch.maxResults)
        XCTAssertEqual(result.totalMatches, ProcessSearch.maxResults + 5, "the footer says how many were cut")
    }
}
