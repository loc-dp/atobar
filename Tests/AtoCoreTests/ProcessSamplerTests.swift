import XCTest
import Darwin
@testable import AtoCore

final class ProcessSamplerTests: XCTestCase {
    private func raw(
        pid: Int32 = 100,
        start: UInt64 = 1,
        cpuNs: Double = 0,
        footprint: UInt64 = 0,
        read: UInt64 = 0,
        write: UInt64 = 0
    ) -> ProcessRawSample {
        ProcessRawSample(
            pid: pid, startTime: start, cpuTimeNanoseconds: cpuNs,
            footprintBytes: footprint, diskReadBytes: read, diskWriteBytes: write
        )
    }

    func testCPUPercentFromTwoPasses() {
        var tracker = ProcessDeltaTracker()
        _ = tracker.update([raw(cpuNs: 0)], elapsedSeconds: 1.0)
        let rates = tracker.update([raw(cpuNs: 500_000_000)], elapsedSeconds: 1.0)
        XCTAssertEqual(rates.count, 1)
        XCTAssertEqual(rates[0].cpuPercent, 50, accuracy: 1e-9)
    }

    func testReusedPidGivesNoRate() {
        var tracker = ProcessDeltaTracker()
        _ = tracker.update([raw(start: 1, cpuNs: 0, footprint: 5, read: 0, write: 0)], elapsedSeconds: 1.0)
        let rates = tracker.update(
            [raw(start: 2, cpuNs: 900_000_000, footprint: 7, read: 5_000_000, write: 5_000_000)],
            elapsedSeconds: 1.0
        )
        XCTAssertEqual(rates.count, 1)
        XCTAssertEqual(rates[0].cpuPercent, 0)
        XCTAssertEqual(rates[0].diskReadBytesPerSec, 0)
        XCTAssertEqual(rates[0].diskWriteBytesPerSec, 0)
        XCTAssertEqual(rates[0].footprintBytes, 7)
    }

    func testDiskRates() {
        var tracker = ProcessDeltaTracker()
        _ = tracker.update([raw(read: 0, write: 0)], elapsedSeconds: 1.0)
        let rates = tracker.update([raw(read: 2_000_000, write: 500_000)], elapsedSeconds: 2.0)
        XCTAssertEqual(rates[0].diskReadBytesPerSec, 1_000_000, accuracy: 1e-6)
        XCTAssertEqual(rates[0].diskWriteBytesPerSec, 250_000, accuracy: 1e-6)
    }

    func testZeroOrNegativeElapsedGivesNoRates() {
        for elapsed in [0.0, -1.0] {
            var tracker = ProcessDeltaTracker()
            _ = tracker.update([raw(cpuNs: 0, footprint: 9)], elapsedSeconds: 1.0)
            let rates = tracker.update([raw(cpuNs: 500_000_000, footprint: 9, read: 1_000)], elapsedSeconds: elapsed)
            XCTAssertEqual(rates.count, 1)
            XCTAssertEqual(rates[0].cpuPercent, 0)
            XCTAssertEqual(rates[0].diskReadBytesPerSec, 0)
            XCTAssertEqual(rates[0].footprintBytes, 9)
        }
    }

    func testVanishedProcessIsPruned() {
        var tracker = ProcessDeltaTracker()
        _ = tracker.update([raw(cpuNs: 0)], elapsedSeconds: 1.0)
        _ = tracker.update([], elapsedSeconds: 1.0)
        let rates = tracker.update([raw(cpuNs: 900_000_000)], elapsedSeconds: 1.0)
        XCTAssertEqual(rates.count, 1)
        XCTAssertEqual(rates[0].cpuPercent, 0)
    }

    func testCounterGoingBackwardsYieldsZero() {
        var tracker = ProcessDeltaTracker()
        _ = tracker.update([raw(cpuNs: 1_000_000_000, read: 1_000)], elapsedSeconds: 1.0)
        let rates = tracker.update([raw(cpuNs: 500_000_000, read: 10)], elapsedSeconds: 1.0)
        XCTAssertEqual(rates[0].cpuPercent, 0)
        XCTAssertEqual(rates[0].diskReadBytesPerSec, 0)
    }

    func testResetDropsBaselines() {
        var tracker = ProcessDeltaTracker()
        _ = tracker.update([raw(cpuNs: 0)], elapsedSeconds: 1.0)
        tracker.reset()
        let rates = tracker.update([raw(cpuNs: 500_000_000)], elapsedSeconds: 1.0)
        XCTAssertEqual(rates[0].cpuPercent, 0)
    }

    func testMachTimeConversionKeepsPrecision() {
        XCTAssertEqual(MachTime.nanoseconds(ticks: 1, numer: 125, denom: 3), 125.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(MachTime.nanoseconds(ticks: 3, numer: 125, denom: 3), 125, accuracy: 1e-9)
    }

    private func standaloneGroups(_ rates: [ProcessRates], names: [Int32: String] = [:]) -> [ProcessGroup] {
        let members = rates.map { r in
            GroupMember(
                rates: r,
                name: names[r.pid] ?? "pid \(r.pid)",
                identity: ProcessIdentity(pid: r.pid, startTime: 1, uid: 501, path: "/usr/bin/p\(r.pid)")
            )
        }
        return ProcessGrouping.groups(members, bundleInfo: { _ in fatalError("no bundles expected") })
    }

    func testTopListSelection() {
        var rates: [ProcessRates] = []
        var names: [Int32: String] = [:]
        for i in 1...12 {
            let pid = Int32(i)
            let diskRead: Double = i % 2 == 0 ? Double(i) : 0
            rates.append(
                ProcessRates(
                    pid: pid,
                    cpuPercent: Double(i),
                    footprintBytes: UInt64(i) * 1_048_576,
                    diskReadBytesPerSec: diskRead,
                    diskWriteBytesPerSec: 0
                )
            )
            names[pid] = "p\(i)"
        }
        let pass = ProcessPass.make(groups: standaloneGroups(rates, names: names))
        XCTAssertEqual(pass.topCPU.map { $0.primaryPID }, [12, 11, 10, 9, 8, 7, 6, 5])
        // footprint of pid 1 is exactly 1 MiB, which is dropped (<= 1 MiB)
        XCTAssertEqual(pass.topMemory.map { $0.primaryPID }, [12, 11, 10, 9, 8, 7, 6, 5])
        XCTAssertEqual(pass.topDisk.map { $0.primaryPID }, [12, 10, 8, 6, 4, 2])
        XCTAssertEqual(pass.topCPU.first?.displayName, "p12")
        XCTAssertEqual(pass.topCPU.first?.id, "pid:12")
    }

    func testTopListThresholds() {
        let rates = [
            ProcessRates(pid: 1, cpuPercent: 0.04, footprintBytes: 1_048_576, diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0),
            ProcessRates(pid: 2, cpuPercent: 0.05, footprintBytes: 1_048_577, diskReadBytesPerSec: 0, diskWriteBytesPerSec: 1),
        ]
        let pass = ProcessPass.make(groups: standaloneGroups(rates))
        XCTAssertEqual(pass.topCPU.map { $0.primaryPID }, [2])
        XCTAssertEqual(pass.topMemory.map { $0.primaryPID }, [2])
        XCTAssertEqual(pass.topDisk.map { $0.primaryPID }, [2])
        XCTAssertEqual(pass.topCPU.first?.displayName, "pid 2")
    }

    func testMemberIdentityUsesReadWhenStartTimeMatches() {
        let r = raw(pid: 5, start: 50)
        let read = ProcessIdentity(pid: 5, startTime: 50, uid: 501, path: "/bin/x")
        XCTAssertEqual(ProcessSampler.memberIdentity(raw: r, read: read), read)
    }

    func testMemberIdentityFallsBackWhenPIDWasReused() {
        let r = raw(pid: 5, start: 50)
        let reused = ProcessIdentity(pid: 5, startTime: 99, uid: 501, path: "/bin/other")
        XCTAssertEqual(
            ProcessSampler.memberIdentity(raw: r, read: reused),
            ProcessIdentity(pid: 5, startTime: 50, uid: 0, path: nil)
        )
    }

    func testMemberIdentityFallsBackWhenUnreadable() {
        XCTAssertEqual(
            ProcessSampler.memberIdentity(raw: raw(pid: 5, start: 50), read: nil),
            ProcessIdentity(pid: 5, startTime: 50, uid: 0, path: nil)
        )
    }

    func testLiveSamplerSeesCurrentProcess() {
        let sampler = ProcessSampler()
        let pass = sampler.sample()
        XCTAssertNotNil(sampler.name(for: ProcessInfo.processInfo.processIdentifier))
        XCTAssertFalse(pass.names.isEmpty)
        let me = ProcessInfo.processInfo.processIdentifier
        let identity = pass.identities[me]
        XCTAssertEqual(identity?.pid, me)
        XCTAssertEqual(identity?.uid, getuid())
        XCTAssertNotNil(identity?.path)
        XCTAssertEqual(pass.identities.count, pass.names.count)
        // Independently count the pids whose rusage is readable (others' root-owned processes
        // such as launchd are not), then require the sampler to see nearly all of them. A list
        // truncated by treating proc_listallpids' pid count as a byte count sees about a quarter.
        let listed = Int(proc_listallpids(nil, 0))
        var pids = [Int32](repeating: 0, count: listed + 64)
        let returned = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size)))
        var readable = 0
        for pid in pids.prefix(returned) where pid > 0 {
            var info = rusage_info_v4()
            let kr = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if kr == 0 { readable += 1 }
        }
        XCTAssertGreaterThan(readable, 20)
        XCTAssertGreaterThanOrEqual(
            Double(pass.names.count), Double(readable) * 0.9,
            "sampled \(pass.names.count) of \(readable) readable processes"
        )
    }
}
