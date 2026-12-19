import AtoCore
import XCTest
@testable import MenuUI

final class ProjectsViewLogicTests: XCTestCase {
    private func item(_ pid: Int32, _ ports: [UInt16] = [], memory: UInt64? = nil) -> ProjectItem {
        ProjectItem(kind: .process(pid: pid, startTime: 1, uid: 501, executablePath: nil), name: "p\(pid)", ports: ports,
                    memoryBytes: memory)
    }
    private func container(_ id: String, _ ports: [UInt16] = []) -> ProjectItem {
        ProjectItem(kind: .container(id: id), name: id, ports: ports)
    }
    private func project(_ name: String, _ items: [ProjectItem]) -> ProjectUsage {
        ProjectUsage(id: "/x/" + name, name: name, items: items)
    }

    func testSummaryLine() {
        XCTAssertEqual(ProjectRowLogic.summary(project("a", [item(1, [3000]), container("db", [5432]), item(2)])),
                       ":3000 :5432 · 1 in background")
        XCTAssertEqual(ProjectRowLogic.summary(project("a", [item(1, [1, 2, 3, 4, 5, 6])])), ":1 :2 :3 +3")
    }

    func testQuestionCountsProcessesAndContainers() {
        XCTAssertEqual(ProjectRowLogic.question(project("shop", [item(1), item(2), container("c")])),
                       "Stop 2 processes and 1 container of shop?")
        XCTAssertEqual(ProjectRowLogic.question(project("blog", [item(1)])), "Stop 1 process of blog?")
        XCTAssertEqual(ProjectRowLogic.question(project("db", [container("a"), container("b")])), "Stop 2 containers of db?")
    }

    func testResultSaysWhatReallyStopped() {
        XCTAssertEqual(ProjectRowLogic.resultDetail(.init(stopped: [item(1, [3000]), item(2)])), "Free again: :3000")
        XCTAssertEqual(ProjectRowLogic.resultDetail(.init(stopped: [item(1, [3000])], remaining: [item(2)])), "Still running: p2")
    }

    func testOrderIsStable() {
        let small = project("small", [item(1, memory: 10)]), big = project("big", [item(2, memory: 90)])
        let first = ProjectRowLogic.order(previous: [], projects: [small, big])
        XCTAssertEqual(first, [big.id, small.id])
        let grown = project("small", [item(1, memory: 900)]), new = project("new", [item(3, memory: 5_000)])
        XCTAssertEqual(ProjectRowLogic.order(previous: first, projects: [grown, new, big]), [big.id, small.id, new.id])
        XCTAssertEqual(ProjectRowLogic.order(previous: first, projects: [grown]), [small.id])
    }

    func testResultOutlivesTheProject() {
        let shop = project("shop", [item(1, [3000]), container("db")])
        let done = ProjectStopState.Entry(project: shop, phase: .done(.init(stopped: shop.items)))
        // A list read before the stop still shows it.
        XCTAssertEqual(ProjectStopState.pruned([shop.id: done], projects: [shop]), [shop.id: done])
        let gone = ProjectStopState.pruned([shop.id: done], projects: [])
        XCTAssertEqual(gone[shop.id]?.phase, done.phase)
        XCTAssertEqual(ProjectStopState.pruned(gone, projects: []), gone)
        // Started again: the same container id, or a new process.
        XCTAssertEqual(ProjectStopState.pruned(gone, projects: [project("shop", [container("db")])]), [:])
        XCTAssertEqual(ProjectStopState.pruned([shop.id: done], projects: [project("shop", [item(7)])]), [:])
        // A question stays while anything it names still runs, or the list misses the project.
        let asking = ProjectStopState.Entry(project: shop, phase: .asking)
        XCTAssertEqual(ProjectStopState.pruned([shop.id: asking], projects: []), [shop.id: asking])
        XCTAssertEqual(ProjectStopState.pruned([shop.id: asking], projects: [project("shop", [item(1), item(9)])]), [shop.id: asking])
        XCTAssertEqual(ProjectStopState.pruned([shop.id: asking], projects: [project("shop", [item(9)])]), [:])
    }

    func testSurvivorThatEndsLaterCountsAsStopped() {
        let shop = project("shop", [item(1, [3000]), item(2), container("db")])
        let entry = ProjectStopState.Entry(
            project: shop, phase: .done(.init(stopped: [shop.items[0]], remaining: [shop.items[1], shop.items[2]]))
        )
        let pruned = ProjectStopState.pruned([shop.id: entry], projects: [shop], hasEnded: { $0.id == "pid:2:1" })
        XCTAssertEqual(pruned[shop.id]?.phase, .done(.init(stopped: [shop.items[0], shop.items[1]], remaining: [shop.items[2]])))
    }

    @MainActor
    func testOnlyWhatWasAskedIsStopped() async {
        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var pids: [Int32] = []
        }
        let log = Log()
        let stopper = ProjectStopper(
            signaller: ProcessSignaller(currentStartTime: { pid in log.lock.withLock { log.pids.contains(pid) ? nil : 1 } },
                                        send: { pid, _ in log.lock.withLock { log.pids.append(pid) }; return 0 }),
            stopContainer: { _ in true }, killContainer: { _ in true }, pause: { _ in }
        )
        let state = ProjectStopState(stopper: stopper)
        let shop = project("shop", [item(21), item(22)])
        state.confirm(shop.id)
        XCTAssertEqual(log.pids, [])
        state.ask(shop)
        state.prune(projects: [project("shop", [item(21), item(22), item(23)])])
        state.confirm(shop.id)
        for _ in 0..<200 {
            if case .done? = state.entries[shop.id]?.phase { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(log.pids, [21, 22])
        XCTAssertEqual(state.entries[shop.id]?.phase, .done(.init(stopped: shop.items)))
        state.dismiss(shop.id)
        XCTAssertNil(state.entries[shop.id])
    }
}
