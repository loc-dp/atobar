import XCTest
import Darwin
@testable import RulesKit
@testable import SettingsKit
@testable import AtoCore

/// The global key monitor and the interface address list only cost CPU when something needs them.
final class BackgroundIdleCostTests: XCTestCase {
    // MARK: Hotkey monitor

    private func hotkeyRule(
        enabled: Bool = true, metric: RuleMetric = .hotkeyPressed, code: UInt32? = 12, module: ModuleID? = .cpu
    ) -> RuleDefinition {
        RuleDefinition(
            name: "Key", enabled: enabled, metric: metric, op: .pressed,
            action: .openMenu, targetModule: module, hotkeyCode: code
        )
    }

    func testNoRulesNeedsNoMonitor() {
        XCTAssertFalse(HotkeyRules.hasActiveRule([]))
    }

    func testEnabledHotkeyRuleNeedsMonitor() {
        XCTAssertTrue(HotkeyRules.hasActiveRule([hotkeyRule()]))
    }

    func testDisabledHotkeyRuleNeedsNoMonitor() {
        XCTAssertFalse(HotkeyRules.hasActiveRule([hotkeyRule(enabled: false)]))
    }

    func testOtherMetricNeedsNoMonitor() {
        XCTAssertFalse(HotkeyRules.hasActiveRule([hotkeyRule(metric: .cpuUsage)]))
    }

    func testHotkeyRuleWithoutKeyOrTargetNeedsNoMonitor() {
        XCTAssertFalse(HotkeyRules.hasActiveRule([hotkeyRule(code: nil)]))
        XCTAssertFalse(HotkeyRules.hasActiveRule([hotkeyRule(module: nil)]))
    }

    func testOneActiveRuleAmongOthersNeedsMonitor() {
        let rules = [hotkeyRule(enabled: false), hotkeyRule(metric: .cpuUsage), hotkeyRule(code: 3)]
        XCTAssertTrue(HotkeyRules.hasActiveRule(rules))
    }

    func testTargetModulesMatchKeyCodeAndActiveRulesOnly() {
        let rules = [
            hotkeyRule(code: 12, module: .cpu),
            hotkeyRule(code: 13, module: .memory),
            hotkeyRule(enabled: false, code: 12, module: .disks),
            hotkeyRule(code: 12, module: .network),
        ]
        XCTAssertEqual(HotkeyRules.targetModules(forKeyCode: 12, in: rules), [.cpu, .network])
        XCTAssertEqual(HotkeyRules.targetModules(forKeyCode: 99, in: rules), [])
    }

    // MARK: Address list recompute

    private let t0 = Date(timeIntervalSince1970: 5000)

    func testFirstSampleRecomputes() {
        XCTAssertTrue(NetworkThrottle.shouldRecomputeAddresses(
            now: t0, lastRecompute: nil, pathChanged: false, detailed: false))
    }

    func testReusesListWithinInterval() {
        XCTAssertFalse(NetworkThrottle.shouldRecomputeAddresses(
            now: t0.addingTimeInterval(29.9), lastRecompute: t0, pathChanged: false, detailed: false))
    }

    func testRecomputesAfterInterval() {
        XCTAssertTrue(NetworkThrottle.shouldRecomputeAddresses(
            now: t0.addingTimeInterval(30), lastRecompute: t0, pathChanged: false, detailed: false))
    }

    func testPathChangeForcesRecompute() {
        XCTAssertTrue(NetworkThrottle.shouldRecomputeAddresses(
            now: t0.addingTimeInterval(1), lastRecompute: t0, pathChanged: true, detailed: false))
    }

    func testDetailedSamplingForcesRecompute() {
        XCTAssertTrue(NetworkThrottle.shouldRecomputeAddresses(
            now: t0.addingTimeInterval(1), lastRecompute: t0, pathChanged: false, detailed: true))
    }

    // MARK: inet_ntop conversion

    func testIPv4AddressText() {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        XCTAssertEqual(inet_pton(AF_INET, "192.168.1.42", &sin.sin_addr), 1)
        let text = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { NetworkAddress.string(from: $0) }
        }
        XCTAssertEqual(text, "192.168.1.42")
    }

    func testIPv6AddressText() {
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        XCTAssertEqual(inet_pton(AF_INET6, "2001:db8::1", &sin6.sin6_addr), 1)
        let text = withUnsafePointer(to: &sin6) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { NetworkAddress.string(from: $0) }
        }
        XCTAssertEqual(text, "2001:db8::1")
    }

    func testOtherFamilyHasNoText() {
        var sa = sockaddr()
        sa.sa_family = sa_family_t(AF_LINK)
        XCTAssertNil(withUnsafePointer(to: &sa) { NetworkAddress.string(from: $0) })
    }
}
