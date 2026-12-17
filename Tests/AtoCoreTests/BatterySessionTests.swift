import XCTest
@testable import SMCKit

/// Records every hardware call in order, and can be told to throw from any setter.
private final class FakeBatteryHardware: BatterySessionHardware {
    var calls: [String] = []
    var failing: [String: Error] = [:]
    var percent: Int? = 90
    var lidClosed = false
    var sleepDisabled = false
    var sleepReadable = true
    /// Runs at the start of every call, for a test in which calls take time.
    var onCall: ((String) -> Void)?

    var batteryPercent: Int? { percent }
    var isLidClosed: Bool { lidClosed }
    var isSleepDisabled: Bool? { sleepReadable ? sleepDisabled : nil }

    func count(_ call: String) -> Int { calls.filter { $0 == call }.count }

    private func record(_ call: String) throws {
        calls.append(call)
        onCall?(call)
        if let error = failing[call] { throw error }
    }

    func setAdapterCut(_ cut: Bool) throws { try record("adapter-\(cut ? "cut" : "on")") }
    func setChargeInhibited(_ on: Bool) throws { try record("inhibit-\(on)") }
    func setChargeCap(_ percent: Int) throws { try record("cap-\(percent)") }
    func setHardware80(_ on: Bool) throws { try record("hw80-\(on)") }
    func setLED(_ led: MagSafeLED) throws { try record("led-\(led.rawValue)") }
    func setSleepDisabled(_ on: Bool) throws {
        try record("sleep-\(on)")
        if failing["sleep-\(on)"] == nil { sleepDisabled = on }
    }
}

private struct Boom: Error {}

final class BatterySessionTests: XCTestCase {
    private var hardware = FakeBatteryHardware()
    private var now: TimeInterval = 1000
    private var output: [String] = []
    private var session: BatterySession!
    /// Runs in each pause between two attempts of a restore.
    private var onPause: (() -> Void)?

    override func setUp() {
        super.setUp()
        onPause = nil
        hardware = FakeBatteryHardware()
        now = 1000
        output = []
        session = BatterySession(
            hardware: hardware,
            awakeSeconds: { [unowned self] in self.now },
            pause: { [unowned self] in
                self.now += 0.2
                self.onPause?()
            },
            emit: { [unowned self] in self.output.append($0) }
        )
    }

    private func send(_ line: String) {
        session.receive(Array((line + "\n").utf8))
    }

    /// Output since the last call.
    private func drain() -> [String] {
        defer { output = [] }
        return output
    }

    private func startDischarge(floor: Int = 80, percent: Int = 90) {
        hardware.percent = percent
        send("discharge-on \(floor)")
        XCTAssertEqual(drain(), ["ok"])
    }

    // MARK: Commands

    func testCommandsRoundTrip() {
        let commands: [BatteryCommand] = [
            .dischargeOn(floor: 80), .dischargeOff, .chargeInhibit(true), .chargeInhibit(false),
            .chargeCap(75), .hardware80(true), .magsafeLED(.amber), .magsafeLED(.system),
            .clamshellSleep(false), .ping
        ]
        for command in commands {
            XCTAssertEqual(BatteryCommand(line: command.line), command, command.line)
        }
        XCTAssertEqual(BatteryCommand.dischargeOn(floor: 80).line, "discharge-on 80")
        XCTAssertEqual(BatteryCommand.magsafeLED(.amber).line, "magsafe-led amber")
        for led in MagSafeLED.allCases {
            XCTAssertEqual(BatteryCommand(line: "magsafe-led \(led.rawValue)"), .magsafeLED(led))
        }
    }

    func testParseSaysWhyALineIsRefused() {
        XCTAssertEqual(BatteryCommand.parse("discharge-on 14"), .failure(.range))
        XCTAssertEqual(BatteryCommand.parse("discharge-on 96"), .failure(.range))
        XCTAssertEqual(BatteryCommand.parse("charge-cap 19"), .failure(.range))
        XCTAssertEqual(BatteryCommand.parse("charge-cap 101"), .failure(.range))
        XCTAssertEqual(BatteryCommand.parse("discharge-on 99999999999999999999"), .failure(.range))
        XCTAssertEqual(BatteryCommand.parse("discharge-on"), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse("discharge-on -80"), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse("discharge-on +80"), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse("discharge-on 8\u{0660}"), .failure(.unknown), "Arabic-Indic digit")
        XCTAssertEqual(BatteryCommand.parse("discharge-on 80 "), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse("charge-inhibit maybe"), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse("magsafe-led pink"), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse("ping x"), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse("Ping"), .failure(.unknown))
        XCTAssertEqual(BatteryCommand.parse(""), .failure(.unknown))
        XCTAssertNil(BatteryCommand(line: "discharge-on 14"))
    }

    func testRejectsBadInput() {
        let cases: [(line: String, reply: String)] = [
            ("discharge-on 14", "error range"), ("discharge-on 96", "error range"),
            ("charge-cap 19", "error range"), ("CHIE 08", "error unknown"),
            ("discharge-on", "error unknown"), ("ping x", "error unknown"), ("", "error unknown")
        ]
        for (line, reply) in cases {
            send(line)
            XCTAssertEqual(drain(), [reply], line)
        }
        session.receive([0xFF, 0xFE, 0x0A])
        XCTAssertEqual(drain(), ["error unknown"])
        XCTAssertEqual(hardware.calls, [])
    }

    func testOverlongLineIsDiscardedOnce() {
        session.receive(Array(repeating: UInt8(ascii: "a"), count: 65) + [0x0A] + Array("ping\n".utf8))
        XCTAssertEqual(drain(), ["error too-long", "ok"])
    }

    func testOverlongLineSplitOverReadsIsStillDiscardedOnce() {
        session.receive(Array(repeating: UInt8(ascii: "a"), count: 70))
        session.receive(Array(repeating: UInt8(ascii: "a"), count: 70))
        session.receive(Array("\nping\n".utf8))
        XCTAssertEqual(drain(), ["error too-long", "ok"])
    }

    func testLineOfExactly64BytesIsAccepted() {
        let line = "magsafe-led " + String(repeating: "x", count: 52)
        XCTAssertEqual(line.utf8.count, 64)
        send(line)
        XCTAssertEqual(drain(), ["error unknown"])
    }

    func testSplitInputIsJoined() {
        session.receive(Array("pi".utf8))
        XCTAssertEqual(drain(), [])
        session.receive(Array("ng\n".utf8))
        XCTAssertEqual(drain(), ["ok"])
    }

    func testSeveralLinesInOneRead() {
        session.receive(Array("ping\nbogus\nping\npi".utf8))
        XCTAssertEqual(drain(), ["ok", "error unknown", "ok"])
    }

    func testSimpleSettersReplyAndCallHardware() {
        send("charge-inhibit on")
        send("charge-cap 80")
        send("hardware-80 on")
        send("magsafe-led green")
        XCTAssertEqual(drain(), ["ok", "ok", "ok", "ok"])
        XCTAssertEqual(hardware.calls, ["inhibit-true", "cap-80", "hw80-true", "led-green"])
    }

    func testSetterErrorsMapToReplies() {
        hardware.failing["cap-80"] = SMCBatteryError.unsupported
        hardware.failing["led-green"] = SMCBatteryError.writeFailed("ACLC")
        hardware.failing["inhibit-true"] = Boom()
        send("charge-cap 80")
        send("magsafe-led green")
        send("charge-inhibit on")
        XCTAssertEqual(drain(), ["error unsupported", "error failed", "error failed"])
    }

    // MARK: Discharge

    func testDischargeOnIsRefusedAtOrBelowTheFloorAndWithoutAPercentage() {
        hardware.percent = 80
        send("discharge-on 80")
        hardware.percent = nil
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["error floor", "error floor"])
        XCTAssertEqual(hardware.calls, [])
    }

    func testDischargeOnIsRefusedWithTheLidClosedUnlessAllowed() {
        hardware.lidClosed = true
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["error lid"])
        send("clamshell-sleep on")
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["ok", "ok"])
        XCTAssertEqual(hardware.calls, ["sleep-true", "adapter-cut"])
    }

    func testFloorRestoresAdapter() {
        startDischarge(floor: 80, percent: 81)
        XCTAssertTrue(session.tick())
        XCTAssertEqual(drain(), [])
        hardware.percent = 80
        XCTAssertTrue(session.tick())
        XCTAssertEqual(drain(), ["event floor"])
        XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"])
        XCTAssertTrue(session.tick())
        XCTAssertEqual(drain(), [], "the event comes once")
        XCTAssertEqual(hardware.count("adapter-on"), 1)
    }

    func testUnreadablePercentCountsAsFloor() {
        startDischarge()
        hardware.percent = nil
        _ = session.tick()
        XCTAssertEqual(drain(), ["event floor"])
        XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"])
    }

    func testFloorRestoreIsRetriedOnEveryTick() {
        startDischarge()
        hardware.percent = 70
        hardware.failing["adapter-on"] = Boom()
        _ = session.tick()
        _ = session.tick()
        XCTAssertEqual(drain(), ["event floor"])
        XCTAssertEqual(hardware.count("adapter-on"), 2)
        hardware.failing["adapter-on"] = nil
        _ = session.tick()
        _ = session.tick()
        XCTAssertEqual(hardware.count("adapter-on"), 3, "stops once the adapter is on")
    }

    func testLidRestoresUnlessAllowed() {
        startDischarge()
        hardware.lidClosed = true
        _ = session.tick()
        XCTAssertEqual(drain(), ["event lid"])
        XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"])

        let allowed = FakeBatteryHardware()
        var allowedOutput: [String] = []
        let other = BatterySession(hardware: allowed, awakeSeconds: { 0 }, emit: { allowedOutput.append($0) })
        other.receive(Array("clamshell-sleep on\ndischarge-on 80\n".utf8))
        allowed.lidClosed = true
        _ = other.tick()
        XCTAssertEqual(allowedOutput, ["ok", "ok"])
        XCTAssertEqual(allowed.calls, ["sleep-true", "adapter-cut"])
    }

    func testTurningClamshellOffWithLidClosedRestores() {
        hardware.lidClosed = true
        send("clamshell-sleep on")
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["ok", "ok"])
        send("clamshell-sleep off")
        XCTAssertEqual(drain(), ["ok", "event lid"])
        XCTAssertEqual(hardware.calls, ["sleep-true", "adapter-cut", "adapter-on", "sleep-false"], "adapter first")
    }

    func testTurningClamshellOffWithLidOpenKeepsDischarging() {
        send("clamshell-sleep on")
        send("discharge-on 80")
        send("clamshell-sleep off")
        XCTAssertEqual(drain(), ["ok", "ok", "ok"])
        XCTAssertEqual(hardware.count("adapter-on"), 0)
        hardware.lidClosed = true
        _ = session.tick()
        XCTAssertEqual(drain(), ["event lid"], "without the setting a closed lid ends the discharge")
    }

    func testDischargeOffRestoresAndAnsweringIsOk() {
        startDischarge()
        send("discharge-off")
        XCTAssertEqual(drain(), ["ok"])
        XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"])
        hardware.percent = 10
        _ = session.tick()
        XCTAssertEqual(drain(), [], "no floor event after the discharge ended")
    }

    func testDischargeOffWithoutDischargeTouchesNothing() {
        send("discharge-off")
        XCTAssertEqual(drain(), ["ok"])
        XCTAssertEqual(hardware.calls, [])
    }

    func testFailedCutIsUndoneBeforeReplying() {
        hardware.failing["adapter-cut"] = SMCBatteryError.notConfirmed("CHIE")
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["error failed"])
        XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"])
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.count("adapter-on"), 1, "already back on, nothing more to restore")
    }

    func testFailedCutThatCannotBeUndoneIsRetriedOnTick() {
        hardware.failing["adapter-cut"] = Boom()
        hardware.failing["adapter-on"] = Boom()
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["error failed"])
        _ = session.tick()
        _ = session.tick()
        XCTAssertEqual(hardware.count("adapter-on"), 3)
        hardware.failing["adapter-on"] = nil
        _ = session.tick()
        XCTAssertEqual(hardware.count("adapter-on"), 4)
        XCTAssertEqual(drain(), [])
        _ = session.tick()
        XCTAssertEqual(hardware.count("adapter-on"), 4)
    }

    func testUnsupportedCutWritesNothingToUndo() {
        hardware.failing["adapter-cut"] = SMCBatteryError.unsupported
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["error unsupported"])
        XCTAssertEqual(hardware.calls, ["adapter-cut"])
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["adapter-cut"])
    }

    /// The first lookup got no answer, so the session counts the item as changed. The later one says that this
    /// Mac has no such key, so there is nothing to put back.
    func testAnItemThisMacTurnsOutToLackCountsAsRestored() {
        let items = [
            ("discharge-on 80", "adapter-cut", "adapter-on"), ("charge-inhibit on", "inhibit-true", "inhibit-false"),
            ("charge-cap 80", "cap-80", "cap-100"), ("magsafe-led amber", "led-amber", "led-system")
        ]
        for (command, change, restore) in items {
            setUp()
            hardware.failing[change] = SMCBatteryError.writeFailed("KEY")
            hardware.failing[restore] = SMCBatteryError.unsupported
            send(command)
            XCTAssertEqual(drain(), ["error failed"], command)
            XCTAssertTrue(session.end(), command)
            XCTAssertEqual(hardware.count(restore), 1, command)
        }
    }

    func testAnAdapterKeyThisMacTurnsOutToLackIsNotTriedAgain() {
        hardware.failing["adapter-cut"] = SMCBatteryError.writeFailed("CHIE")
        hardware.failing["adapter-on"] = SMCBatteryError.writeFailed("CHIE")
        send("discharge-on 80")
        hardware.failing["adapter-on"] = SMCBatteryError.unsupported
        send("discharge-off")
        XCTAssertEqual(drain(), ["error failed", "ok"])
        let attempts = hardware.count("adapter-on")
        XCTAssertTrue(session.tick())
        XCTAssertEqual(hardware.count("adapter-on"), attempts)
    }

    func testSleepDoesNotKeepTryingAnAdapterKeyThisMacTurnsOutToLack() {
        hardware.failing["adapter-cut"] = SMCBatteryError.writeFailed("CHIE")
        hardware.failing["adapter-on"] = SMCBatteryError.writeFailed("CHIE")
        send("discharge-on 80")
        hardware.failing["adapter-on"] = SMCBatteryError.unsupported
        hardware.calls = []
        session.willSleep()
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["adapter-on"])
    }

    func testSleepRestoresAndDoesNotResume() {
        startDischarge()
        session.willSleep()
        XCTAssertEqual(drain(), ["event sleep"])
        XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"])
        _ = session.tick()
        _ = session.tick()
        XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"])
        XCTAssertEqual(drain(), [])
    }

    func testSleepWithoutDischargeIsSilent() {
        session.willSleep()
        XCTAssertEqual(drain(), [])
        XCTAssertEqual(hardware.calls, [])
    }

    func testSleepRestoreIsRetriedOnTick() {
        startDischarge()
        hardware.failing["adapter-on"] = Boom()
        session.willSleep()
        _ = session.tick()
        XCTAssertEqual(hardware.count("adapter-on"), 6, "5 attempts while going to sleep, then one per tick")
    }

    // MARK: Silence limit

    func testTimesOutAfter30AwakeSeconds() {
        now = 1029
        XCTAssertTrue(session.tick())
        now = 1031
        XCTAssertFalse(session.tick())
        send("ping")
        XCTAssertTrue(session.tick())
    }

    func testAnyCompleteLineCountsAsASignOfLife() {
        now = 1025
        send("nonsense")
        now = 1050
        XCTAssertTrue(session.tick())
        now = 1025 + 29
        send("")
        now = 1025 + 29 + 29
        XCTAssertTrue(session.tick())
    }

    func testBytesWithoutANewlineAreNotASignOfLife() {
        now = 1020
        session.receive(Array("pin".utf8))
        now = 1031
        XCTAssertFalse(session.tick())
    }

    func testAnOverlongLineEndedByNewlineIsASignOfLife() {
        session.receive(Array(repeating: UInt8(ascii: "a"), count: 80))
        now = 1020
        session.receive([0x0A])
        now = 1045
        XCTAssertTrue(session.tick())
    }

    func testTimeoutStillChecksFloorAndLid() {
        startDischarge()
        hardware.percent = 70
        now = 1100
        XCTAssertFalse(session.tick())
        XCTAssertEqual(drain(), ["event floor"])
        XCTAssertEqual(hardware.count("adapter-on"), 1)
    }

    // MARK: Refusals, sleep and unsupported keys

    func testRefusedDischargeOnEndsTheRunningDischarge() {
        let refusals: [(setup: () -> Void, reply: String)] = [
            ({ self.hardware.percent = 85 }, "error floor"),
            ({ self.hardware.percent = nil }, "error floor"),
            ({ self.hardware.percent = 90; self.hardware.lidClosed = true }, "error lid")
        ]
        for (index, refusal) in refusals.enumerated() {
            setUp()
            startDischarge(floor: 80, percent: 90)
            refusal.setup()
            send(index == 0 ? "discharge-on 95" : "discharge-on 80")
            XCTAssertEqual(drain(), [refusal.reply])
            XCTAssertEqual(hardware.calls, ["adapter-cut", "adapter-on"], refusal.reply)
            hardware.percent = 85
            _ = session.tick()
            XCTAssertEqual(drain(), [], "the old discharge is gone")
        }
    }

    func testRefusedDischargeOnRestoreIsRetriedOnTick() {
        startDischarge()
        hardware.failing["adapter-on"] = Boom()
        send("discharge-on 95")
        XCTAssertEqual(drain(), ["error floor"])
        _ = session.tick()
        XCTAssertEqual(hardware.count("adapter-on"), 2)
    }

    func testWillSleepRetriesTheRestore() {
        final class FailsTwice: BatterySessionHardware {
            var attempts = 0
            func setAdapterCut(_ cut: Bool) throws {
                guard !cut else { return }
                attempts += 1
                if attempts <= 2 { throw Boom() }
            }
            func setChargeInhibited(_ on: Bool) throws {}
            func setChargeCap(_ percent: Int) throws {}
            func setHardware80(_ on: Bool) throws {}
            func setLED(_ led: MagSafeLED) throws {}
            func setSleepDisabled(_ on: Bool) throws {}
            var isSleepDisabled: Bool? { false }
            var batteryPercent: Int? { 90 }
            var isLidClosed: Bool { false }
        }
        let flaky = FailsTwice()
        var lines: [String] = []
        let other = BatterySession(hardware: flaky, awakeSeconds: { 0 }, pause: {}, emit: { lines.append($0) })
        other.receive(Array("discharge-on 80\n".utf8))
        other.willSleep()
        XCTAssertEqual(flaky.attempts, 3)
        XCTAssertEqual(lines, ["ok", "event sleep"])
        XCTAssertTrue(other.end())
        XCTAssertEqual(flaky.attempts, 3, "already on")
    }

    func testWillSleepGivesUpAfterFiveAttempts() {
        startDischarge()
        hardware.failing["adapter-on"] = Boom()
        session.willSleep()
        XCTAssertEqual(hardware.count("adapter-on"), 5)
        XCTAssertEqual(drain(), ["event sleep"])
    }

    func testDischargeOnIsRefusedBetweenWillSleepAndDidWake() {
        session.willSleep()
        XCTAssertEqual(drain(), [], "nothing was cut, so nothing to report")
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["error sleep"])
        send("charge-cap 80")
        send("ping")
        XCTAssertEqual(drain(), ["ok", "ok"])
        XCTAssertEqual(hardware.calls, ["cap-80"])
        session.didWake()
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["ok"])
        XCTAssertEqual(hardware.calls, ["cap-80", "adapter-cut"])
    }

    func testUnsupportedCommandsLeaveNothingToRestore() {
        let unsupported = SMCBatteryError.unsupported
        hardware.failing["inhibit-true"] = unsupported
        hardware.failing["cap-80"] = unsupported
        hardware.failing["led-green"] = unsupported
        hardware.failing["sleep-true"] = unsupported
        send("charge-inhibit on")
        send("charge-cap 80")
        send("magsafe-led green")
        send("clamshell-sleep on")
        XCTAssertEqual(drain(), Array(repeating: "error unsupported", count: 4))
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, [])
    }

    func testUnsupportedAfterASuccessfulWriteStillRestores() {
        send("charge-cap 80")
        hardware.failing["cap-90"] = SMCBatteryError.unsupported
        send("charge-cap 90")
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["cap-100"])
    }

    func testUnsupportedSleepWriteKeepsThePreviousRecord() {
        hardware.sleepDisabled = false
        send("clamshell-sleep on")
        hardware.failing["sleep-true"] = SMCBatteryError.unsupported
        hardware.sleepDisabled = true
        send("clamshell-sleep on")
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["sleep-false"], "the first record, false, is still the one to restore")
    }

    func testUsersOwnSleepSettingSurvivesOnOffOn() {
        send("clamshell-sleep on")
        send("clamshell-sleep off")
        hardware.sleepDisabled = true
        send("clamshell-sleep on")
        XCTAssertEqual(drain(), ["ok", "ok", "ok"])
        XCTAssertTrue(session.end())
        XCTAssertTrue(hardware.sleepDisabled)
    }

    func testOffWritesBackTheUsersOwnValueAndEndLeavesItAlone() {
        hardware.sleepDisabled = true
        send("clamshell-sleep on")
        send("clamshell-sleep off")
        XCTAssertTrue(hardware.sleepDisabled)
        XCTAssertEqual(hardware.calls, ["sleep-true", "sleep-true"])
        XCTAssertTrue(session.end())
        XCTAssertTrue(hardware.sleepDisabled)
        XCTAssertEqual(hardware.calls, ["sleep-true", "sleep-true"])
    }

    func testFailedOffKeepsTheRecordSoEndStillRestores() {
        send("clamshell-sleep on")
        hardware.failing["sleep-false"] = Boom()
        send("clamshell-sleep off")
        XCTAssertEqual(drain(), ["ok", "error failed"])
        hardware.failing["sleep-false"] = nil
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["sleep-false"])
        XCTAssertFalse(hardware.sleepDisabled)
    }

    func testOffWithdrawsLidPermissionEvenWhenTheWriteFails() {
        send("clamshell-sleep on")
        hardware.failing["sleep-false"] = Boom()
        send("clamshell-sleep off")
        hardware.lidClosed = true
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["ok", "error failed", "error lid"])
    }

    func testOnWithUnreadableSleepSettingWritesNothing() {
        hardware.sleepReadable = false
        send("clamshell-sleep on")
        XCTAssertEqual(drain(), ["error failed"])
        XCTAssertEqual(hardware.calls, [])
        hardware.lidClosed = true
        send("discharge-on 80")
        XCTAssertEqual(drain(), ["error lid"], "no permission was granted")
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, [])
    }

    func testOffWithUnreadableSleepSettingStillClears() {
        hardware.sleepReadable = false
        hardware.sleepDisabled = true
        send("clamshell-sleep off")
        XCTAssertEqual(drain(), ["ok"])
        XCTAssertEqual(hardware.calls, ["sleep-false"])
    }

    // MARK: End

    func testEndRestoresOnlyWhatChanged() {
        send("ping")
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, [])
    }

    func testEndRestoresEachChangedItem() {
        startDischarge()
        send("charge-inhibit on")
        send("charge-cap 80")
        send("magsafe-led amber")
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["adapter-on", "inhibit-false", "cap-100", "led-system"])
    }

    func testEndRestoresAfterTheDischargeAlreadyEnded() {
        startDischarge()
        send("discharge-off")
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, [], "the adapter is already on")
    }

    func testEndRestoresAnItemWhoseCommandFailed() {
        hardware.failing["led-green"] = SMCBatteryError.notConfirmed("ACLC")
        send("magsafe-led green")
        XCTAssertEqual(drain(), ["error failed"])
        hardware.failing["led-green"] = nil
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["led-green", "led-system"])
    }

    func testEndPutsBackSleepOnlyWhenTheSessionTurnedItOn() {
        send("clamshell-sleep on")
        XCTAssertTrue(hardware.sleepDisabled)
        XCTAssertTrue(session.end())
        XCTAssertFalse(hardware.sleepDisabled)
        XCTAssertEqual(hardware.calls, ["sleep-true", "sleep-false"])
    }

    func testEndKeepsTheUsersOwnSleepSetting() {
        hardware.sleepDisabled = true
        send("clamshell-sleep on")
        XCTAssertTrue(session.end())
        XCTAssertTrue(hardware.sleepDisabled)
        XCTAssertEqual(hardware.calls, ["sleep-true"])
    }

    func testEndPutsBackTheValueFoundBeforeTheFirstOn() {
        send("clamshell-sleep on")
        send("clamshell-sleep on")
        XCTAssertTrue(session.end())
        XCTAssertFalse(hardware.sleepDisabled, "the second on must not record the first one's value")
    }

    func testClamshellOffAlwaysClearsAndEndLeavesItAlone() {
        hardware.sleepDisabled = true
        send("clamshell-sleep off")
        XCTAssertEqual(drain(), ["ok"])
        XCTAssertFalse(hardware.sleepDisabled)
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, ["sleep-false"])
    }

    func testEndAfterOnThenOffDoesNotWriteAgain() {
        send("clamshell-sleep on")
        send("clamshell-sleep off")
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, [])
    }

    func testEndLeavesHardware80() {
        send("hardware-80 on")
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, [])
    }

    func testEndRetriesAndReportsFailure() {
        startDischarge()
        send("magsafe-led amber")
        hardware.failing["adapter-on"] = Boom()
        hardware.calls = []
        XCTAssertFalse(session.end())
        XCTAssertEqual(hardware.count("adapter-on"), 5)
        XCTAssertEqual(hardware.count("led-system"), 1)
    }

    func testEndStopsRetryingOnceAnAttemptWorks() {
        // A setter that fails twice and then works, to see that the attempts stop at the first success.
        final class Flaky: BatterySessionHardware {
            var attempts = 0
            func setAdapterCut(_ cut: Bool) throws {
                guard !cut else { return }
                attempts += 1
                if attempts < 3 { throw Boom() }
            }
            func setChargeInhibited(_ on: Bool) throws {}
            func setChargeCap(_ percent: Int) throws {}
            func setHardware80(_ on: Bool) throws {}
            func setLED(_ led: MagSafeLED) throws {}
            func setSleepDisabled(_ on: Bool) throws {}
            var isSleepDisabled: Bool? { false }
            var batteryPercent: Int? { 90 }
            var isLidClosed: Bool { false }
        }
        let flaky = Flaky()
        let other = BatterySession(hardware: flaky, awakeSeconds: { 0 }, pause: {}, emit: { _ in })
        other.receive(Array("discharge-on 80\n".utf8))
        XCTAssertTrue(other.end())
        XCTAssertEqual(flaky.attempts, 3)
    }

    /// An SMC that refuses everything for a moment must not cost the last chance to restore.
    private func refuseAdapterUntil(_ time: TimeInterval) {
        hardware.failing["adapter-on"] = SMCBatteryError.writeFailed("CHIE")
        onPause = { [unowned self] in
            if self.now >= time { self.hardware.failing["adapter-on"] = nil }
        }
    }

    func testEndOutlastsAFaultOf300Milliseconds() {
        startDischarge()
        refuseAdapterUntil(now + 0.3)
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.count("adapter-on"), 3)
    }

    func testWillSleepOutlastsAFaultOf300Milliseconds() {
        startDischarge()
        refuseAdapterUntil(now + 0.3)
        session.willSleep()
        XCTAssertEqual(hardware.count("adapter-on"), 3)
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.count("adapter-on"), 3, "already back on")
    }

    /// How long each call of the real hardware takes when nothing is ever confirmed.
    private func stickEverything() {
        for call in ["adapter-on", "inhibit-false", "cap-100", "led-system", "sleep-false"] {
            hardware.failing[call] = Boom()
        }
        hardware.onCall = { [unowned self] call in
            switch call {
            case "led-system": break
            case "sleep-false": self.now += BatterySession.sleepSettingLimit
            default: self.now += SMCBatteryControl.longestWrite
            }
        }
    }

    func testEndTriesEverythingAndStaysBelowFiveSecondsWhenAllOfItIsStuck() {
        startDischarge()
        send("charge-inhibit on")
        send("charge-cap 80")
        send("magsafe-led amber")
        send("clamshell-sleep on")
        hardware.calls = []
        stickEverything()
        let began = now
        XCTAssertFalse(session.end())
        XCTAssertEqual(Set(hardware.calls), ["adapter-on", "inhibit-false", "cap-100", "led-system", "sleep-false"])
        XCTAssertLessThan(now - began, 5)
    }

    func testOneStuckItemIsTriedAgainAndStaysBelowFiveSeconds() {
        for (command, call) in [("discharge-on 80", "adapter-on"), ("clamshell-sleep on", "sleep-false")] {
            setUp()
            send(command)
            stickEverything()
            let began = now
            XCTAssertFalse(session.end())
            XCTAssertGreaterThan(hardware.count(call), 1, call)
            XCTAssertLessThan(now - began, 5, call)
        }
    }

    func testWillSleepStaysBelowFiveSecondsWhenTheAdapterIsStuck() {
        startDischarge()
        stickEverything()
        let began = now
        session.willSleep()
        XCTAssertGreaterThan(hardware.count("adapter-on"), 1)
        XCTAssertLessThan(now - began, 5)
    }

    func testEndRunsOnce() {
        startDischarge()
        XCTAssertTrue(session.end())
        hardware.calls = []
        XCTAssertTrue(session.end())
        XCTAssertEqual(hardware.calls, [])

        let failing = FakeBatteryHardware()
        failing.failing["adapter-on"] = Boom()
        let other = BatterySession(hardware: failing, awakeSeconds: { 0 }, pause: {}, emit: { _ in })
        other.receive(Array("discharge-on 80\n".utf8))
        XCTAssertFalse(other.end())
        let attempts = failing.calls.count
        XCTAssertFalse(other.end(), "the first result stands")
        XCTAssertEqual(failing.calls.count, attempts)
    }

    func testEndedSessionIgnoresInputTicksAndSleep() {
        XCTAssertTrue(session.end())
        send("magsafe-led amber")
        send("discharge-on 80")
        session.willSleep()
        XCTAssertFalse(session.tick())
        XCTAssertEqual(drain(), [])
        XCTAssertEqual(hardware.calls, [])
    }
}
