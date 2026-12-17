import XCTest
@testable import SMCKit

/// Dictionary-backed SMC that records every write. A write can be refused, accepted but never
/// applied, applied only after a number of reads, or rewritten on the way in (CHIE keeps bits
/// the app never sets).
private final class FakeSMCKeys: SMCKeyAccess {
    struct Entry {
        var size: Int
        var bytes: [UInt8]
    }

    var entries: [String: Entry] = [:]
    var writes: [(key: String, bytes: [UInt8])] = []
    var refusing: Set<String> = []
    var ignoring: Set<String> = []
    /// Keys the SMC gives no answer about, as when the call itself fails.
    var unanswered: Set<String> = []
    /// Keys that exist but give no value.
    var unreadable: Set<String> = []
    private(set) var lookups: [String] = []
    /// Reads that still return the old value after a write, per key.
    var delayedReads: [String: Int] = [:]
    var transforms: [String: ([UInt8]) -> [UInt8]] = [:]

    private var pending: [String: (bytes: [UInt8], readsLeft: Int)] = [:]
    private(set) var reads: [String: Int] = [:]

    func add(_ key: String, _ bytes: [UInt8]) {
        entries[key] = Entry(size: bytes.count, bytes: bytes)
    }

    func lookUp(_ key: String) -> SMCKeyLookup {
        lookups.append(key)
        if unanswered.contains(key) { return .unanswered }
        return entries[key].map { .found(SMCKeyInfo(dataType: "ui8 ", dataSize: $0.size)) } ?? .missing
    }

    func rawBytes(_ key: String) -> [UInt8]? {
        guard !unreadable.contains(key), var entry = entries[key] else { return nil }
        reads[key, default: 0] += 1
        if var next = pending[key] {
            if next.readsLeft <= 0 {
                entry.bytes = next.bytes
                entries[key] = entry
                pending[key] = nil
            } else {
                next.readsLeft -= 1
                pending[key] = next
            }
        }
        return entry.bytes
    }

    func writeRaw(_ key: String, _ bytes: [UInt8]) -> Bool {
        guard !unanswered.contains(key), let entry = entries[key], entry.size == bytes.count else { return false }
        writes.append((key, bytes))
        if refusing.contains(key) { return false }
        if ignoring.contains(key) { return true }
        let stored = transforms[key]?(bytes) ?? bytes
        let delay = delayedReads[key] ?? 0
        if delay > 0 {
            pending[key] = (stored, delay)
        } else {
            entries[key]?.bytes = stored
        }
        return true
    }

    func value(_ key: String) -> [UInt8]? { entries[key]?.bytes }
}

final class SMCBatteryControlTests: XCTestCase {
    private var keys: FakeSMCKeys!
    private var pauses = 0
    private var now: TimeInterval = 0
    /// Runs after each pause, with the time it has become.
    private var onPause: ((TimeInterval) -> Void)?

    override func setUp() {
        keys = FakeSMCKeys()
        pauses = 0
        now = 0
        onPause = nil
    }

    private func makeControl() -> SMCBatteryControl {
        SMCBatteryControl(
            keys: keys,
            pause: { [unowned self] in
                self.pauses += 1
                self.now += 0.2
                self.onPause?(self.now)
            },
            awakeSeconds: { [unowned self] in self.now }
        )
    }

    private func assertWrites(_ expected: [(String, [UInt8])], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(keys.writes.map(\.key), expected.map(\.0), file: file, line: line)
        XCTAssertEqual(keys.writes.map(\.bytes), expected.map(\.1), file: file, line: line)
    }

    // MARK: adapter

    func testCutUsesCHIEWhenPresent() throws {
        keys.add("CHIE", [0x00])
        keys.add("CH0I", [0x00])
        let control = makeControl()
        try control.setAdapterCut(true)
        assertWrites([("CHIE", [0x08])])
        XCTAssertEqual(control.isAdapterCut, true)
    }

    func testCutFallsBackToCH0I() throws {
        keys.add("CH0I", [0x00])
        let control = makeControl()
        try control.setAdapterCut(true)
        assertWrites([("CH0I", [0x01])])
        XCTAssertEqual(control.isAdapterCut, true)
        try control.setAdapterCut(false)
        XCTAssertEqual(keys.writes.last?.bytes, [0x00])
        XCTAssertEqual(control.isAdapterCut, false)
    }

    func testAdapterOnIsConfirmedByBit() throws {
        keys.add("CHIE", [0x18])
        keys.transforms["CHIE"] = { [$0[0] | 0x10] }
        let control = makeControl()
        try control.setAdapterCut(false)
        assertWrites([("CHIE", [0x00])])
        XCTAssertEqual(keys.value("CHIE"), [0x10])
        XCTAssertEqual(control.isAdapterCut, false)
    }

    func testCutReads0x18AsCut() {
        keys.add("CHIE", [0x18])
        XCTAssertEqual(makeControl().isAdapterCut, true)
    }

    func testAdapterIsNotCutWithoutAKey() {
        XCTAssertEqual(makeControl().isAdapterCut, false)
    }

    /// Neither an SMC that does not answer nor a key without a value says that the adapter is on.
    func testUnreadableKeySaysNothingAboutTheAdapter() {
        keys.add("CHIE", [0x08])
        keys.unanswered = ["CHIE"]
        XCTAssertNil(makeControl().isAdapterCut)
        keys.unanswered = ["CH0I"]
        XCTAssertEqual(makeControl().isAdapterCut, true)
        keys.entries["CHIE"] = nil
        XCTAssertNil(makeControl().isAdapterCut, "the older key may be there")
        keys.unanswered = []
        keys.unreadable = ["CHIE"]
        keys.add("CHIE", [0x08])
        XCTAssertNil(makeControl().isAdapterCut)
    }

    // MARK: confirmation

    func testNormalWriteCostsNoPause() throws {
        keys.add("CHWA", [0x00])
        try makeControl().setHardware80(true)
        XCTAssertEqual(pauses, 0)
        XCTAssertEqual(keys.reads["CHWA"], 1)
    }

    func testLateReadbackIsAccepted() throws {
        keys.add("CHWA", [0x00])
        keys.delayedReads["CHWA"] = 2
        try makeControl().setHardware80(true)
        XCTAssertEqual(keys.reads["CHWA"], 3)
        XCTAssertEqual(pauses, 2)
    }

    func testReadbackThatNeverChangesThrows() {
        keys.add("ACLC", [0x00])
        keys.ignoring = ["ACLC"]
        XCTAssertThrowsError(try makeControl().setLED(.green)) {
            XCTAssertEqual($0 as? SMCBatteryError, .notConfirmed("ACLC"))
        }
        XCTAssertEqual(keys.reads["ACLC"], 5)
        XCTAssertEqual(pauses, 4)
    }

    func testRefusedWriteIsWriteFailed() {
        keys.add("CHWA", [0x00])
        keys.refusing = ["CHWA"]
        XCTAssertThrowsError(try makeControl().setHardware80(true)) {
            XCTAssertEqual($0 as? SMCBatteryError, .writeFailed("CHWA"))
        }
        XCTAssertNil(keys.reads["CHWA"])
    }

    func testLEDSystemIsNotCompared() throws {
        keys.add("ACLC", [0x03])
        keys.ignoring = ["ACLC"]
        try makeControl().setLED(.system)
        assertWrites([("ACLC", [0x00])])
    }

    func testLEDColoursWriteTheirCodes() throws {
        keys.add("ACLC", [0x00])
        let control = makeControl()
        for led in [MagSafeLED.off, .green, .amber, .system] {
            try control.setLED(led)
        }
        assertWrites([("ACLC", [0x01]), ("ACLC", [0x03]), ("ACLC", [0x04]), ("ACLC", [0x00])])
    }

    // MARK: charge

    func testInhibitPrefersCHTE() throws {
        keys.add("CHTE", [0, 0, 0, 0])
        keys.add("CH0C", [0])
        let control = makeControl()
        try control.setChargeInhibited(true)
        try control.setChargeInhibited(false)
        assertWrites([("CHTE", [1, 0, 0, 0]), ("CHTE", [0, 0, 0, 0])])
    }

    func testInhibitWritesBothCH0BAndCH0C() throws {
        keys.add("CH0B", [0])
        keys.add("CH0C", [0])
        let control = makeControl()
        try control.setChargeInhibited(true)
        XCTAssertEqual(Set(keys.writes.map(\.key)), ["CH0B", "CH0C"])
        XCTAssertTrue(keys.writes.allSatisfy { $0.bytes == [0x02] })
        keys.writes = []
        try control.setChargeInhibited(false)
        XCTAssertEqual(Set(keys.writes.map(\.key)), ["CH0B", "CH0C"])
        XCTAssertTrue(keys.writes.allSatisfy { $0.bytes == [0x00] })
    }

    func testAllowStillWritesCH0BWhenCH0CFails() {
        keys.add("CH0B", [0x02])
        keys.add("CH0C", [0x02])
        keys.refusing = ["CH0C"]
        XCTAssertThrowsError(try makeControl().setChargeInhibited(false)) {
            XCTAssertEqual($0 as? SMCBatteryError, .writeFailed("CH0C"))
        }
        XCTAssertEqual(keys.value("CH0B"), [0x00])
    }

    func testRestoreAllAllowsCH0BWhenCH0CFails() {
        keys.add("CH0B", [0x02])
        keys.add("CH0C", [0x02])
        keys.refusing = ["CH0C"]
        XCTAssertFalse(makeControl().restoreAll())
        XCTAssertEqual(keys.value("CH0B"), [0x00])
    }

    func testInhibitReportsFirstErrorAfterTryingBothKeys() {
        keys.add("CH0B", [0x00])
        keys.add("CH0C", [0x00])
        keys.refusing = ["CH0C", "CH0B"]
        XCTAssertThrowsError(try makeControl().setChargeInhibited(true)) {
            XCTAssertEqual($0 as? SMCBatteryError, .writeFailed("CH0C"))
        }
        XCTAssertEqual(keys.writes.map(\.key), ["CH0C", "CH0B"])
    }

    func testInhibitWorksWithCH0COnly() throws {
        keys.add("CH0C", [0])
        try makeControl().setChargeInhibited(true)
        assertWrites([("CH0C", [0x02])])
    }

    func testCapIsClamped() throws {
        keys.add("BCLM", [100])
        let control = makeControl()
        try control.setChargeCap(5)
        try control.setChargeCap(130)
        assertWrites([("BCLM", [20]), ("BCLM", [100])])
    }

    func testCapPassesThroughInRange() throws {
        keys.add("BCLM", [100])
        try makeControl().setChargeCap(80)
        assertWrites([("BCLM", [80])])
    }

    // MARK: support

    func testMissingKeysAreUnsupported() {
        let control = makeControl()
        let operations: [() throws -> Void] = [
            { try control.setAdapterCut(true) },
            { try control.setChargeInhibited(true) },
            { try control.setChargeCap(80) },
            { try control.setHardware80(true) },
            { try control.setLED(.green) }
        ]
        for operation in operations {
            XCTAssertThrowsError(try operation()) { XCTAssertEqual($0 as? SMCBatteryError, .unsupported) }
        }
        XCTAssertTrue(keys.writes.isEmpty)
        XCTAssertEqual(control.hardware, BatteryHardware())
    }

    func testWrongKeySizeIsNotWritten() {
        keys.entries["CHIE"] = .init(size: 2, bytes: [0, 0])
        keys.entries["CHTE"] = .init(size: 1, bytes: [0])
        let control = makeControl()
        XCTAssertFalse(control.hardware.canDischarge)
        XCTAssertFalse(control.hardware.canInhibitCharge)
        XCTAssertThrowsError(try control.setAdapterCut(true)) {
            XCTAssertEqual($0 as? SMCBatteryError, .unsupported)
        }
        XCTAssertThrowsError(try control.setChargeInhibited(true)) {
            XCTAssertEqual($0 as? SMCBatteryError, .unsupported)
        }
        XCTAssertTrue(keys.writes.isEmpty)
    }

    func testWrongSizedCHTEFallsBackToCH0C() throws {
        keys.entries["CHTE"] = .init(size: 1, bytes: [0])
        keys.add("CH0C", [0])
        try makeControl().setChargeInhibited(true)
        assertWrites([("CH0C", [0x02])])
    }

    func testUnansweredLookupIsAFailureAndNotAMissingKey() {
        let control = makeControl()
        let operations: [(key: String, run: () throws -> Void)] = [
            ("CHIE", { try control.setAdapterCut(false) }),
            ("CH0I", { try control.setAdapterCut(false) }),
            ("CHTE", { try control.setChargeInhibited(false) }),
            ("CH0C", { try control.setChargeInhibited(false) }),
            ("BCLM", { try control.setChargeCap(100) }),
            ("CHWA", { try control.setHardware80(false) }),
            ("ACLC", { try control.setLED(.system) })
        ]
        for (key, run) in operations {
            keys.unanswered = [key]
            XCTAssertThrowsError(try run(), key) { XCTAssertEqual($0 as? SMCBatteryError, .writeFailed(key)) }
        }
    }

    func testUnansweredCH0CDoesNotLeaveCH0BInhibiting() {
        keys.add("CH0C", [0x02])
        keys.add("CH0B", [0x02])
        keys.unanswered = ["CH0C"]
        XCTAssertThrowsError(try makeControl().setChargeInhibited(false)) {
            XCTAssertEqual($0 as? SMCBatteryError, .writeFailed("CH0C"))
        }
        XCTAssertEqual(keys.value("CH0B"), [0x00])
    }

    /// Detection runs at every launch: one question per key, whatever the answer.
    func testDetectionAsksOnceAndNeverWaits() {
        let asked = ["CHIE", "CH0I", "CHTE", "CH0C", "BCLM", "CHWA", "ACLC"]
        XCTAssertEqual(makeControl().hardware, BatteryHardware())
        XCTAssertEqual(keys.lookups, asked)
        keys.unanswered = Set(asked)
        XCTAssertEqual(makeControl().hardware, BatteryHardware())
        XCTAssertEqual(keys.lookups, asked + asked)
        XCTAssertEqual(pauses, 0)
    }

    func testLookupTellsAMissingKeyFromAnError() {
        var info = SMCKeyDataKeyInfo()
        XCTAssertEqual(SMCConnection.lookup(result: 0, keyInfo: info), .unanswered, "a key without data")
        XCTAssertEqual(SMCConnection.lookup(result: 0x84, keyInfo: info), .missing)
        for result: UInt8 in [0x01, 0x80, 0x82, 0x85, 0xFF] {
            XCTAssertEqual(SMCConnection.lookup(result: result, keyInfo: info), .unanswered, "\(result)")
        }
        info.dataSize = 1
        info.dataType = SMCValueCodec.fourCC("hex_")
        XCTAssertEqual(
            SMCConnection.lookup(result: 0, keyInfo: info), .found(SMCKeyInfo(dataType: "hex_", dataSize: 1))
        )
    }

    func testHardwareReflectsPresentKeys() {
        keys.add("CH0I", [0])
        keys.add("CH0C", [0])
        keys.add("BCLM", [100])
        keys.add("ACLC", [0])
        XCTAssertEqual(
            makeControl().hardware,
            BatteryHardware(canDischarge: true, canInhibitCharge: true, canCapCharge: true, hasHardware80: false, hasLED: true)
        )
    }

    // MARK: temperature

    func testTemperatureReadsTB0T() {
        keys.entries["TB0T"] = .init(size: 1, bytes: [31])
        XCTAssertEqual(makeControl().temperature(), 31)
    }

    func testTemperatureOutsideRangeIsNil() {
        keys.entries["TB0T"] = .init(size: 1, bytes: [200])
        XCTAssertNil(makeControl().temperature())
        keys.entries["TB0T"] = nil
        XCTAssertNil(makeControl().temperature())
    }

    // MARK: restore

    func testRestoreAllWritesSafeValues() {
        keys.add("CHIE", [0x08])
        keys.add("CHTE", [1, 0, 0, 0])
        keys.add("BCLM", [80])
        keys.add("CHWA", [1])
        keys.add("ACLC", [0x03])
        XCTAssertTrue(makeControl().restoreAll())
        XCTAssertEqual(keys.value("CHIE"), [0x00])
        XCTAssertEqual(keys.value("CHTE"), [0, 0, 0, 0])
        XCTAssertEqual(keys.value("BCLM"), [100])
        XCTAssertEqual(keys.value("CHWA"), [0])
        XCTAssertEqual(keys.value("ACLC"), [0x00])
    }

    func testRestoreAllContinuesAfterAFailure() {
        keys.add("CHIE", [0x08])
        keys.add("CHTE", [1, 0, 0, 0])
        keys.add("ACLC", [0x03])
        keys.refusing = ["CHTE"]
        XCTAssertFalse(makeControl().restoreAll())
        XCTAssertEqual(keys.value("CHIE"), [0x00])
        XCTAssertEqual(keys.value("ACLC"), [0x00])
    }

    func testRestoreAllReportsAnAdapterItCouldNotAskAbout() {
        keys.add("CHIE", [0x08])
        keys.unanswered = ["CHIE"]
        XCTAssertFalse(makeControl().restoreAll())
        XCTAssertEqual(keys.value("CHIE"), [0x08])
    }

    func testRestoreAllOutlastsAShortFault() {
        keys.add("CHIE", [0x08])
        keys.add("ACLC", [0x03])
        keys.unanswered = ["CHIE"]
        keys.refusing = ["ACLC"]
        onPause = { [unowned self] now in
            guard now >= 0.3 else { return }
            self.keys.unanswered = []
            self.keys.refusing = []
        }
        XCTAssertTrue(makeControl().restoreAll())
        XCTAssertEqual(keys.value("CHIE"), [0x00])
        XCTAssertEqual(keys.value("ACLC"), [0x00])
    }

    func testRestoreAllReportsAKeyThatNeverConfirms() {
        keys.add("CHIE", [0x08])
        keys.add("CHTE", [1, 0, 0, 0])
        keys.add("BCLM", [80])
        keys.ignoring = ["CHIE"]
        XCTAssertFalse(makeControl().restoreAll())
        XCTAssertEqual(keys.value("CHTE"), [0, 0, 0, 0])
        XCTAssertEqual(keys.value("BCLM"), [100])
        XCTAssertGreaterThan(keys.writes.filter { $0.key == "CHIE" }.count, 1, "tried again")
    }

    /// Launch recovery waits 15 s for this.
    func testRestoreAllStaysShortWhenNothingConfirms() {
        for (key, size) in [("CHIE", 1), ("CH0B", 1), ("CH0C", 1), ("BCLM", 1), ("CHWA", 1), ("ACLC", 1)] {
            keys.add(key, Array(repeating: 1, count: size))
        }
        keys.ignoring = Set(keys.entries.keys)
        XCTAssertFalse(makeControl().restoreAll())
        XCTAssertEqual(Set(keys.writes.map(\.key)), Set(keys.entries.keys))
        XCTAssertLessThan(now, 5)
    }

    func testRestoreAllSkipsKeysThisMacLacks() {
        keys.add("CHIE", [0x08])
        XCTAssertTrue(makeControl().restoreAll())
        XCTAssertEqual(keys.writes.map(\.key), ["CHIE"])
    }
}
