import Darwin
import XCTest
@testable import AtoCore

final class ProjectStopperTests: XCTestCase {
    /// Processes by pid with their start time; what was sent and asked, in order.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var alive: [Int32: UInt64]
        private var _log: [String] = []
        private var _waited = 0
        let stubborn: Set<Int32>
        let containersFail: Bool

        init(alive: [Int32: UInt64], stubborn: Set<Int32> = [], containersFail: Bool = false) {
            self.alive = alive
            self.stubborn = stubborn
            self.containersFail = containersFail
        }

        var log: [String] { lock.withLock { _log } }
        var waited: Int { lock.withLock { _waited } }
        func start(_ pid: Int32) -> UInt64? { lock.withLock { alive[pid] } }
        func send(_ pid: Int32, _ signal: Int32) -> Int32 {
            lock.withLock {
                _log.append("\(signal == SIGKILL ? "KILL" : "TERM") \(pid)")
                if signal == SIGKILL || !stubborn.contains(pid) { alive[pid] = nil }
                return 0
            }
        }
        func container(_ verb: String, _ id: String) -> Bool {
            lock.withLock { _log.append("\(verb) \(id)") }
            return !containersFail
        }
        func pause(_ ms: Int) { lock.withLock { _waited += ms } }

        var stopper: ProjectStopper {
            ProjectStopper(
                signaller: ProcessSignaller(currentStartTime: { self.start($0) }, send: { self.send($0, $1) }),
                stopContainer: { self.container("stop", $0) }, killContainer: { self.container("kill", $0) },
                pause: { self.pause($0) }
            )
        }
    }

    private func process(_ pid: Int32, start: UInt64 = 1) -> ProjectItem {
        ProjectItem(kind: .process(pid: pid, startTime: start, uid: 501, executablePath: nil), name: "p\(pid)")
    }
    private let db = ProjectItem(kind: .container(id: "db"), name: "db")

    func testProcessesBeforeContainers() async {
        let world = World(alive: [10: 1, 11: 1])
        let outcome = await world.stopper.stop([db, process(10), process(11)])
        XCTAssertEqual(world.log, ["TERM 10", "TERM 11", "stop db"])
        XCTAssertEqual(outcome.stopped.map(\.name), ["db", "p10", "p11"])
        XCTAssertEqual(outcome.remaining, [])
        XCTAssertEqual(world.waited, 0)
    }

    func testSurvivorIsReportedNotKilled() async {
        let world = World(alive: [10: 1, 11: 1], stubborn: [11])
        let outcome = await world.stopper.stop([process(10), process(11)])
        XCTAssertEqual(world.log, ["TERM 10", "TERM 11"])
        XCTAssertEqual(world.waited, 3_000)
        XCTAssertEqual(outcome.stopped.map(\.name), ["p10"])
        XCTAssertEqual(outcome.remaining.map(\.name), ["p11"])
    }

    func testReusedPidIsNotSignalled() async {
        let world = World(alive: [10: 2])
        let outcome = await world.stopper.stop([process(10, start: 1), process(12)])
        XCTAssertEqual(world.log, [])
        XCTAssertEqual(outcome.stopped.map(\.name), ["p10", "p12"])
    }

    func testFailedContainerStays() async {
        let outcome = await World(alive: [:], containersFail: true).stopper.stop([db])
        XCTAssertEqual(outcome.remaining, [db])
    }

    func testForceSendsKill() async {
        let world = World(alive: [11: 1], stubborn: [11])
        let outcome = await world.stopper.force([process(11), db])
        XCTAssertEqual(world.log, ["KILL 11", "kill db"])
        XCTAssertEqual(outcome.remaining, [])
    }
}
