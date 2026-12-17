import XCTest
@testable import AtoCore

final class LaunchTurnTests: XCTestCase {
    private let me = ProcessIdentity(pid: 500, startTime: 9_000, uid: 501, path: nil)

    private func copy(_ pid: Int32, started: UInt64, uid: UInt32 = 501) -> ProcessIdentity {
        ProcessIdentity(pid: pid, startTime: started, uid: uid, path: nil)
    }

    private func decide(
        _ others: [ProcessIdentity], replaces: Int32? = nil, waited: TimeInterval = 0
    ) -> LaunchTurn.Decision {
        LaunchTurn.decide(me: me, others: others, replaces: replaces, waited: waited)
    }

    func testAloneStarts() {
        XCTAssertEqual(decide([]), .start)
        XCTAssertEqual(decide([me]), .start, "itself is no other copy")
    }

    /// The older copy may be on its way out, so it gets 15 s before this one gives way to it.
    func testAnOlderCopyIsWaitedForThenWins() {
        let old = copy(300, started: 1_000)
        XCTAssertEqual(decide([old]), .wait)
        XCTAssertEqual(decide([old], waited: 14.9), .wait)
        XCTAssertEqual(decide([old], waited: 15), .giveWay(to: 300))
    }

    /// Two copies started at once: the newer one gives way, so one of them always stays.
    func testOnlyOlderCopiesCount() {
        XCTAssertEqual(decide([copy(700, started: 10_000)], waited: 60), .start)
        XCTAssertEqual(decide([copy(400, started: 9_000)], waited: 60), .giveWay(to: 400), "the same moment, the lower pid")
        XCTAssertEqual(decide([copy(600, started: 9_000)], waited: 60), .start)
        XCTAssertEqual(
            decide([copy(700, started: 10_000), copy(300, started: 2_000), copy(200, started: 1_000)], waited: 60),
            .giveWay(to: 200)
        )
    }

    func testAnotherUsersCopyDoesNotCount() {
        XCTAssertEqual(decide([copy(300, started: 1_000, uid: 502)], waited: 60), .start)
    }

    /// Relaunching says which copy is ending, and that one is waited for as long as it takes.
    func testTheReplacedCopyIsWaitedForWithoutALimit() {
        let old = copy(300, started: 1_000)
        XCTAssertEqual(decide([old], replaces: 300, waited: 3_600), .wait)
        XCTAssertEqual(decide([], replaces: 300, waited: 3_600), .start)
        // Any other older copy is still one to give way to.
        XCTAssertEqual(decide([copy(200, started: 500)], replaces: 300, waited: 20), .giveWay(to: 200))
    }

    func testTheReplacedCopyComesFromTheArguments() {
        XCTAssertEqual(LaunchTurn.replacedCopy(in: ["/Applications/AtoBar.app/Contents/MacOS/AtoBar", "--replaces", "321"]), 321)
        XCTAssertNil(LaunchTurn.replacedCopy(in: ["AtoBar"]))
        XCTAssertNil(LaunchTurn.replacedCopy(in: ["AtoBar", "--replaces"]))
        XCTAssertNil(LaunchTurn.replacedCopy(in: ["AtoBar", "--replaces", "abc"]))
        XCTAssertNil(LaunchTurn.replacedCopy(in: ["AtoBar", "--replaces", "0"]))
    }

    /// `-n` starts a new copy even while the old one still quits, and the new one knows which one that is.
    func testRelaunchStartsANewCopyThatWaits() {
        let arguments = LaunchTurn.relaunchArguments(appPath: "/Applications/AtoBar.app", pid: 321)
        XCTAssertEqual(arguments.first, "-c")
        XCTAssertEqual(Array(arguments.dropFirst(2)), ["/Applications/AtoBar.app", "321"])
        let script = arguments[1]
        XCTAssertTrue(script.contains("/usr/bin/open -n \"$0\" --args --replaces \"$1\""), script)
        XCTAssertFalse(script.contains("AtoBar.app"), "the path goes in as an argument")
    }
}
