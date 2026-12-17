import XCTest
import Darwin
@testable import AtoCore

private extension ProcessTarget {
    func with(pid: Int32? = nil, startTime: UInt64? = nil, uid: UInt32? = nil,
              executablePath: String? = nil, bundleIdentifier: String? = nil) -> ProcessTarget {
        ProcessTarget(pid: pid ?? self.pid, startTime: startTime ?? self.startTime, uid: uid ?? self.uid,
                      executablePath: executablePath ?? self.executablePath,
                      bundleIdentifier: bundleIdentifier ?? self.bundleIdentifier)
    }
}

/// Thread-safe recorder for the injected `send` closure.
private final class SendRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(Int32, Int32)] = []
    func record(_ pid: Int32, _ sig: Int32) { lock.lock(); calls.append((pid, sig)); lock.unlock() }
    var all: [(Int32, Int32)] { lock.lock(); defer { lock.unlock() }; return calls }
}

final class ProcessActionTests: XCTestCase {
    private let node = ProcessTarget(pid: 500, startTime: 7, uid: 501,
                                     executablePath: "/opt/homebrew/bin/node", bundleIdentifier: nil)

    func testOutermostBundle() {
        XCTAssertEqual(ProcessAppResolver.outermostBundle(forExecutable: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"),
                       "/Applications/Visual Studio Code.app")
        XCTAssertNil(ProcessAppResolver.outermostBundle(forExecutable: "/opt/homebrew/bin/node"))
    }

    func testHelperRule() {
        XCTAssertEqual(ProcessAppResolver.helperBundle(forExecutable: "/Applications/Docker.app/Contents/MacOS/com.docker.backend"), "/Applications/Docker.app")
        XCTAssertEqual(ProcessAppResolver.helperBundle(forExecutable: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/A/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"), "/Applications/Google Chrome.app")
        XCTAssertNil(ProcessAppResolver.helperBundle(forExecutable: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"))
        XCTAssertNil(ProcessAppResolver.helperBundle(forExecutable: "/Applications/Docker.app/Contents/Resources/bin/docker"))
        XCTAssertNil(ProcessAppResolver.helperBundle(forExecutable: "/opt/homebrew/bin/node"))
    }

    private let homebrewPython = "/opt/homebrew/Cellar/python@3.14/3.14.0/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"
    private let xcodePython = "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"

    func testAppInsideFrameworkWithoutEnclosingAppIsNotAHelper() {
        // Homebrew / python.org framework builds run from Python.app inside Python.framework.
        XCTAssertNil(ProcessAppResolver.helperBundle(forExecutable: homebrewPython))
        XCTAssertNil(ProcessAppResolver.helperBundle(forExecutable: "/Library/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python"))
    }

    func testXcodeFrameworkPythonStaysStandalone() {
        // Outermost .app is Xcode.app and Contents/Developer is not a helper location.
        XCTAssertNil(ProcessAppResolver.helperBundle(forExecutable: xcodePython))
    }

    func testChromeHelperInsideFrameworkStillFoldsIntoChrome() {
        XCTAssertEqual(ProcessAppResolver.helperBundle(forExecutable: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/A/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"),
                       "/Applications/Google Chrome.app")
    }

    func testPolicyRefusals() {
        XCTAssertTrue(ProcessActionPolicy.allows(node, ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(pid: 1), ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(pid: 0), ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(pid: -5), ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(pid: 99), ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(uid: 0), ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(uid: 502), ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(bundleIdentifier: "com.apple.finder"), ownUID: 501, ownPID: 99))
        XCTAssertFalse(ProcessActionPolicy.allows(node.with(executablePath: "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter"), ownUID: 501, ownPID: 99))
        XCTAssertTrue(ProcessActionPolicy.allows(node.with(bundleIdentifier: "com.apple.Safari"), ownUID: 501, ownPID: 99))
    }

    func testProtectedBundleIDsAreAllRefused() {
        XCTAssertEqual(ProcessActionPolicy.protectedBundleIDs, [
            "com.apple.finder", "com.apple.dock", "com.apple.SystemUIServer", "com.apple.WindowManager",
            "com.apple.loginwindow", "com.apple.controlcenter", "com.apple.Spotlight", "com.apple.notificationcenterui",
        ])
        for id in ProcessActionPolicy.protectedBundleIDs {
            XCTAssertFalse(ProcessActionPolicy.allows(node.with(bundleIdentifier: id), ownUID: 501, ownPID: 99), id)
        }
    }

    func testSystemExecutable() {
        XCTAssertTrue(ProcessActionPolicy.isSystemExecutable("/usr/sbin/sshd"))
        XCTAssertTrue(ProcessActionPolicy.isSystemExecutable("/bin/zsh"))
        XCTAssertTrue(ProcessActionPolicy.isSystemExecutable("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"))
        XCTAssertTrue(ProcessActionPolicy.isSystemExecutable("/sbin/launchd"))
        XCTAssertFalse(ProcessActionPolicy.isSystemExecutable("/usr/local/bin/redis-server"))
        XCTAssertFalse(ProcessActionPolicy.isSystemExecutable("/opt/homebrew/bin/node"))
        XCTAssertFalse(ProcessActionPolicy.isSystemExecutable(nil))
    }

    func testSignalSendsWhenStartTimeMatches() {
        let rec = SendRecorder()
        let s = ProcessSignaller(currentStartTime: { _ in 7 }, send: { rec.record($0, $1); return 0 })
        XCTAssertEqual(s.signal(SIGTERM, to: node), .sent)
        XCTAssertEqual(rec.all.count, 1)
        XCTAssertEqual(rec.all.first?.0, 500)
        XCTAssertEqual(rec.all.first?.1, SIGTERM)
    }

    func testSignalSkipsReplacedProcess() {
        let rec = SendRecorder()
        let s = ProcessSignaller(currentStartTime: { _ in 8 }, send: { rec.record($0, $1); return 0 })
        XCTAssertEqual(s.signal(SIGTERM, to: node), .replaced)
        XCTAssertTrue(rec.all.isEmpty)
    }

    func testSignalReportsGone() {
        let rec = SendRecorder()
        let s = ProcessSignaller(currentStartTime: { _ in nil }, send: { rec.record($0, $1); return 0 })
        XCTAssertEqual(s.signal(SIGKILL, to: node), .gone)
        XCTAssertTrue(rec.all.isEmpty)
    }

    func testSignalReportsErrno() {
        let s = ProcessSignaller(currentStartTime: { _ in 7 }, send: { _, _ in EPERM })
        XCTAssertEqual(s.signal(SIGTERM, to: node), .failed(EPERM))
    }

    func testSignalTreatsESRCHAsGone() {
        let s = ProcessSignaller(currentStartTime: { _ in 7 }, send: { _, _ in ESRCH })
        XCTAssertEqual(s.signal(SIGTERM, to: node), .gone)
    }

    func testSignalRefusesPidZeroAndNegative() {
        let rec = SendRecorder()
        // A start time that matches for any pid: only the pid guard can stop these.
        let s = ProcessSignaller(currentStartTime: { _ in 7 }, send: { rec.record($0, $1); return 0 })
        for pid: Int32 in [0, -1, 1] {
            let target = ProcessTarget(pid: pid, startTime: 7, uid: 501, executablePath: nil, bundleIdentifier: nil)
            XCTAssertEqual(s.signal(SIGKILL, to: target), .failed(EINVAL), "pid \(pid)")
        }
        XCTAssertTrue(rec.all.isEmpty)
    }

    func testIsAlive() {
        XCTAssertTrue(ProcessSignaller(currentStartTime: { _ in 7 }, send: { _, _ in 0 }).isAlive(node))
        XCTAssertFalse(ProcessSignaller(currentStartTime: { _ in 8 }, send: { _, _ in 0 }).isAlive(node))
        XCTAssertFalse(ProcessSignaller(currentStartTime: { _ in nil }, send: { _, _ in 0 }).isAlive(node))
    }

    func testLiveIdentityOfSelf() throws {
        let me = try XCTUnwrap(ProcessIdentityReader.read(pid: getpid()))
        XCTAssertEqual(me.uid, getuid())
        XCTAssertGreaterThan(me.startTime, 0)
        XCTAssertNotNil(me.path)
        XCTAssertEqual(ProcessIdentityReader.startTime(pid: getpid()), me.startTime)
    }

    func testIdentityOfMissingProcessIsNil() {
        XCTAssertNil(ProcessIdentityReader.read(pid: 999_999))
        XCTAssertNil(ProcessIdentityReader.startTime(pid: 999_999))
    }

    func testAppInfoFallsBackToFileName() {
        let info = ProcessAppResolver.info(bundlePath: "/nonexistent/Fake Thing.app")
        XCTAssertEqual(info.bundlePath, "/nonexistent/Fake Thing.app")
        XCTAssertEqual(info.displayName, "Fake Thing")
        XCTAssertNil(info.bundleIdentifier)
    }

    // MARK: - QuitPlanner

    private func stat(_ pid: Int32, uid: UInt32 = 501, path: String? = nil, start: UInt64? = nil) -> ProcessStat {
        ProcessStat(pid: pid, name: "p\(pid)", startTime: start ?? UInt64(pid) * 10, uid: uid, executablePath: path)
    }

    private func appGroup(children: [ProcessStat], primary: Int32 = 10, uid: UInt32 = 501,
                          bundleID: String? = "com.example.App", memberCount: Int? = nil,
                          primaryStart: UInt64? = nil) -> ProcessGroup {
        ProcessGroup(id: "/Applications/Example.app", displayName: "Example", bundlePath: "/Applications/Example.app",
                     bundleIdentifier: bundleID, primaryPID: primary, uid: uid,
                     primaryStartTime: primaryStart ?? UInt64(primary) * 10,
                     memberCount: memberCount ?? children.count, children: children)
    }

    private func targets(_ stats: [ProcessStat]) -> [ProcessTarget] { stats.map(\.actionTarget) }

    func testQuitPlanForRunningApp() {
        let kids = [stat(10), stat(11), stat(12)]
        let plan = QuitPlanner.plan(for: appGroup(children: kids), hasRunningApp: true, members: targets(kids),
                                    ownUID: 501, ownPID: 99)
        XCTAssertEqual(plan, .terminateApp(primaryPID: 10, survivors: targets([kids[1], kids[2]])))
    }

    func testQuitPlanForAppWithoutRunningApp() {
        let kids = [stat(10), stat(11)]
        let plan = QuitPlanner.plan(for: appGroup(children: kids), hasRunningApp: false, members: targets(kids),
                                    ownUID: 501, ownPID: 99)
        XCTAssertEqual(plan, .signalEach(targets(kids)))
    }

    func testQuitPlanUsesMembersBeyondDisplayChildren() {
        // Only the primary is displayed, but the live scan found two more helpers.
        let shown = [stat(10)]
        let members = targets([stat(10), stat(11), stat(12)])
        let plan = QuitPlanner.plan(for: appGroup(children: shown, memberCount: 3), hasRunningApp: true,
                                    members: members, ownUID: 501, ownPID: 99)
        XCTAssertEqual(plan, .terminateApp(primaryPID: 10, survivors: Array(members.dropFirst())))
    }

    func testQuitPlanForCLI() {
        let node = stat(500, path: "/opt/homebrew/bin/node")
        let group = ProcessGroup(id: ProcessGroup.standaloneID(pid: 500), displayName: "node", bundlePath: nil,
                                 bundleIdentifier: nil, primaryPID: 500, uid: 501, memberCount: 1, children: [node])
        let plan = QuitPlanner.plan(for: group, hasRunningApp: false, members: targets([node]), ownUID: 501, ownPID: 99)
        XCTAssertEqual(plan, .signalEach(targets([node])))
    }

    func testStandaloneGroupNeverTerminatesAnApp() {
        let node = stat(500, path: "/opt/homebrew/bin/node")
        let group = ProcessGroup(id: ProcessGroup.standaloneID(pid: 500), displayName: "node", bundlePath: nil,
                                 bundleIdentifier: nil, primaryPID: 500, uid: 501, memberCount: 1, children: [node])
        let plan = QuitPlanner.plan(for: group, hasRunningApp: true, members: targets([node]), ownUID: 501, ownPID: 99)
        XCTAssertEqual(plan, .signalEach(targets([node])))
    }

    func testQuitPlanRefusedForProtectedApp() {
        let kids = [stat(10), stat(11)]
        let group = appGroup(children: kids, bundleID: "com.apple.finder")
        XCTAssertNil(QuitPlanner.plan(for: group, hasRunningApp: true, members: targets(kids), ownUID: 501, ownPID: 99))
        XCTAssertNil(QuitPlanner.plan(for: group, hasRunningApp: false, members: targets(kids), ownUID: 501, ownPID: 99))
    }

    func testQuitPlanRefusedForRootGroup() {
        let kids = [stat(10, uid: 0), stat(11, uid: 0)]
        let group = appGroup(children: kids, uid: 0)
        XCTAssertNil(QuitPlanner.plan(for: group, hasRunningApp: true, members: targets(kids), ownUID: 501, ownPID: 99))
    }

    func testQuitPlanRefusedWhenPrimaryChildIsRootEvenIfGroupUIDIsOurs() {
        // The primary's own child says root: the guard looks at the child, not only the group field.
        let kids = [stat(10, uid: 0), stat(11)]
        XCTAssertNil(QuitPlanner.plan(for: appGroup(children: kids), hasRunningApp: false, members: targets(kids),
                                      ownUID: 501, ownPID: 99))
    }

    func testQuitPlanRefusedForOwnProcess() {
        let kids = [stat(99)]
        XCTAssertNil(QuitPlanner.plan(for: appGroup(children: kids, primary: 99), hasRunningApp: true,
                                      members: targets(kids), ownUID: 501, ownPID: 99))
    }

    func testPrimaryOutsideDisplayedChildrenIsJudgedByGroupFields() {
        // Primary not among the displayed children: built from the group's pid/uid and bundle path.
        let kids = [stat(11)]
        XCTAssertNotNil(QuitPlanner.plan(for: appGroup(children: kids), hasRunningApp: false, members: targets(kids),
                                         ownUID: 501, ownPID: 99))
        XCTAssertNil(QuitPlanner.plan(for: appGroup(children: kids, uid: 0), hasRunningApp: false,
                                      members: targets(kids), ownUID: 501, ownPID: 99))
    }

    func testSurvivorsExcludeRefusedChildren() {
        let kids = [stat(10), stat(11, uid: 0), stat(12), stat(99)]
        let group = appGroup(children: kids)
        let running = QuitPlanner.plan(for: group, hasRunningApp: true, members: targets(kids), ownUID: 501, ownPID: 99)
        XCTAssertEqual(running, .terminateApp(primaryPID: 10, survivors: targets([kids[2]])))
        let each = QuitPlanner.plan(for: group, hasRunningApp: false, members: targets(kids), ownUID: 501, ownPID: 99)
        XCTAssertEqual(each, .signalEach(targets([kids[0], kids[2]])))
    }

    func testNoMembersAndNoRunningAppGivesNoPlan() {
        XCTAssertNil(QuitPlanner.plan(for: appGroup(children: [stat(10)]), hasRunningApp: false, members: [],
                                      ownUID: 501, ownPID: 99))
    }

    // MARK: - Primary identity check

    func testLivePrimaryWithMatchingStartTimeIsTerminated() {
        let members = targets([stat(10), stat(11)])
        let r = QuitPlanner.resolve(for: appGroup(children: [], primary: 10, memberCount: 2), hasRunningApp: true,
                                    members: members, ownUID: 501, ownPID: 99)
        XCTAssertEqual(r, .plan(.terminateApp(primaryPID: 10, survivors: [members[1]])))
    }

    func testLivePrimaryWithDifferentStartTimeIsNeverTerminated() {
        // Same PID, different process: the primary is not in the (capped) displayed children,
        // so only the group's own start time can tell.
        let reused = stat(10, start: 555)
        let members = targets([reused, stat(11)])
        let group = appGroup(children: [stat(11)], primary: 10, memberCount: 2)
        XCTAssertEqual(QuitPlanner.resolve(for: group, hasRunningApp: true, members: members, ownUID: 501, ownPID: 99), .gone)
        XCTAssertNil(QuitPlanner.plan(for: group, hasRunningApp: true, members: members, ownUID: 501, ownPID: 99))
    }

    func testAbsentPrimaryIsNotTerminatedButHelpersStillAre() {
        let members = targets([stat(11), stat(12)])
        let group = appGroup(children: [stat(11)], primary: 10, memberCount: 3)
        XCTAssertEqual(QuitPlanner.resolve(for: group, hasRunningApp: true, members: members, ownUID: 501, ownPID: 99),
                       .plan(.signalEach(members)))
        XCTAssertEqual(QuitPlanner.resolve(for: group, hasRunningApp: true, members: [], ownUID: 501, ownPID: 99), .gone)
    }

    func testUnknownPrimaryStartTimeIsNotTerminated() {
        let members = targets([stat(10), stat(11)])
        // No start time on the group and the primary is not a displayed child: nothing to compare.
        let group = appGroup(children: [stat(11)], primary: 10, memberCount: 2, primaryStart: 0)
        // The unverifiable primary is left alone; its helpers are signalled.
        XCTAssertEqual(QuitPlanner.resolve(for: group, hasRunningApp: true, members: members, ownUID: 501, ownPID: 99),
                       .plan(.signalEach([members[1]])))
    }

    func testEmptyScanWithoutRunningAppIsGoneNotRefused() {
        let group = appGroup(children: [stat(10)])
        XCTAssertEqual(QuitPlanner.resolve(for: group, hasRunningApp: false, members: [], ownUID: 501, ownPID: 99), .gone)
        // Members that exist but are all refused by the policy are a refusal, not "gone".
        let foreign = targets([stat(11, uid: 0)])
        XCTAssertEqual(QuitPlanner.resolve(for: group, hasRunningApp: false, members: foreign, ownUID: 501, ownPID: 99), .refused)
        // A policy refusal on the primary still wins.
        let root = appGroup(children: [stat(10, uid: 0)], uid: 0)
        XCTAssertEqual(QuitPlanner.resolve(for: root, hasRunningApp: false, members: [], ownUID: 501, ownPID: 99), .refused)
    }

    func testResolveForStandaloneGroupIgnoresRunningApp() {
        let node = stat(500, path: "/opt/homebrew/bin/node")
        let group = ProcessGroup(id: "pid:500", displayName: "node", bundlePath: nil, bundleIdentifier: nil,
                                 primaryPID: 500, uid: 501, primaryStartTime: node.startTime, memberCount: 1, children: [node])
        XCTAssertEqual(QuitPlanner.resolve(for: group, hasRunningApp: true, members: targets([node]), ownUID: 501, ownPID: 99),
                       .plan(.signalEach(targets([node]))))
    }

    func testQuitPlanForProcessRow() {
        let node = stat(500, path: "/opt/homebrew/bin/node")
        XCTAssertEqual(QuitPlanner.plan(for: node, executablePath: node.executablePath, ownUID: 501, ownPID: 99),
                       .signalEach([node.actionTarget]))
    }

    func testQuitPlanForProcessRowRefusals() {
        XCTAssertNil(QuitPlanner.plan(for: stat(500, uid: 0), executablePath: "/opt/homebrew/bin/node", ownUID: 501, ownPID: 99))
        XCTAssertNil(QuitPlanner.plan(for: stat(1), executablePath: "/sbin/launchd", ownUID: 501, ownPID: 99))
        XCTAssertNil(QuitPlanner.plan(for: stat(99), executablePath: nil, ownUID: 501, ownPID: 99))
        XCTAssertNil(QuitPlanner.plan(for: stat(500), executablePath: "/System/Library/CoreServices/Foo.app/Contents/MacOS/Foo",
                                      ownUID: 501, ownPID: 99))
    }

    // MARK: - Single-process rows that are regular apps

    func testProcessRowOfRegularAppTerminatesApp() {
        let app = stat(500, path: "/Applications/Xcode.app/Contents/Applications/Instruments.app/Contents/MacOS/Instruments")
        XCTAssertEqual(QuitPlanner.plan(for: app, executablePath: app.executablePath, isRegularApp: true, ownUID: 501, ownPID: 99),
                       .terminateApp(primaryPID: 500, survivors: []))
        XCTAssertEqual(QuitPlanner.resolve(for: app, executablePath: app.executablePath, isRegularApp: true,
                                           liveStartTime: app.startTime, ownUID: 501, ownPID: 99),
                       .plan(.terminateApp(primaryPID: 500, survivors: [])))
    }

    func testProcessRowOfRegularAppWithReusedPIDIsGone() {
        let app = stat(500, path: "/Applications/Example.app/Contents/MacOS/Example", start: 1234)
        XCTAssertEqual(QuitPlanner.resolve(for: app, executablePath: app.executablePath, isRegularApp: true,
                                           liveStartTime: 9999, ownUID: 501, ownPID: 99), .gone)
        XCTAssertEqual(QuitPlanner.resolve(for: app, executablePath: app.executablePath, isRegularApp: true,
                                           liveStartTime: nil, ownUID: 501, ownPID: 99), .gone)
        // An unknown scan-time start time can never be matched.
        let unknown = stat(500, path: app.executablePath, start: 0)
        XCTAssertEqual(QuitPlanner.resolve(for: unknown, executablePath: unknown.executablePath, isRegularApp: true,
                                           liveStartTime: 0, ownUID: 501, ownPID: 99), .gone)
    }

    func testProcessRowThatIsNotAnAppIsSignalled() {
        let node = stat(500, path: "/opt/homebrew/bin/node")
        XCTAssertEqual(QuitPlanner.resolve(for: node, executablePath: node.executablePath, isRegularApp: false,
                                           liveStartTime: nil, ownUID: 501, ownPID: 99),
                       .plan(.signalEach([node.actionTarget])))
    }

    func testForceQuitOfRegularAppProcessRowStillSignals() {
        let app = stat(500, path: "/Applications/Example.app/Contents/MacOS/Example")
        XCTAssertEqual(QuitPlanner.resolve(for: app, executablePath: app.executablePath, isRegularApp: true,
                                           liveStartTime: app.startTime, force: true, ownUID: 501, ownPID: 99),
                       .plan(.signalEach([app.actionTarget])))
    }

    func testPolicyStillRefusesRegularAppProcessRow() {
        let root = stat(500, uid: 0, path: "/Applications/Example.app/Contents/MacOS/Example")
        XCTAssertNil(QuitPlanner.plan(for: root, executablePath: root.executablePath, isRegularApp: true, ownUID: 501, ownPID: 99))
        XCTAssertEqual(QuitPlanner.resolve(for: root, executablePath: root.executablePath, isRegularApp: true,
                                           liveStartTime: root.startTime, ownUID: 501, ownPID: 99), .refused)
        let finder = stat(500, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")
        XCTAssertEqual(QuitPlanner.resolve(for: finder, executablePath: finder.executablePath, isRegularApp: true,
                                           liveStartTime: finder.startTime, ownUID: 501, ownPID: 99), .refused)
    }

    func testStandaloneProcessOfGroup() {
        let node = stat(500, path: "/opt/homebrew/bin/node")
        let standalone = ProcessGroup(id: "pid:500", displayName: "node", bundlePath: nil, bundleIdentifier: nil,
                                      primaryPID: 500, uid: 501, primaryStartTime: node.startTime, memberCount: 1, children: [node])
        XCTAssertEqual(QuitPlanner.standaloneProcess(of: standalone), node)
        XCTAssertNil(QuitPlanner.standaloneProcess(of: appGroup(children: [stat(10)])))
    }

    func testQuitPlanForProcessRowKeepsScanTimeStartTime() {
        let row = stat(500, path: "/opt/homebrew/bin/node", start: 1234)
        guard case .signalEach(let t)? = QuitPlanner.plan(for: row, executablePath: row.executablePath, ownUID: 501, ownPID: 99)
        else { return XCTFail("expected a plan") }
        XCTAssertEqual(t.first?.startTime, 1234)
    }

    func testProcessRowWithoutIdentityIsRefused() {
        // A network row from a tick without a process pass: uid 0 and start time 0.
        let row = ProcessStat(pid: 500, name: "curl", netBytesPerSec: 10)
        XCTAssertNil(QuitPlanner.plan(for: row, executablePath: row.executablePath, ownUID: 501, ownPID: 99))
    }

    // MARK: - ProcessGroupMembers

    func testLiveMembersOfMissingBundleIsEmpty() {
        XCTAssertEqual(ProcessGroupMembers.live(bundlePath: "/nonexistent/Nothing Here.app"), [])
    }

    func testLiveMembersFindsARealHelperProcess() throws {
        // A small program of our own placed in a fake app's Contents/MacOS, so it is a real helper.
        // It is not a copy of /bin/sleep: a re-signed copy of an Apple binary can be killed by the
        // system shortly after it starts, which made this test fail now and then on CI runners.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("atobar-members-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let macOS = dir.appendingPathComponent("Fake.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("idle.c")
        try "#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n".write(to: source, atomically: true, encoding: .utf8)
        let exe = macOS.appendingPathComponent("idle")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compile.arguments = ["-o", exe.path, source.path]
        compile.standardError = FileHandle.nullDevice
        do { try compile.run() } catch { throw XCTSkip("no C compiler: \(error)") }
        compile.waitUntilExit()
        try XCTSkipUnless(compile.terminationStatus == 0, "C compiler unavailable")

        let child = Process()
        child.executableURL = exe
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }

        // The path may be reported through /private; compare against what the kernel reports.
        let identity = try XCTUnwrap(ProcessIdentityReader.read(pid: child.processIdentifier))
        let bundle = try XCTUnwrap(identity.path.flatMap { ProcessAppResolver.helperBundle(forExecutable: $0) })
        // Says why the lookup below finds nothing, which a bare empty list would not.
        let listed = ProcessSampler.listPIDs()
        XCTAssertTrue(
            listed.contains(child.processIdentifier),
            "listPIDs gave \(listed.count) PIDs up to \(listed.max() ?? 0), the child is \(child.processIdentifier)")
        XCTAssertEqual(identity.uid, getuid(), "owner \(identity.uid), path \(identity.path ?? "nil"), bundle \(bundle)")
        let members = ProcessGroupMembers.live(bundlePath: bundle)
        // What the lookup saw for the child, step by step, in case it finds nothing.
        let again = ProcessIdentityReader.read(pid: child.processIdentifier)
        let seen = "again \(String(describing: again)), bundle there \(String(describing: again?.path.flatMap { ProcessAppResolver.helperBundle(forExecutable: $0) })), "
            + "later \(ProcessGroupMembers.live(bundlePath: bundle).count), own \(ProcessGroupMembers.live(bundlePath: bundle, ownUID: identity.uid).count)"
        XCTAssertEqual(
            members.map(\.pid), [child.processIdentifier],
            "bundle \(bundle); \(seen); child running \(child.isRunning)")
        XCTAssertEqual(members.first?.startTime, identity.startTime)
        XCTAssertEqual(members.first?.uid, getuid())
        // Another owner id keeps nothing, and a different bundle path matches nothing.
        XCTAssertTrue(ProcessGroupMembers.live(bundlePath: bundle, ownUID: getuid() &+ 12345).isEmpty)
        XCTAssertTrue(ProcessGroupMembers.live(bundlePath: bundle + "x").isEmpty)
    }
}
