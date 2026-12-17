import XCTest
@testable import AtoCore

/// A path change forces a public IP fetch only while the last sample allowed probes.
final class NetworkSamplerProbeTests: XCTestCase {
    func testPathChangeSkipsFetchAfterSampleWithoutProbes() {
        let sampler = NetworkSampler()
        _ = sampler.sample(pingHost: "", probes: false)
        XCTAssertFalse(sampler.shouldRefreshPublicIPOnPathChange(satisfied: true))
    }

    func testPathChangeFetchesWhenProbesAllowed() {
        // A stub fetcher: with the lookup on, a real path update would reach the IP service.
        let sampler = NetworkSampler(publicIPFetcher: { $0(nil) })
        sampler.noteFetchPublicIP(true)
        sampler.noteProbes(false)
        sampler.noteProbes(true)
        XCTAssertTrue(sampler.shouldRefreshPublicIPOnPathChange(satisfied: true))
    }

    func testUnsatisfiedPathNeverFetches() {
        let sampler = NetworkSampler()
        sampler.noteProbes(true)
        XCTAssertFalse(sampler.shouldRefreshPublicIPOnPathChange(satisfied: false))
    }
}

/// The public IP lookup is opt-in: with it off nothing may reach an IP service.
final class NetworkSamplerPublicIPTests: XCTestCase {
    private final class FetchCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        func hit() { lock.lock(); value += 1; lock.unlock() }
    }

    private func makeSampler(_ counter: FetchCounter, ip: String? = "203.0.113.7") -> NetworkSampler {
        NetworkSampler(publicIPFetcher: { completion in
            counter.hit()
            completion(ip)
        })
    }

    /// Local host, so the ping probe never leaves the machine.
    private func sampleOnce(_ sampler: NetworkSampler) -> NetworkSample {
        sampler.sample(pingHost: "127.0.0.1", probes: true)
    }

    func testNeverFetchesBeforeTheSettingIsKnown() {
        let counter = FetchCounter()
        let sampler = makeSampler(counter)
        _ = sampleOnce(sampler)
        _ = sampleOnce(sampler)
        XCTAssertEqual(counter.count, 0)
        XCTAssertFalse(sampler.shouldRefreshPublicIPOnPathChange(satisfied: true))
    }

    func testNeverFetchesWhileOff() {
        let counter = FetchCounter()
        let sampler = makeSampler(counter)
        sampler.noteFetchPublicIP(false)
        let sample = sampleOnce(sampler)
        XCTAssertEqual(counter.count, 0)
        XCTAssertEqual(sample.publicIPAddress, "")
        XCTAssertFalse(sampler.shouldRefreshPublicIPOnPathChange(satisfied: true))
    }

    func testSettingOffClearsAnAddressKeptFromAnEarlierSnapshot() {
        var kept = NetworkSample()
        kept.publicIPAddress = "203.0.113.7"
        kept.primaryInterface = "en0"
        let off = NetworkSampler.applyingPublicIPSetting(to: kept, enabled: false)
        XCTAssertEqual(off.publicIPAddress, "")
        XCTAssertEqual(off.primaryInterface, "en0")
        XCTAssertEqual(NetworkSampler.applyingPublicIPSetting(to: kept, enabled: true).publicIPAddress, "203.0.113.7")
    }

    func testFetchesWhenOnAndForgetsTheAddressWhenTurnedOff() {
        let counter = FetchCounter()
        let sampler = makeSampler(counter)
        sampler.noteFetchPublicIP(true)
        _ = sampleOnce(sampler)
        XCTAssertGreaterThanOrEqual(counter.count, 1)
        XCTAssertEqual(sampleOnce(sampler).publicIPAddress, "203.0.113.7")

        sampler.noteFetchPublicIP(false)
        let before = counter.count
        XCTAssertEqual(sampleOnce(sampler).publicIPAddress, "")
        XCTAssertEqual(counter.count, before)
    }
}

/// Throttle decisions for the public IP fetch and the reuse windows of the costly scans.
final class NetworkThrottleTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_000_000)

    func testFirstFetchIsDue() {
        XCTAssertTrue(NetworkThrottle.shouldFetchPublicIP(
            now: base, lastAttempt: .distantPast, lastAttemptSucceeded: false, force: false))
    }

    func testSuccessWaitsFiveMinutes() {
        XCTAssertFalse(NetworkThrottle.shouldFetchPublicIP(
            now: base.addingTimeInterval(299), lastAttempt: base, lastAttemptSucceeded: true, force: false))
        XCTAssertTrue(NetworkThrottle.shouldFetchPublicIP(
            now: base.addingTimeInterval(300), lastAttempt: base, lastAttemptSucceeded: true, force: false))
    }

    func testFailureWaitsOneMinute() {
        XCTAssertFalse(NetworkThrottle.shouldFetchPublicIP(
            now: base.addingTimeInterval(1), lastAttempt: base, lastAttemptSucceeded: false, force: false))
        XCTAssertFalse(NetworkThrottle.shouldFetchPublicIP(
            now: base.addingTimeInterval(59), lastAttempt: base, lastAttemptSucceeded: false, force: false))
        XCTAssertTrue(NetworkThrottle.shouldFetchPublicIP(
            now: base.addingTimeInterval(60), lastAttempt: base, lastAttemptSucceeded: false, force: false))
    }

    func testForceBypassesThrottle() {
        XCTAssertTrue(NetworkThrottle.shouldFetchPublicIP(
            now: base, lastAttempt: base, lastAttemptSucceeded: true, force: true))
        XCTAssertTrue(NetworkThrottle.shouldFetchPublicIP(
            now: base, lastAttempt: base, lastAttemptSucceeded: false, force: true))
    }

    func testIsDue() {
        XCTAssertTrue(NetworkThrottle.isDue(now: base, last: nil, interval: 3))
        XCTAssertFalse(NetworkThrottle.isDue(now: base.addingTimeInterval(2.9), last: base, interval: 3))
        XCTAssertTrue(NetworkThrottle.isDue(now: base.addingTimeInterval(3), last: base, interval: 3))
    }
}

/// nettop is rate limited, reused between runs, and killed when it hangs.
final class ProcessNetworkMonitorRunTests: XCTestCase {
    func testReturnsOutputOfFinishedTool() {
        let data = ProcessNetworkMonitor.runCapturingOutput(
            executable: "/bin/echo", arguments: ["hello"], timeout: 2)
        XCTAssertEqual(data.flatMap { String(data: $0, encoding: .utf8) }, "hello\n")
    }

    func testHungToolIsTerminatedAtTimeout() {
        let start = Date()
        let data = ProcessNetworkMonitor.runCapturingOutput(
            executable: "/bin/sleep", arguments: ["30"], timeout: 0.3)
        XCTAssertNil(data)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testMissingToolReturnsNil() {
        XCTAssertNil(ProcessNetworkMonitor.runCapturingOutput(
            executable: "/nonexistent/tool", arguments: [], timeout: 1))
    }

    func testSampleReusesLastResultWithinInterval() {
        let monitor = ProcessNetworkMonitor()
        let first = monitor.sample()
        let start = Date()
        let second = monitor.sample()
        XCTAssertEqual(first, second)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05)
    }
}
