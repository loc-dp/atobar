@testable import AtoCore
import AtoFanControlKit
import SMCKit
import XCTest

/// Starts real battery sessions through the installed helper, so it cuts the adapter for about 20 s. Skipped
/// unless `ATOBAR_HW_TESTS=1`, and also when the Mac could not take it: no current helper, no adapter
/// plugged in, a closed lid, or less than 30% charge. At most one point of charge is used, and everything is put back
/// afterwards, also when a check fails.
final class BatteryHardwareTests: XCTestCase {
    private static let holdSeconds: TimeInterval = 20
    private static let restoreLimit: TimeInterval = 2

    private var control: SMCBatteryControl!
    /// The helper of the test that runs it itself, so the final restore can tell that it is still running.
    private var ownHelper: Process?
    private var floor = 0
    private var chargeBefore = 0.0

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let helper = await FanHelperInstaller.helperState()
        try XCTSkipUnless(helper == .current, "the helper is \(helper), not the current version")
        let battery = BatterySampler().sample()
        try XCTSkipUnless(battery.hasBattery, "this Mac has no battery")
        try XCTSkipUnless(battery.isPluggedIn, "the Mac runs on battery power")
        try XCTSkipIf(battery.chargePercent < 30, "the charge is below 30%")
        guard let smc = SMCConnection() else { throw XCTSkip("cannot open AppleSMC") }
        let control = SMCBatteryControl(smc: smc)
        try XCTSkipIf(MacBatteryHardware(control: control).isLidClosed, "the lid is closed")
        try XCTSkipUnless(control.hardware.canDischarge, "this Mac cannot switch its adapter off")
        try XCTSkipIf(control.isAdapterCut != false, "the adapter is already off, or nobody knows")
        self.control = control
        chargeBefore = battery.chargePercent
        // Five points below the charge, so the helper ends the discharge only if something is wrong.
        floor = min(95, max(BatteryCommand.floorRange.lowerBound, Int(battery.chargePercent) - 5))

        // Last to run, after the sessions of the test have been closed. A session that ended as it should has
        // put everything back, and the full restore would also reset what the owner set: the charge cap, the
        // 80% hold and the LED. So it only runs when the adapter is still cut or the helper is still running.
        addTeardownBlock { [unowned self] in
            if control.isAdapterCut != false || ownHelper?.isRunning == true {
                let restored = await BatteryRecovery.restoreHardware()
                XCTAssertTrue(
                    restored,
                    "could not restore the battery. Run: sudo \(FanHelperInstaller.helperPath) battery-restore"
                )
            }
            XCTAssertEqual(control.isAdapterCut, false, "the adapter is still off")
        }
    }

    // MARK: Ending a session

    func testStopRestoresTheAdapterWithinTwoSeconds() async throws {
        let client = openSessionClient()
        try await client.send(.dischargeOn(floor: floor))
        XCTAssertEqual(control.isAdapterCut, true, "the discharge did not start")
        try await Task.sleep(nanoseconds: UInt64(Self.holdSeconds * 1_000_000_000))
        XCTAssertEqual(control.isAdapterCut, true, "the discharge ended by itself")

        let started = Date()
        await client.stop()
        XCTAssertLessThan(Date().timeIntervalSince(started), Self.restoreLimit)
        XCTAssertEqual(control.isAdapterCut, false)
        assertLittleChargeUsed()
    }

    func testKillingTheProcessThatHoldsTheSessionRestoresTheAdapterWithinTwoSeconds() throws {
        // `sudo` ends the session when its input closes. The app owns the only write end of that pipe, so
        // a stand-in process owns it here: killing it plays the part of the app being killed.
        let input = Pipe()
        let output = Pipe()
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        helper.arguments = ["-n", FanHelperInstaller.helperPath, "battery-session"]
        helper.standardInput = input
        helper.standardOutput = output
        helper.standardError = FileHandle.nullDevice
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
        holder.arguments = ["600"]
        addTeardownBlock { [control] in
            // Closes the input of the session if the test stopped before the holder took it over.
            try? input.fileHandleForWriting.close()
            if holder.isRunning { holder.terminate() }
            if let control, !self.wait(upTo: 10, until: { !helper.isRunning && control.isAdapterCut == false }) {
                XCTFail("the session did not end by itself")
            }
        }

        ownHelper = helper
        try helper.run()
        let reply = output.fileHandleForReading.fileDescriptor
        let commands = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(commands, F_SETNOSIGPIPE, 1)
        XCTAssertEqual(readLine(from: reply, timeout: 5), "ready")
        let line = Array("\(BatteryCommand.dischargeOn(floor: floor).line)\n".utf8)
        XCTAssertEqual(write(commands, line, line.count), line.count)
        XCTAssertEqual(readLine(from: reply, timeout: 5), "ok")
        XCTAssertEqual(control.isAdapterCut, true, "the discharge did not start")

        // The holder takes a copy of the write end, then this test lets go of its own.
        holder.standardOutput = input.fileHandleForWriting
        try holder.run()
        try input.fileHandleForWriting.close()
        Thread.sleep(forTimeInterval: Self.holdSeconds)
        XCTAssertEqual(control.isAdapterCut, true, "the discharge ended by itself")

        let killed = Date()
        kill(holder.processIdentifier, SIGKILL)
        XCTAssertTrue(wait(upTo: Self.restoreLimit) { control.isAdapterCut == false }, "the adapter stayed off")
        XCTAssertLessThan(Date().timeIntervalSince(killed), Self.restoreLimit + 0.5)
        assertLittleChargeUsed()
    }

    // MARK: One session at a time

    func testSecondSessionIsBusy() async throws {
        let first = openSessionClient()
        try await first.send(.dischargeOn(floor: floor))
        XCTAssertEqual(control.isAdapterCut, true, "the discharge did not start")

        let second = openSessionClient()
        do {
            try await second.send(.ping)
            XCTFail("a second session opened")
        } catch let error as BatterySessionError {
            XCTAssertEqual(error, .busy)
        }
        // The first one is not disturbed by it.
        XCTAssertEqual(control.isAdapterCut, true)
        try await first.send(.ping)

        await first.stop()
        XCTAssertEqual(control.isAdapterCut, false)
    }

    // MARK: Helpers

    /// A client that is closed before the final restore of `setUp`, whatever happens in the test.
    private func openSessionClient() -> BatterySessionClient {
        let client = BatterySessionClient()
        addTeardownBlock { await client.stop() }
        return client
    }

    /// The charge is whole points, so a fall of one can come from a tiny change near the edge of one.
    private func assertLittleChargeUsed(file: StaticString = #filePath, line: UInt = #line) {
        let drop = chargeBefore - BatterySampler().sample().chargePercent
        XCTAssertLessThanOrEqual(drop, 1, "the test used \(drop) points of charge", file: file, line: line)
    }

    private func wait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    /// One line without its newline, or nil when none came in time or the stream ended.
    private func readLine(from descriptor: Int32, timeout: TimeInterval) -> String? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        var bytes: [UInt8] = []
        while true {
            var item = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
            guard poll(&item, 1, milliseconds) > 0 else { return nil }
            var byte: UInt8 = 0
            guard read(descriptor, &byte, 1) == 1 else { return nil }
            if byte == 0x0A { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
    }
}
