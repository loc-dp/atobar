import XCTest
@testable import AtoCore

final class ProcessGroupingTests: XCTestCase {
    private let app = "/Applications/Visual Studio Code.app"
    private let mib: UInt64 = 1_048_576

    private func member(
        _ pid: Int32, _ path: String?, name: String? = nil, cpu: Double = 0, mem: UInt64 = 0,
        read: Double = 0, write: Double = 0, uid: UInt32 = 501
    ) -> GroupMember {
        GroupMember(
            rates: ProcessRates(
                pid: pid, cpuPercent: cpu, footprintBytes: mem,
                diskReadBytesPerSec: read, diskWriteBytesPerSec: write
            ),
            name: name ?? "p\(pid)",
            identity: ProcessIdentity(pid: pid, startTime: UInt64(pid) * 10, uid: uid, path: path)
        )
    }

    private func info(_ bundle: String) -> AppBundleInfo {
        AppBundleInfo(bundlePath: bundle, displayName: "Code", bundleIdentifier: "com.microsoft.VSCode", executableName: "Electron")
    }

    private func vscode() -> [GroupMember] {
        [
            member(10, "\(app)/Contents/MacOS/Electron", name: "Electron", cpu: 5),
            member(11, "\(app)/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)",
                   name: "Code Helper (Plugin)", cpu: 20),
            member(12, "/opt/homebrew/bin/node", name: "node", cpu: 30),
        ]
    }

    func testHelpersFoldIntoApp() throws {
        let groups = ProcessGrouping.groups(vscode(), bundleInfo: info)
        XCTAssertEqual(groups.count, 2)
        let appGroup = try XCTUnwrap(groups.first { $0.id == app })
        XCTAssertEqual(appGroup.displayName, "Code")
        XCTAssertEqual(appGroup.bundleIdentifier, "com.microsoft.VSCode")
        XCTAssertEqual(appGroup.memberCount, 2)
        XCTAssertEqual(appGroup.cpuPercent, 25, accuracy: 1e-9)
        XCTAssertEqual(appGroup.primaryPID, 10)
        XCTAssertTrue(appGroup.isApp)
        XCTAssertEqual(Set(appGroup.children.map(\.pid)), [10, 11])
        XCTAssertEqual(appGroup.children.first { $0.pid == 11 }?.startTime, 110)

        let node = try XCTUnwrap(groups.first { $0.id == "pid:12" })
        XCTAssertEqual(node.displayName, "node")
        XCTAssertNil(node.bundlePath)
        XCTAssertFalse(node.isApp)
        XCTAssertEqual(node.memberCount, 1)
        XCTAssertEqual(node.primaryPID, 12)
    }

    func testHomebrewFrameworkPythonIsStandalone() {
        let python = "/opt/homebrew/Cellar/python@3.14/3.14.0/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"
        let groups = ProcessGrouping.groups(
            [member(40, python, name: "Python", cpu: 1), member(41, python, name: "Python", cpu: 2)],
            bundleInfo: { _ in
                XCTFail("a framework Python must not read a bundle")
                return self.info("")
            })
        XCTAssertEqual(Set(groups.map(\.id)), ["pid:40", "pid:41"])
        XCTAssertFalse(groups.contains(where: \.isApp))
    }

    func testGroupingUsesTheMemberHelperBundle() {
        // The bundle is resolved once per process lifetime (cached with the identity); grouping
        // trusts the member's value instead of walking the path again.
        let cached = GroupMember(
            rates: ProcessRates(pid: 5, cpuPercent: 1, footprintBytes: 0, diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0),
            name: "x", identity: ProcessIdentity(pid: 5, startTime: 50, uid: 501, path: "/opt/homebrew/bin/x"),
            helperBundle: app
        )
        XCTAssertEqual(ProcessGrouping.groups([cached], bundleInfo: info).map(\.id), [app])
        // The plain initialiser resolves it from the path.
        XCTAssertEqual(member(6, "\(app)/Contents/MacOS/Electron").helperBundle, app)
        XCTAssertNil(member(7, "/opt/homebrew/bin/node").helperBundle)
    }

    func testToolchainInsideBundleStaysStandalone() {
        let clang = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
        let groups = ProcessGrouping.groups([member(77, clang, name: "clang", cpu: 3)], bundleInfo: { _ in
            XCTFail("a standalone process must not read a bundle")
            return self.info("")
        })
        XCTAssertEqual(groups.map(\.id), ["pid:77"])
        XCTAssertNil(groups[0].bundlePath)
    }

    func testPrimaryPIDFallsBackToLowestMember() throws {
        let members = [
            member(31, "\(app)/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", cpu: 1),
            member(30, "\(app)/Contents/Frameworks/Other.app/Contents/MacOS/Other", cpu: 1, uid: 502),
        ]
        let groups = ProcessGrouping.groups(members, bundleInfo: info)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].primaryPID, 30)
        XCTAssertEqual(groups[0].uid, 502)
    }

    func testPrimaryPIDIgnoresNilExecutableName() {
        let members = [member(5, "\(app)/Contents/MacOS/Electron"), member(4, "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H")]
        let noExec: (String) -> AppBundleInfo = {
            AppBundleInfo(bundlePath: $0, displayName: "Code", bundleIdentifier: nil, executableName: nil)
        }
        XCTAssertEqual(ProcessGrouping.groups(members, bundleInfo: noExec)[0].primaryPID, 4)
    }

    func testGroupUIDIsThePrimarys() {
        let members = [
            member(10, "\(app)/Contents/MacOS/Electron", uid: 501),
            member(2, "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H", uid: 0),
        ]
        let g = ProcessGrouping.groups(members, bundleInfo: info)[0]
        XCTAssertEqual(g.primaryPID, 10)
        XCTAssertEqual(g.uid, 501)
    }

    func testMemoryAndDiskSum() {
        let members = [
            member(10, "\(app)/Contents/MacOS/Electron", mem: 100 * mib, read: 1, write: 10),
            member(11, "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H", mem: 50 * mib, read: 2, write: 20),
        ]
        let g = ProcessGrouping.groups(members, bundleInfo: info)[0]
        XCTAssertEqual(g.memoryBytes, 150 * mib)
        XCTAssertEqual(g.diskReadBytesPerSec, 3, accuracy: 1e-9)
        XCTAssertEqual(g.diskWriteBytesPerSec, 30, accuracy: 1e-9)
    }

    func testTopListsSortChildrenPerMetric() throws {
        let members = [
            member(10, "\(app)/Contents/MacOS/Electron", name: "A", cpu: 10, mem: 1024 * mib),
            member(11, "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H", name: "B", cpu: 1, mem: 2048 * mib),
        ]
        let lists = ProcessPass.make(groups: ProcessGrouping.groups(members, bundleInfo: info))
        XCTAssertEqual(try XCTUnwrap(lists.topCPU.first).children.map(\.name), ["A", "B"])
        XCTAssertEqual(try XCTUnwrap(lists.topMemory.first).children.map(\.name), ["B", "A"])
    }

    func testChildrenCappedAtTen() throws {
        let members = (0..<12).map {
            member(Int32(100 + $0), "\(app)/Contents/Frameworks/H\($0).app/Contents/MacOS/H", cpu: Double($0 + 1))
        }
        let groups = ProcessGrouping.groups(members, bundleInfo: info)
        XCTAssertEqual(groups[0].memberCount, 12)
        let top = try XCTUnwrap(ProcessPass.make(groups: groups).topCPU.first)
        XCTAssertEqual(top.memberCount, 12)
        XCTAssertEqual(top.children.count, ProcessGrouping.maxChildren)
        // The two smallest are the ones cut.
        XCTAssertEqual(top.children.last?.cpuPercent, 3)
    }

    func testGroupThresholds() {
        let a = ProcessGroup(
            id: "pid:1", displayName: "a", bundlePath: nil, bundleIdentifier: nil, primaryPID: 1, uid: 0,
            memberCount: 1, cpuPercent: 0.04, memoryBytes: mib
        )
        let b = ProcessGroup(
            id: "pid:2", displayName: "b", bundlePath: nil, bundleIdentifier: nil, primaryPID: 2, uid: 0,
            memberCount: 1, cpuPercent: 0.05, memoryBytes: mib + 1
        )
        let lists = ProcessPass.make(groups: [a, b])
        XCTAssertEqual(lists.topCPU.map(\.id), ["pid:2"])
        XCTAssertEqual(lists.topMemory.map(\.id), ["pid:2"])
        XCTAssertTrue(lists.topDisk.isEmpty)
    }

    func testThresholdsApplyToGroupSums() {
        // Each member is under the CPU threshold; the group sum is over it.
        let members = [
            member(10, "\(app)/Contents/MacOS/Electron", cpu: 0.03),
            member(11, "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H", cpu: 0.03),
        ]
        let lists = ProcessPass.make(groups: ProcessGrouping.groups(members, bundleInfo: info))
        XCTAssertEqual(lists.topCPU.map(\.id), [app])
    }

    func testListsAreLimitedToEight() {
        let members = (1...12).map { member(Int32($0), "/usr/bin/p\($0)", cpu: Double($0)) }
        let lists = ProcessPass.make(groups: ProcessGrouping.groups(members, bundleInfo: info))
        XCTAssertEqual(lists.topCPU.count, 8)
    }

    func testProcessSeriesStringKeys() {
        var s = ProcessSeries()
        s.record([(id: "/Applications/Code.app", value: 1)])
        s.record([(id: "/Applications/Code.app", value: 2)])
        XCTAssertEqual(s.values(for: "/Applications/Code.app"), [1, 2])
    }

    func testSeriesFollowsAppAcrossHelperPIDChange() {
        func snapshot(helperPID: Int32, cpu: Double) -> TelemetrySnapshot {
            let members = [
                member(10, "\(app)/Contents/MacOS/Electron", cpu: cpu),
                member(helperPID, "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H", cpu: cpu),
            ]
            var s = TelemetrySnapshot()
            s.cpu.topProcesses = ProcessPass.make(groups: ProcessGrouping.groups(members, bundleInfo: info)).topCPU
            return s
        }
        var store = HistoryStore()
        store.record(snapshot(helperPID: 11, cpu: 1))
        store.record(snapshot(helperPID: 99, cpu: 2))
        XCTAssertEqual(store.processCPU.values(for: app), [2, 4])
    }

    func testNetworkSeriesUsesPIDKey() {
        var s = TelemetrySnapshot()
        s.network.topProcesses = [ProcessStat(pid: 7, name: "curl", netBytesPerSec: 500)]
        var store = HistoryStore()
        store.record(s)
        XCTAssertEqual(store.processNetwork.values(for: "pid:7"), [500])
    }

    func testStandaloneGroupCarriesItsMemberAsOnlyChild() throws {
        let g = ProcessGrouping.groups([member(12, "/opt/homebrew/bin/node", name: "node", cpu: 2, mem: 5 * mib, uid: 502)], bundleInfo: info)[0]
        XCTAssertEqual(g.id, "pid:12")
        let child = try XCTUnwrap(g.children.first)
        XCTAssertEqual(g.children.count, 1)
        XCTAssertEqual(child.pid, 12)
        XCTAssertEqual(child.startTime, 120)
        XCTAssertEqual(child.uid, 502)
        XCTAssertEqual(child.cpuPercent, 2)
        XCTAssertEqual(child.memoryBytes, 5 * mib)
        // The list keeps the child through make().
        let top = ProcessPass.make(groups: [g]).topCPU
        XCTAssertEqual(top.first?.children.first?.startTime, 120)
    }

    func testExecutablePathIsCarriedForAppAndStandaloneChildren() throws {
        let helperPath = "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H"
        let groups = ProcessGrouping.groups(
            [member(10, "\(app)/Contents/MacOS/Electron"), member(11, helperPath), member(12, "/opt/homebrew/bin/node"), member(13, nil)],
            bundleInfo: info
        )
        let appGroup = try XCTUnwrap(groups.first { $0.id == app })
        XCTAssertEqual(appGroup.children.first { $0.pid == 10 }?.executablePath, "\(app)/Contents/MacOS/Electron")
        XCTAssertEqual(appGroup.children.first { $0.pid == 11 }?.executablePath, helperPath)
        XCTAssertEqual(groups.first { $0.id == "pid:12" }?.children.first?.executablePath, "/opt/homebrew/bin/node")
        XCTAssertNil(groups.first { $0.id == "pid:13" }?.children.first?.executablePath)
    }

    func testGroupCarriesThePrimarysStartTime() throws {
        let groups = ProcessGrouping.groups(vscode(), bundleInfo: info)
        XCTAssertEqual(try XCTUnwrap(groups.first { $0.id == app }).primaryStartTime, 100)
        XCTAssertEqual(try XCTUnwrap(groups.first { $0.id == "pid:12" }).primaryStartTime, 120)
        // The lowest-PID fallback primary too.
        let fallback = ProcessGrouping.groups([
            member(31, "\(app)/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
            member(30, "\(app)/Contents/Frameworks/Other.app/Contents/MacOS/Other"),
        ], bundleInfo: info)
        XCTAssertEqual(fallback[0].primaryStartTime, 300)
    }

    func testPrimaryStartTimeSurvivesTheChildCapAndCodable() throws {
        // The primary has the lowest metric, so the 10-child cap drops it from the list.
        var members = [member(10, "\(app)/Contents/MacOS/Electron", cpu: 0)]
        for pid in 20..<40 { members.append(member(Int32(pid), "\(app)/Contents/Frameworks/H.app/Contents/MacOS/H", cpu: Double(pid))) }
        let group = ProcessPass.make(groups: ProcessGrouping.groups(members, bundleInfo: info)).topCPU[0]
        XCTAssertFalse(group.children.contains { $0.pid == 10 })
        XCTAssertEqual(group.primaryPID, 10)
        XCTAssertEqual(group.primaryStartTime, 100)
        let decoded = try JSONDecoder().decode(ProcessGroup.self, from: JSONEncoder().encode(group))
        XCTAssertEqual(decoded, group)
        XCTAssertEqual(decoded.primaryStartTime, 100)
    }

    func testWithIdentityFillsStartTimeUIDAndPath() {
        let stat = ProcessStat(pid: 7, name: "curl", netBytesPerSec: 500)
            .withIdentity(startTime: 70, uid: 501, executablePath: "/usr/bin/curl")
        XCTAssertEqual(stat.startTime, 70)
        XCTAssertEqual(stat.uid, 501)
        XCTAssertEqual(stat.executablePath, "/usr/bin/curl")
        XCTAssertEqual(stat.netBytesPerSec, 500)
    }

    func testStandaloneIDFormat() {
        XCTAssertEqual(ProcessGroup.standaloneID(pid: 42), "pid:42")
    }
}
