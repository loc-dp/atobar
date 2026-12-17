import XCTest
import SMCKit
@testable import AtoCore

final class BatteryCapabilitiesTests: XCTestCase {
    private let appleLimits = [80, 85, 90, 95, 100]
    private let dischargeAndLED = BatteryHardware(canDischarge: true, hasLED: true)

    // MARK: Backend choice

    func testThisKindOfMacUsesAppleLimit() {
        let caps = BatteryCapabilities.resolve(hasBattery: true, appleLimits: appleLimits, hardware: dischargeAndLED)
        XCTAssertEqual(caps.backend, .apple(limits: appleLimits))
        XCTAssertEqual(caps.hardware, dischargeAndLED)
    }

    func testDirectKeyWins() {
        var inhibit = dischargeAndLED
        inhibit.canInhibitCharge = true
        XCTAssertEqual(
            BatteryCapabilities.resolve(hasBattery: true, appleLimits: appleLimits, hardware: inhibit).backend,
            .direct
        )
        var cap = dischargeAndLED
        cap.canCapCharge = true
        XCTAssertEqual(
            BatteryCapabilities.resolve(hasBattery: true, appleLimits: appleLimits, hardware: cap).backend,
            .direct
        )
    }

    func testNoBatteryIsNone() {
        let hardware = BatteryHardware(canDischarge: true, canInhibitCharge: true, canCapCharge: true, hasLED: true)
        let caps = BatteryCapabilities.resolve(hasBattery: false, appleLimits: appleLimits, hardware: hardware)
        XCTAssertEqual(caps.backend, .none)
        XCTAssertEqual(caps.hardware, BatteryHardware())
    }

    func testNothingSupportedIsNone() {
        let caps = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [], hardware: dischargeAndLED)
        XCTAssertEqual(caps.backend, .none)
    }

    func testNearestLimit() {
        let apple = BatteryCapabilities.resolve(hasBattery: true, appleLimits: appleLimits, hardware: dischargeAndLED)
        XCTAssertEqual(apple.nearestLimit(to: 82), 80)
        XCTAssertEqual(apple.nearestLimit(to: 83), 85)
        XCTAssertEqual(apple.nearestLimit(to: 20), 80)
        XCTAssertEqual(apple.nearestLimit(to: 100), 100)

        let sparse = BatteryCapabilities.resolve(hasBattery: true, appleLimits: [80, 90], hardware: dischargeAndLED)
        XCTAssertEqual(sparse.nearestLimit(to: 85), 80, "a tie goes down")

        let direct = BatteryCapabilities.resolve(
            hasBattery: true, appleLimits: [], hardware: BatteryHardware(canCapCharge: true)
        )
        XCTAssertEqual(direct.nearestLimit(to: 10), 20)
        XCTAssertEqual(direct.nearestLimit(to: 63), 63)
        XCTAssertEqual(direct.nearestLimit(to: 140), 100)

        let none = BatteryCapabilities.resolve(hasBattery: false, appleLimits: [], hardware: BatteryHardware())
        XCTAssertNil(none.nearestLimit(to: 80))
    }

    func testDetectUsesTheLimiter() async {
        let caps = await BatteryCapabilities.detect(limiter: FakeLimiter(limits: appleLimits))
        // The battery and SMC come from this Mac; the limits come from the limiter.
        switch caps.backend {
        case .none:
            XCTAssertEqual(caps.hardware, BatteryHardware(), "no battery means nothing is offered")
        case .direct:
            XCTAssertTrue(caps.hardware.canInhibitCharge || caps.hardware.canCapCharge)
        case .apple(let limits):
            XCTAssertEqual(limits, appleLimits)
        }
    }

    // MARK: Parsing what PowerUI lists

    func testParsesAnArrayOrSetOfNumbers() {
        XCTAssertEqual(AppleChargeLimit.parseLimits([95, 80, 100, 90, 85] as NSArray), [80, 85, 90, 95, 100])
        XCTAssertEqual(AppleChargeLimit.parseLimits(NSSet(array: [100, 80, 80])), [80, 100])
    }

    func testDropsLimitsOutsideOneToHundred() {
        XCTAssertEqual(AppleChargeLimit.parseLimits([0, -5, 80, 101, 100, 255] as NSArray), [80, 100])
    }

    func testAnythingElseIsUnsupported() {
        XCTAssertEqual(AppleChargeLimit.parseLimits(nil), [])
        XCTAssertEqual(AppleChargeLimit.parseLimits("80, 90" as NSString), [])
        XCTAssertEqual(AppleChargeLimit.parseLimits(["80": 1] as NSDictionary), [])
        XCTAssertEqual(AppleChargeLimit.parseLimits([80, "90"] as NSArray), [], "a surprise element means the format changed")
    }

    // MARK: AppleChargeLimit rules

    private func limiter(_ access: FakePowerUI?) -> (AppleChargeLimit, PauseCounter) {
        let pauses = PauseCounter()
        let limit = AppleChargeLimit(makeAccess: { access }, pause: { pauses.count += 1 })
        return (limit, pauses)
    }

    func testMissingPowerUIIsUnavailable() async {
        let (limit, _) = limiter(nil)
        let available = await limit.availableLimits()
        XCTAssertEqual(available, [])
        await assertThrows(ChargeLimitError.unavailable) { _ = try await limit.currentLimit() }
        await assertThrows(ChargeLimitError.unavailable) { try await limit.setLimit(90) }
    }

    func testUnsupportedMacIsUnavailable() async {
        let fake = FakePowerUI(supported: false)
        let (limit, _) = limiter(fake)
        let available = await limit.availableLimits()
        XCTAssertEqual(available, [])
        await assertThrows(ChargeLimitError.unavailable) { try await limit.setLimit(90) }
        XCTAssertTrue(fake.sets.isEmpty)
    }

    func testUnsupportedValueIsRefusedBeforeAnyCall() async {
        let fake = FakePowerUI()
        let (limit, _) = limiter(fake)
        do {
            try await limit.setLimit(75)
            XCTFail("75 is not offered")
        } catch let error as ChargeLimitError {
            guard case .refused = error else { return XCTFail("expected refused, got \(error)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertTrue(fake.sets.isEmpty, "PowerUI must not see a value it does not offer")
    }

    func testSetConfirmsOnceTheLimitReadsBack() async throws {
        let fake = FakePowerUI(limit: 100, enabled: false)
        fake.readsBeforeSetTakesEffect = 3
        let (limit, pauses) = limiter(fake)
        try await limit.setLimit(90)
        XCTAssertEqual(fake.sets, [90])
        XCTAssertEqual(pauses.count, 3)
    }

    func testSetThatNeverReadsBackIsNotConfirmed() async {
        let fake = FakePowerUI(limit: 100, enabled: false)
        fake.ignoresSets = true
        let (limit, pauses) = limiter(fake)
        await assertThrows(ChargeLimitError.notConfirmed) { try await limit.setLimit(90) }
        XCTAssertEqual(pauses.count, AppleChargeLimit.confirmationReads - 1)
        XCTAssertEqual(AppleChargeLimit.confirmationReads, 21, "every 100 ms for 2 s, plus the read straight after")
    }

    func testASetThatLeavesTheLimitOffIsNotConfirmed() async {
        let fake = FakePowerUI(limit: 90, enabled: false)
        fake.ignoresSets = true
        let (limit, _) = limiter(fake)
        await assertThrows(ChargeLimitError.notConfirmed) { try await limit.setLimit(90) }
    }

    func testHundredIsConfirmedByTheLimitBeingOff() async throws {
        let fake = FakePowerUI(limit: 90, enabled: true)
        fake.enabledAfterHundred = false
        fake.limitAfterHundred = 90
        let (limit, _) = limiter(fake)
        try await limit.setLimit(100)
        XCTAssertEqual(fake.sets, [100])
    }

    func testHundredIsConfirmedByTheLimitReadingHundred() async throws {
        let fake = FakePowerUI(limit: 90, enabled: true)
        fake.enabledAfterHundred = true
        fake.limitAfterHundred = 100
        let (limit, _) = limiter(fake)
        try await limit.setLimit(100)
    }

    func testRefusedSetCarriesPowerUIsDescription() async {
        let fake = FakePowerUI()
        fake.setFailure = "not allowed"
        let (limit, _) = limiter(fake)
        await assertThrows(ChargeLimitError.refused("not allowed")) { try await limit.setLimit(90) }
    }

    func testSetPassesOnWhyTheListOfLimitsCouldNotBeRead() async {
        let fake = FakePowerUI()
        fake.listFailure = "list unreadable"
        let (limit, _) = limiter(fake)
        let available = await limit.availableLimits()
        XCTAssertEqual(available, [])
        await assertThrows(ChargeLimitError.refused("list unreadable")) { try await limit.setLimit(90) }
        XCTAssertTrue(fake.sets.isEmpty)
    }

    func testCurrentLimitIsHundredWhenOff() async throws {
        let fake = FakePowerUI(limit: 85, enabled: false)
        let (limit, _) = limiter(fake)
        let current = try await limit.currentLimit()
        XCTAssertEqual(current, 100)
    }

    func testCurrentLimitReadsTheLimitWhenOn() async throws {
        let fake = FakePowerUI(limit: 85, enabled: true)
        let (limit, _) = limiter(fake)
        let current = try await limit.currentLimit()
        XCTAssertEqual(current, 85)
    }

    func testReadErrorsAreRefused() async {
        let fake = FakePowerUI(limit: 85, enabled: true)
        fake.readFailure = "no answer"
        let (limit, _) = limiter(fake)
        await assertThrows(ChargeLimitError.refused("no answer")) { _ = try await limit.currentLimit() }
    }

    func testPowerUILoadsOnceAndEveryCallRunsOnItsOwnQueue() async throws {
        let fake = FakePowerUI(limit: 100, enabled: false)
        let loads = PauseCounter()
        let limit = AppleChargeLimit(makeAccess: { loads.count += 1; return fake }, pause: {})
        _ = await limit.availableLimits()
        _ = try await limit.currentLimit()
        try await limit.setLimit(90)
        XCTAssertEqual(loads.count, 1)
        XCTAssertFalse(fake.sets.isEmpty)
        XCTAssertGreaterThan(fake.callQueues.count, 4, "reads and the set should all have been seen")
        XCTAssertEqual(Set(fake.callQueues), [AppleChargeLimit.queueLabel], "PowerUI was called off its own queue")
    }

    // MARK: Optimized Battery Charging

    func testOptimizedChargingReportsTheHoldItsDeadlineAndTheOverride() async {
        let deadline = Date(timeIntervalSince1970: 1_800_000_000)
        let fake = FakePowerUI()
        fake.obc = OptimizedCharging(isEngaged: true, until: deadline, canOverride: true)
        let (limit, _) = limiter(fake)
        let reading = await limit.optimizedCharging()
        XCTAssertEqual(reading, OptimizedCharging(isEngaged: true, until: deadline, canOverride: true))
        fake.obc = OptimizedCharging(isEngaged: false, until: nil, canOverride: false)
        let idle = await limit.optimizedCharging()
        XCTAssertEqual(idle, OptimizedCharging(isEngaged: false, until: nil, canOverride: false))
    }

    func testOptimizedChargingIsNilWithoutThePowerUICallsAndTheLimitStillWorks() async throws {
        let fake = FakePowerUI(limit: 85, enabled: true)
        fake.obc = nil
        let (limit, _) = limiter(fake)
        let reading = await limit.optimizedCharging()
        XCTAssertNil(reading)
        let current = try await limit.currentLimit()
        XCTAssertEqual(current, 85)
        try await limit.setLimit(90)
        XCTAssertEqual(fake.sets, [90])
    }

    func testOptimizedChargingIsNilWhenPowerUIIsMissingOrTheCallFails() async {
        let (missing, _) = limiter(nil)
        let none = await missing.optimizedCharging()
        XCTAssertNil(none)
        let fake = FakePowerUI()
        fake.obc = OptimizedCharging(isEngaged: true, until: nil, canOverride: true)
        fake.obcFailure = "no answer"
        let (limit, _) = limiter(fake)
        let failed = await limit.optimizedCharging()
        XCTAssertNil(failed, "a failed call is unknown, never a claim")
    }

    func testOptimizedChargingRunsOnTheLimitQueueOnly() async {
        let fake = FakePowerUI()
        fake.obc = OptimizedCharging(isEngaged: true, until: nil, canOverride: true)
        let (limit, _) = limiter(fake)
        _ = await limit.optimizedCharging()
        XCTAssertEqual(Set(fake.callQueues), [AppleChargeLimit.queueLabel])
        XCTAssertFalse(fake.callQueues.isEmpty)
    }

    func testOverridingOptimizedChargingAsksPowerUIOnceOnItsQueue() async throws {
        let fake = FakePowerUI()
        fake.obc = OptimizedCharging(isEngaged: true, until: nil, canOverride: true)
        let (limit, _) = limiter(fake)
        try await limit.overrideOptimizedCharging()
        XCTAssertEqual(fake.overrides, 1)
        XCTAssertEqual(Set(fake.callQueues), [AppleChargeLimit.queueLabel])
    }

    func testOverridingWithoutThePowerUICallIsUnavailableAndTheLimitStillWorks() async throws {
        let fake = FakePowerUI(limit: 85, enabled: true)
        fake.overrideIsThere = false
        let (limit, _) = limiter(fake)
        await assertThrows(ChargeLimitError.unavailable) { try await limit.overrideOptimizedCharging() }
        let (missing, _) = limiter(nil)
        await assertThrows(ChargeLimitError.unavailable) { try await missing.overrideOptimizedCharging() }
        let current = try await limit.currentLimit()
        XCTAssertEqual(current, 85)
        XCTAssertEqual(fake.overrides, 0)
    }

    func testARefusedOverrideIsReported() async {
        let fake = FakePowerUI()
        fake.overrideFailure = "not now"
        let (limit, _) = limiter(fake)
        await assertThrows(ChargeLimitError.refused("not now")) { try await limit.overrideOptimizedCharging() }
    }

    // MARK: Turning Optimized Battery Charging off and on

    func testTheSwitchReflectsThePowerUIState() async {
        let fake = FakePowerUI()
        fake.smartEnabled = true
        let (limit, _) = limiter(fake)
        let isOn = await limit.isOptimizedChargingEnabled()
        XCTAssertEqual(isOn, true)
        fake.smartEnabled = false
        let isOff = await limit.isOptimizedChargingEnabled()
        XCTAssertEqual(isOff, false)
        XCTAssertEqual(Set(fake.callQueues), [AppleChargeLimit.queueLabel])
    }

    func testTheSwitchIsAbsentWithoutTheCallsOrWhenTheyFail() async {
        let fake = FakePowerUI()
        fake.smartEnabled = nil
        let (limit, _) = limiter(fake)
        let none = await limit.isOptimizedChargingEnabled()
        XCTAssertNil(none)
        await assertThrows(ChargeLimitError.unavailable) { try await limit.setOptimizedCharging(enabled: false) }
        XCTAssertTrue(fake.smartSets.isEmpty)
        let (missing, _) = limiter(nil)
        let nobody = await missing.isOptimizedChargingEnabled()
        XCTAssertNil(nobody)
        await assertThrows(ChargeLimitError.unavailable) { try await missing.setOptimizedCharging(enabled: true) }
        fake.smartEnabled = true
        fake.smartFailure = "no answer"
        let failed = await limit.isOptimizedChargingEnabled()
        XCTAssertNil(failed)
        await assertThrows(ChargeLimitError.refused("no answer")) { try await limit.setOptimizedCharging(enabled: false) }
    }

    func testTheSwitchWritesEnableAndDisableOnce() async throws {
        let fake = FakePowerUI()
        fake.smartEnabled = true
        let (limit, _) = limiter(fake)
        try await limit.setOptimizedCharging(enabled: false)
        try await limit.setOptimizedCharging(enabled: true)
        XCTAssertEqual(fake.smartSets, [false, true])
    }

    // MARK: The Objective-C bridge

    func testBridgeCallsATypedClient() throws {
        let client = try XCTUnwrap(PowerUIClient(clientClass: ConformingClient.self, name: "Test"))
        XCTAssertTrue(client.isSupported())
        XCTAssertEqual(try client.limit(), 90)
        XCTAssertTrue(try client.isEnabled())
        XCTAssertEqual(AppleChargeLimit.parseLimits(try client.availableLimitsObject()), [80, 90, 100])
        try client.setLimit(85)
        XCTAssertEqual(try client.limit(), 85)
    }

    func testBridgeReportsTheErrorPowerUIGives() throws {
        let client = try XCTUnwrap(PowerUIClient(clientClass: ConformingClient.self, name: "Test"))
        do {
            try client.setLimit(75)
            XCTFail("expected a failure")
        } catch let failure as PowerUIFailure {
            XCTAssertEqual(failure.message, "not offered")
        }
    }

    func testBridgeRefusesAClassMissingASelector() {
        XCTAssertNil(PowerUIClient(clientClass: MissingSelectorClient.self, name: "Test"))
    }

    func testBridgeRefusesAMethodWithAnotherSignature() {
        XCTAssertNil(PowerUIClient(clientClass: WrongReturnTypeClient.self, name: "Test"))
        XCTAssertNil(PowerUIClient(clientClass: WrongArgumentTypeClient.self, name: "Test"))
    }

    func testBridgeReadsOptimizedChargingThroughTypedCalls() throws {
        let client = try XCTUnwrap(PowerUIClient(clientClass: ConformingOBCClient.self, name: "Test"))
        let reading = try XCTUnwrap(try client.optimizedCharging())
        XCTAssertTrue(reading.isEngaged)
        XCTAssertTrue(reading.canOverride)
        XCTAssertEqual(reading.until, Date(timeIntervalSince1970: 1_800_000_000))
        // The limit calls are untouched.
        XCTAssertEqual(try client.limit(), 90)
    }

    func testBridgeWithoutTheOptimizedChargingCallsStillLoads() throws {
        let client = try XCTUnwrap(PowerUIClient(clientClass: ConformingClient.self, name: "Test"))
        XCTAssertNil(try client.optimizedCharging())
        XCTAssertEqual(try client.limit(), 90)
    }

    func testBridgeIgnoresOptimizedChargingCallsWithAnotherSignature() throws {
        let client = try XCTUnwrap(PowerUIClient(clientClass: WrongOBCClient.self, name: "Test"))
        XCTAssertNil(try client.optimizedCharging(), "a different signature must never be called")
        XCTAssertTrue(client.isSupported())
    }

    func testBridgeWithoutADeadlineCallStillReportsTheHold() throws {
        let client = try XCTUnwrap(PowerUIClient(clientClass: NoDeadlineOBCClient.self, name: "Test"))
        let reading = try XCTUnwrap(try client.optimizedCharging())
        XCTAssertTrue(reading.isEngaged)
        XCTAssertNil(reading.until)
    }

    func testBridgeReportsTheErrorOptimizedChargingGives() throws {
        let client = try XCTUnwrap(PowerUIClient(clientClass: FailingOBCClient.self, name: "Test"))
        do {
            _ = try client.optimizedCharging()
            XCTFail("expected a failure")
        } catch let failure as PowerUIFailure {
            XCTAssertEqual(failure.message, "obc down")
        }
    }

    func testBridgeOverridesThroughATypedCall() throws {
        OverridingOBCClient.overrides = 0
        let client = try XCTUnwrap(PowerUIClient(clientClass: OverridingOBCClient.self, name: "Test"))
        try client.overrideOptimizedCharging()
        XCTAssertEqual(OverridingOBCClient.overrides, 1)
        OverridingOBCClient.fails = true
        defer { OverridingOBCClient.fails = false }
        do {
            try client.overrideOptimizedCharging()
            XCTFail("expected a failure")
        } catch let failure as PowerUIFailure {
            XCTAssertEqual(failure.message, "no override")
        }
    }

    func testBridgeWithoutOrWithAnotherOverrideSignatureNeverCallsIt() throws {
        for cls in [ConformingOBCClient.self, WrongOBCClient.self] as [AnyClass] {
            let client = try XCTUnwrap(PowerUIClient(clientClass: cls, name: "Test"))
            do {
                try client.overrideOptimizedCharging()
                XCTFail("\(cls) has no usable override")
            } catch is PowerUICallMissing {
                // As it should be.
            }
        }
    }

    func testBridgeTurnsOptimizedChargingOffAndOnThroughTypedCalls() throws {
        SmartClient.enabled = 1
        SmartClient.calls = []
        let client = try XCTUnwrap(PowerUIClient(clientClass: SmartClient.self, name: "Test"))
        XCTAssertEqual(try client.optimizedChargingEnabled(), true)
        try client.setOptimizedCharging(enabled: false)
        XCTAssertEqual(try client.optimizedChargingEnabled(), false)
        try client.setOptimizedCharging(enabled: true)
        XCTAssertEqual(SmartClient.calls, ["disable", "enable"])
        SmartClient.fails = true
        defer { SmartClient.fails = false }
        do {
            try client.setOptimizedCharging(enabled: false)
            XCTFail("expected a failure")
        } catch let failure as PowerUIFailure {
            XCTAssertEqual(failure.message, "not now")
        }
    }

    func testBridgeHidesTheSwitchWithoutAllThreeCallsOrWhenUnsupported() throws {
        for cls in [ConformingClient.self, WrongOBCClient.self, OverridingOBCClient.self] as [AnyClass] {
            let client = try XCTUnwrap(PowerUIClient(clientClass: cls, name: "Test"))
            XCTAssertNil(try client.optimizedChargingEnabled(), "\(cls)")
            do {
                try client.setOptimizedCharging(enabled: false)
                XCTFail("\(cls) must not be called")
            } catch is PowerUICallMissing {}
        }
        SmartClient.supported = false
        defer { SmartClient.supported = true }
        let unsupported = try XCTUnwrap(PowerUIClient(clientClass: SmartClient.self, name: "Test"))
        XCTAssertNil(try unsupported.optimizedChargingEnabled(), "OBC is not supported on this Mac")
    }

    func testBridgeRefusesAClassThatIsNotThere() {
        XCTAssertNil(PowerUIClient(clientClass: nil, name: "Test"))
    }

    // MARK: Hardware (opt-in)

    /// Changes the real charge limit, so it only runs on request and puts the original back.
    func testAppleLimitOnHardware() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let limit = AppleChargeLimit()
        let available = await limit.availableLimits()
        try XCTSkipIf(available.isEmpty, "this Mac has no Apple charge limit")
        let original = try await limit.currentLimit()
        // Restoring goes through `setLimit`, which only takes offered values: check before changing anything.
        try XCTSkipUnless(available.contains(original), "the current limit \(original) is not one this Mac offers")
        addTeardownBlock {
            do {
                try await limit.setLimit(original)
            } catch {
                XCTFail("could not put the charge limit back to \(original)%: \(error). Set it in System Settings.")
            }
        }

        try await limit.setLimit(95)
        let current = try await limit.currentLimit()
        XCTAssertEqual(current, 95)

        do {
            try await limit.setLimit(75)
            XCTFail("75 is not an offered limit")
        } catch let error as ChargeLimitError {
            guard case .refused = error else { return XCTFail("expected refused, got \(error)") }
        }
    }

    // MARK: Helpers

    private func assertThrows(
        _ expected: ChargeLimitError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as ChargeLimitError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }
}

// MARK: - Fakes

private final class PauseCounter: @unchecked Sendable {
    var count = 0
}

private struct FakeLimiter: ChargeLimiting {
    let limits: [Int]
    func availableLimits() async -> [Int] { limits }
    func currentLimit() async throws -> Int { 100 }
    func setLimit(_ percent: Int) async throws {}
}

private final class FakePowerUI: PowerUIAccess, @unchecked Sendable {
    var supported: Bool
    var limitValue: Int
    var enabledValue: Bool
    var offered: [Int] = [80, 85, 90, 95, 100]
    var sets: [Int] = []
    var setFailure: String?
    var readFailure: String?
    var listFailure: String?
    /// Reads of the limit that still show the old value after a set.
    var readsBeforeSetTakesEffect = 0
    var ignoresSets = false
    var enabledAfterHundred = false
    var limitAfterHundred = 100
    /// The label of the queue each call ran on.
    var callQueues: [String] = []
    /// nil stands for a macOS without the Optimized Battery Charging calls.
    var obc: OptimizedCharging?
    var obcFailure: String?
    /// nil stands for a macOS without the enable and disable calls.
    var smartEnabled: Bool?
    var smartFailure: String?
    var smartSets: [Bool] = []
    var overrideIsThere = true
    var overrideFailure: String?
    var overrides = 0

    private var pending: (limit: Int, enabled: Bool)?
    private var staleReads = 0

    private func recordCall() {
        callQueues.append(String(cString: __dispatch_queue_get_label(nil)))
    }

    init(supported: Bool = true, limit: Int = 90, enabled: Bool = true) {
        self.supported = supported
        self.limitValue = limit
        self.enabledValue = enabled
    }

    func isSupported() -> Bool {
        recordCall()
        return supported
    }

    func availableLimitsObject() throws -> Any? {
        recordCall()
        if let listFailure { throw PowerUIFailure(message: listFailure) }
        return offered as NSArray
    }

    func limit() throws -> Int {
        recordCall()
        if let readFailure { throw PowerUIFailure(message: readFailure) }
        settle()
        return limitValue
    }

    func isEnabled() throws -> Bool {
        recordCall()
        if let readFailure { throw PowerUIFailure(message: readFailure) }
        settle()
        return enabledValue
    }

    func optimizedCharging() throws -> OptimizedCharging? {
        recordCall()
        if let obcFailure { throw PowerUIFailure(message: obcFailure) }
        return obc
    }

    func optimizedChargingEnabled() throws -> Bool? {
        recordCall()
        if let smartFailure { throw PowerUIFailure(message: smartFailure) }
        return smartEnabled
    }

    func setOptimizedCharging(enabled: Bool) throws {
        recordCall()
        guard smartEnabled != nil else { throw PowerUICallMissing() }
        if let smartFailure { throw PowerUIFailure(message: smartFailure) }
        smartSets.append(enabled)
        smartEnabled = enabled
    }

    func overrideOptimizedCharging() throws {
        recordCall()
        guard overrideIsThere else { throw PowerUICallMissing() }
        if let overrideFailure { throw PowerUIFailure(message: overrideFailure) }
        overrides += 1
    }

    func setLimit(_ percent: Int) throws {
        recordCall()
        sets.append(percent)
        if let setFailure { throw PowerUIFailure(message: setFailure) }
        guard !ignoresSets else { return }
        pending = percent == 100 ? (limitAfterHundred, enabledAfterHundred) : (percent, true)
        staleReads = readsBeforeSetTakesEffect
    }

    /// A set shows up after `readsBeforeSetTakesEffect` reads of either value.
    private func settle() {
        guard let pending else { return }
        if staleReads > 0 {
            staleReads -= 1
            return
        }
        limitValue = pending.limit
        enabledValue = pending.enabled
        self.pending = nil
    }
}

// MARK: Objective-C stand-ins for PowerUI's client

@objc(AtoBarTestConformingClient)
private final class ConformingClient: NSObject {
    private var limit: UInt8 = 90

    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { limit }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80, 90, 100] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool {
        guard [80, 85, 90, 100].contains(value) else {
            error?.pointee = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "not offered"])
            return false
        }
        limit = value
        return true
    }
}

/// Has the Optimized Battery Charging calls, with the type encodings this macOS has.
@objc(AtoBarTestConformingOBCClient)
private final class ConformingOBCClient: NSObject {
    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80, 90, 100] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool { true }
    @objc(isOBCEngaged:chargeLimit:chargingOverrideAllowed:withError:)
    func isEngaged(
        _ engaged: UnsafeMutablePointer<ObjCBool>?, chargeLimit: UnsafeMutablePointer<UInt64>?,
        allowed: UnsafeMutablePointer<ObjCBool>?, error: NSErrorPointer
    ) -> Bool {
        engaged?.pointee = true
        chargeLimit?.pointee = 100
        allowed?.pointee = true
        return true
    }
    @objc(fullChargeDeadline:) func deadline(error: NSErrorPointer) -> NSDate? {
        NSDate(timeIntervalSince1970: 1_800_000_000)
    }
}

/// The hold calls and an override with the type encoding of this macOS.
@objc(AtoBarTestOverridingOBCClient)
private final class OverridingOBCClient: NSObject {
    nonisolated(unsafe) static var overrides = 0
    nonisolated(unsafe) static var fails = false

    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80, 90, 100] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool { true }
    @objc(temporarilyDisableSmartCharging:) func override(error: NSErrorPointer) -> Bool {
        if Self.fails {
            error?.pointee = NSError(domain: "Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "no override"])
            return false
        }
        Self.overrides += 1
        return true
    }
}

/// The smart-charging calls with this macOS's type encodings.
@objc(AtoBarTestSmartClient)
private final class SmartClient: NSObject {
    nonisolated(unsafe) static var enabled: UInt64 = 1
    nonisolated(unsafe) static var calls: [String] = []
    nonisolated(unsafe) static var fails = false
    nonisolated(unsafe) static var supported = true

    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80, 90, 100] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool { true }
    @objc func isOBCSupported() -> Bool { Self.supported }
    @objc(isSmartChargingCurrentlyEnabled:) func smart(error: NSErrorPointer) -> UInt64 { Self.enabled }
    @objc(disableSmartCharging:) func disable(error: NSErrorPointer) -> Bool { change(0, "disable", error) }
    @objc(enableSmartCharging:) func enable(error: NSErrorPointer) -> Bool { change(1, "enable", error) }

    private func change(_ value: UInt64, _ name: String, _ error: NSErrorPointer) -> Bool {
        if Self.fails {
            error?.pointee = NSError(domain: "Test", code: 4, userInfo: [NSLocalizedDescriptionKey: "not now"])
            return false
        }
        Self.enabled = value
        Self.calls.append(name)
        return true
    }
}

/// The same selectors with other types: the engaged call returns an object, so it must never be called.
@objc(AtoBarTestWrongOBCClient)
private final class WrongOBCClient: NSObject {
    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80, 90, 100] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool { true }
    @objc(isOBCEngaged:chargeLimit:chargingOverrideAllowed:withError:)
    func isEngaged(
        _ engaged: UnsafeMutablePointer<ObjCBool>?, chargeLimit: UnsafeMutablePointer<UInt8>?,
        allowed: UnsafeMutablePointer<ObjCBool>?, error: NSErrorPointer
    ) -> NSString? {
        fatalError("called through a signature it does not have")
    }
    @objc(fullChargeDeadline:) func deadline(error: NSErrorPointer) -> Int { fatalError("called") }
    @objc(temporarilyDisableSmartCharging:) func override(error: NSErrorPointer) -> NSString? { fatalError("called") }
}

@objc(AtoBarTestNoDeadlineOBCClient)
private final class NoDeadlineOBCClient: NSObject {
    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80, 90, 100] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool { true }
    @objc(isOBCEngaged:chargeLimit:chargingOverrideAllowed:withError:)
    func isEngaged(
        _ engaged: UnsafeMutablePointer<ObjCBool>?, chargeLimit: UnsafeMutablePointer<UInt64>?,
        allowed: UnsafeMutablePointer<ObjCBool>?, error: NSErrorPointer
    ) -> Bool {
        engaged?.pointee = true
        allowed?.pointee = false
        return true
    }
}

@objc(AtoBarTestFailingOBCClient)
private final class FailingOBCClient: NSObject {
    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80, 90, 100] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool { true }
    @objc(isOBCEngaged:chargeLimit:chargingOverrideAllowed:withError:)
    func isEngaged(
        _ engaged: UnsafeMutablePointer<ObjCBool>?, chargeLimit: UnsafeMutablePointer<UInt64>?,
        allowed: UnsafeMutablePointer<ObjCBool>?, error: NSErrorPointer
    ) -> Bool {
        error?.pointee = NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "obc down"])
        return false
    }
}

@objc(AtoBarTestMissingSelectorClient)
private final class MissingSelectorClient: NSObject {
    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80] }
}

@objc(AtoBarTestWrongReturnTypeClient)
private final class WrongReturnTypeClient: NSObject {
    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    /// Wider than the unsigned char the real one returns.
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> Int { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80] }
    @objc(setMCLLimit:error:) func setLimit(_ value: UInt8, error: NSErrorPointer) -> Bool { true }
}

@objc(AtoBarTestWrongArgumentTypeClient)
private final class WrongArgumentTypeClient: NSObject {
    @objc(initWithClientName:) init(clientName: String) { super.init() }
    @objc func isMCLSupported() -> Bool { true }
    @objc(getMCLLimitWithError:) func getLimit(error: NSErrorPointer) -> UInt8 { 90 }
    @objc(isMCLCurrentlyEnabled:) func isEnabled(error: NSErrorPointer) -> UInt64 { 1 }
    @objc(availableChargeLimitsWithError:) func available(error: NSErrorPointer) -> NSArray? { [80] }
    /// A float where the real one takes an unsigned char.
    @objc(setMCLLimit:error:) func setLimit(_ value: Float, error: NSErrorPointer) -> Bool { true }
}
