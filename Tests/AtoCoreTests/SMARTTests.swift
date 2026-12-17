import Foundation
import XCTest
@testable import AtoCore

final class FakeSMARTReader: SMARTReading, @unchecked Sendable {
    var disks: [SMARTDiskStatus] = []
    private(set) var calls = 0

    func readAll() -> [SMARTDiskStatus] {
        calls += 1
        return disks
    }
}

final class SMARTTests: XCTestCase {
    // MARK: - Fixture helpers

    private func putLE(_ value: UInt64, at offset: Int, into buf: inout [UInt8]) {
        for i in 0..<8 { buf[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(i))) }
    }

    /// A real drive as `smartctl -a disk0` reports it.
    private func ownerDriveBytes() -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 512)
        buf[0] = 0
        buf[1] = UInt8(313 & 0xFF)
        buf[2] = UInt8(313 >> 8)
        buf[3] = 100
        buf[4] = 99
        buf[5] = 9
        putLE(1000, at: 32, into: &buf)
        putLE(460_724_293, at: 48, into: &buf)
        putLE(4370, at: 128, into: &buf)
        putLE(13, at: 144, into: &buf)
        putLE(0, at: 160, into: &buf)
        return buf
    }

    private func parseOwner(_ edit: (inout [UInt8]) -> Void = { _ in }) -> SMARTDiskStatus? {
        var buf = ownerDriveBytes()
        edit(&buf)
        return NVMeSMARTParser.parse(buf, id: "disk", name: "APPLE SSD AP0512Z")
    }

    // MARK: - Parser

    func testParsesOwnerDriveValues() throws {
        let s = try XCTUnwrap(parseOwner())
        XCTAssertEqual(s.id, "disk")
        XCTAssertEqual(s.deviceName, "APPLE SSD AP0512Z")
        XCTAssertEqual(s.temperatureCelsius, 40)
        XCTAssertEqual(s.lifeUsedPercent, 9)
        XCTAssertEqual(s.dataWrittenBytes, 235_890_838_016_000)
        XCTAssertEqual(s.dataReadBytes, 512_000_000)
        XCTAssertEqual(s.powerOnHours, 4370)
        XCTAssertEqual(s.unsafeShutdowns, 13)
        XCTAssertEqual(s.mediaErrors, 0)
        XCTAssertEqual(s.criticalWarning, 0)
        XCTAssertEqual(s.availableSparePercent, 100)
        XCTAssertEqual(s.availableSpareThresholdPercent, 99)
        XCTAssertTrue(s.hasHealthData)
        XCTAssertEqual(s.health, .healthy)
        XCTAssertTrue(s.isHealthy)
    }

    func testShortBufferReturnsNil() {
        XCTAssertNil(NVMeSMARTParser.parse([UInt8](repeating: 0, count: 100), id: "x", name: "x"))
    }

    func testCounterSaturates() throws {
        let hours = try XCTUnwrap(parseOwner { $0[128 + 8] = 1 })
        XCTAssertEqual(hours.powerOnHours, Int.max)

        let written = try XCTUnwrap(parseOwner { buf in
            for i in 0..<16 { buf[48 + i] = 0 }
            self.putLE(UInt64.max / 1000, at: 48, into: &buf)
        })
        XCTAssertEqual(written.dataWrittenBytes, UInt64.max)
    }

    func testHealthStates() throws {
        let critical = try XCTUnwrap(parseOwner { $0[0] = 0x04 })
        XCTAssertEqual(critical.health, .warning)
        XCTAssertFalse(critical.isHealthy)

        let lowSpare = try XCTUnwrap(parseOwner { $0[3] = 5; $0[4] = 10 })
        XCTAssertEqual(lowSpare.health, .warning)
        XCTAssertFalse(lowSpare.isHealthy)

        let worn = try XCTUnwrap(parseOwner { $0[5] = 90 })
        XCTAssertEqual(worn.health, .worn)
        XCTAssertTrue(worn.isHealthy)

        let fine = try XCTUnwrap(parseOwner { $0[5] = 89 })
        XCTAssertEqual(fine.health, .healthy)
        XCTAssertTrue(fine.isHealthy)

        let noData = SMARTDiskStatus(id: "usb", deviceName: "USB Disk", hasHealthData: false)
        XCTAssertEqual(noData.health, .unknown)
        XCTAssertFalse(noData.isHealthy)
    }

    func testDecodesOldJSONWithoutHealthFields() throws {
        let json = #"{"id":"d","deviceName":"D","isHealthy":true}"#
        let s = try JSONDecoder().decode(SMARTDiskStatus.self, from: Data(json.utf8))
        XCTAssertFalse(s.hasHealthData)
        XCTAssertNil(s.dataWrittenBytes)
        XCTAssertEqual(s.health, .unknown)
        XCTAssertFalse(s.isHealthy, "a stored isHealthy never overrides the derived health")

        let owner = try XCTUnwrap(parseOwner())
        let roundTripped = try JSONDecoder().decode(SMARTDiskStatus.self, from: JSONEncoder().encode(owner))
        XCTAssertEqual(roundTripped, owner)
    }

    // MARK: - Monitor

    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    private func goodDrive() -> SMARTDiskStatus {
        NVMeSMARTParser.parse(ownerDriveBytes(), id: "A", name: "Drive A")!
    }

    func testMonitorReadsFirstCall() {
        let reader = FakeSMARTReader()
        reader.disks = [goodDrive()]
        let monitor = SMARTMonitor(reader: reader)
        XCTAssertEqual(monitor.current(now: at(0), fast: false), [goodDrive()])
        XCTAssertEqual(reader.calls, 1)
    }

    func testMonitorFastCadence() {
        let reader = FakeSMARTReader()
        let monitor = SMARTMonitor(reader: reader)
        _ = monitor.current(now: at(0), fast: true)
        XCTAssertEqual(reader.calls, 1)
        _ = monitor.current(now: at(59), fast: true)
        XCTAssertEqual(reader.calls, 1)
        _ = monitor.current(now: at(60), fast: true)
        XCTAssertEqual(reader.calls, 2)
    }

    func testMonitorSlowCadence() {
        let reader = FakeSMARTReader()
        let monitor = SMARTMonitor(reader: reader)
        _ = monitor.current(now: at(0), fast: false)
        _ = monitor.current(now: at(599), fast: false)
        XCTAssertEqual(reader.calls, 1)
        _ = monitor.current(now: at(600), fast: false)
        XCTAssertEqual(reader.calls, 2)
    }

    func testMonitorKeepsLastGoodFor10Minutes() throws {
        for failure in [[SMARTDiskStatus(id: "A", deviceName: "Drive A", hasHealthData: false)], []] {
            let reader = FakeSMARTReader()
            reader.disks = [goodDrive()]
            let monitor = SMARTMonitor(reader: reader)
            XCTAssertEqual(monitor.current(now: at(0), fast: true), [goodDrive()])

            reader.disks = failure
            for t in stride(from: 60.0, through: 600.0, by: 60.0) {
                XCTAssertEqual(monitor.current(now: at(t), fast: true), [goodDrive()], "t=\(t)")
            }
            let expired = monitor.current(now: at(660), fast: true)
            XCTAssertEqual(expired.count, 1)
            let a = try XCTUnwrap(expired.first)
            XCTAssertEqual(a.id, "A")
            XCTAssertEqual(a.deviceName, "Drive A")
            XCTAssertFalse(a.hasHealthData)
            XCTAssertEqual(a.health, .unknown)
        }
    }

    func testMonitorExpiresLastGoodBetweenReads() throws {
        let reader = FakeSMARTReader()
        reader.disks = [goodDrive()]
        let monitor = SMARTMonitor(reader: reader)
        _ = monitor.current(now: at(0), fast: false)
        reader.disks = []
        XCTAssertEqual(monitor.current(now: at(600), fast: false), [goodDrive()])
        // No read is due at t=601 (slow cadence), but the last good value is now too old.
        let a = try XCTUnwrap(monitor.current(now: at(601), fast: false).first)
        XCTAssertEqual(reader.calls, 2)
        XCTAssertFalse(a.hasHealthData)
    }

    func testMonitorForgetsDriveAbsentFromNonEmptyRead() {
        let reader = FakeSMARTReader()
        let b = NVMeSMARTParser.parse(ownerDriveBytes(), id: "B", name: "Drive B")!
        reader.disks = [goodDrive(), b]
        let monitor = SMARTMonitor(reader: reader)
        XCTAssertEqual(monitor.current(now: at(0), fast: true).map(\.id), ["A", "B"])

        // A is unplugged: B still reads, A is absent from a non-empty result.
        reader.disks = [b]
        for t in stride(from: 60.0, through: 600.0, by: 60.0) {
            XCTAssertEqual(monitor.current(now: at(t), fast: true).map(\.id), ["B", "A"], "t=\(t)")
        }
        XCTAssertEqual(monitor.current(now: at(660), fast: true).map(\.id), ["B"])
        // It stays forgotten, and a replug lists it again.
        XCTAssertEqual(monitor.current(now: at(720), fast: true).map(\.id), ["B"])
        reader.disks = [goodDrive(), b]
        XCTAssertEqual(monitor.current(now: at(780), fast: true).map(\.id), ["A", "B"])
    }

    // MARK: - Hardware (opt-in)

    func testRealReaderFindsInternalDrive() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let disks = NVMeSMARTReader().readAll()
        for d in disks {
            print("SMART \(d.deviceName): health=\(d.health) temp=\(d.temperatureCelsius.map { "\($0)" } ?? "-") "
                + "used=\(d.lifeUsedPercent.map { "\($0)" } ?? "-") written=\(d.dataWrittenBytes.map { "\($0)" } ?? "-") "
                + "hours=\(d.powerOnHours.map { "\($0)" } ?? "-") unsafe=\(d.unsafeShutdowns.map { "\($0)" } ?? "-") "
                + "media=\(d.mediaErrors.map { "\($0)" } ?? "-") spare=\(d.availableSparePercent.map { "\($0)" } ?? "-")")
        }
        let withData = disks.filter(\.hasHealthData)
        XCTAssertFalse(withData.isEmpty)
        let temp = try XCTUnwrap(withData.first?.temperatureCelsius)
        XCTAssertTrue((10...90).contains(temp), "temperature \(temp)")
    }

    /// Each read must close its SMART user client, or the next read (and smartctl) fails.
    func testRealReaderReadsRepeatedly() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATOBAR_HW_TESTS"] == "1")
        let reader = NVMeSMARTReader()
        for attempt in 1...3 {
            let withData = reader.readAll().filter(\.hasHealthData)
            XCTAssertFalse(withData.isEmpty, "read \(attempt) returned no health data")
        }
    }
}
