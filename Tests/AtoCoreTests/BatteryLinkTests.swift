@testable import RulesKit
import SettingsKit
import XCTest

final class BatteryLinkTests: XCTestCase {
    private func request(_ text: String) -> BatteryRequest? {
        BatteryLink.request(for: URL(string: text)!)
    }

    func testLimitInsideTheRange() {
        XCTAssertEqual(request("atobar://limit/80"), .setLimit(80))
        XCTAssertEqual(request("atobar://limit/20"), .setLimit(20))
        XCTAssertEqual(request("atobar://limit/100"), .setLimit(100))
    }

    func testLimitOutsideTheRangeOrNotANumberIsRefused() {
        for text in ["limit/19", "limit/101", "limit/500", "limit/abc", "limit", "limit/", "limit/-80", "limit/+80",
                     "limit/080", "limit/8.0", "limit/80%25", "limit/%38%30", "limit/80/90", "limit/0", "limit/99999999999999999999"] {
            XCTAssertNil(request("atobar://" + text), text)
        }
    }

    func testStartAndStopCommands() {
        XCTAssertEqual(request("atobar://topup"), .topUp)
        XCTAssertEqual(request("atobar://topup/stop"), .stopTopUp)
        XCTAssertEqual(request("atobar://discharge"), .discharge)
        XCTAssertEqual(request("atobar://discharge/stop"), .stopDischarge)
        XCTAssertEqual(request("atobar://calibrate"), .calibrate)
        XCTAssertEqual(request("atobar://calibrate/stop"), .stopCalibration)
    }

    func testSailing() {
        XCTAssertEqual(request("atobar://sailing/on"), .sailing(true))
        XCTAssertEqual(request("atobar://sailing/off"), .sailing(false))
        XCTAssertNil(request("atobar://sailing"))
        XCTAssertNil(request("atobar://sailing/maybe"))
    }

    func testMagSafeModes() {
        XCTAssertEqual(request("atobar://magsafe/system"), .light(.system))
        XCTAssertEqual(request("atobar://magsafe/off"), .light(.off))
        XCTAssertEqual(request("atobar://magsafe/green"), .light(.green))
        XCTAssertEqual(request("atobar://magsafe/amber"), .light(.amber))
        XCTAssertEqual(request("atobar://magsafe/automatic"), .light(.automatic))
        XCTAssertNil(request("atobar://magsafe/blue"))
        XCTAssertNil(request("atobar://magsafe"))
    }

    func testAnythingElseIsRefused() {
        for text in ["atobar://topup/now", "atobar://topup/stop/now", "atobar://unknown", "atobar://unknown/80", "atobar://",
                     "atobar:topup", "atobar:///topup", "atobar://topup//stop", "atobar://calibrate/start",
                     "atobar://topup?x=1", "atobar://topup#x", "atobar://user@topup", "atobar://topup:80",
                     "https://topup", "https://limit/80", "other://topup", "file:///topup"] {
            XCTAssertNil(request(text), text)
        }
        XCTAssertNil(BatteryLink.request(for: URL(fileURLWithPath: "/tmp/limit/80")))
        XCTAssertNil(BatteryLink.request(for: URL(fileURLWithPath: "/tmp/Profile.atobar")))
    }

    func testAHostThatIsEncodedOrNotPlainASCIIAsTypedIsRefused() throws {
        for text in ["atobar://%6Cimit/80", "atobar://%74opup", "atobar://l%69mit/80", "atobar://top-up", "atobar://limit./80"] {
            XCTAssertNil(request(text), text)
        }
        // `URL(string:)` folds a fullwidth letter to its ASCII form before this code sees it, so these URLs are
        // made from the typed bytes, as a URL handed over by the system can be.
        for text in ["atobar://\u{FF4C}imit/80", "atobar://\u{FF54}opup", "atobar://topup\u{200B}", "atobar://l\u{0131}mit/80"] {
            let bytes = Array(text.utf8)
            let made = try XCTUnwrap(CFURLCreateWithBytes(nil, bytes, bytes.count, CFStringBuiltInEncodings.UTF8.rawValue, nil))
            XCTAssertNil(BatteryLink.request(for: made as URL), text)
        }
    }

    func testHostIsCaseInsensitiveButPathValuesAreLowercaseOnly() {
        XCTAssertEqual(request("atobar://LIMIT/80"), .setLimit(80))
        XCTAssertEqual(request("atobar://TopUp"), .topUp)
        XCTAssertEqual(request("ATOBAR://topup"), .topUp)
        XCTAssertEqual(request("atobar://MagSafe/green"), .light(.green))
        XCTAssertNil(request("atobar://topup/STOP"))
        XCTAssertNil(request("atobar://topup/Stop"))
        XCTAssertNil(request("atobar://sailing/ON"))
        XCTAssertNil(request("atobar://magsafe/Green"))
    }

    func testTrailingSlashIsAccepted() {
        XCTAssertEqual(request("atobar://limit/80/"), .setLimit(80))
        XCTAssertEqual(request("atobar://topup/"), .topUp)
        XCTAssertEqual(request("atobar://topup/stop/"), .stopTopUp)
        XCTAssertEqual(request("atobar://magsafe/green/"), .light(.green))
    }

    func testOnlyDischargingAndCalibratingAskFirst() {
        XCTAssertTrue(BatteryLink.needsConfirmation(.discharge))
        XCTAssertTrue(BatteryLink.needsConfirmation(.calibrate))
        for other: BatteryRequest in [.setLimit(80), .topUp, .stopTopUp, .stopDischarge, .stopCalibration,
                                      .sailing(true), .sailing(false), .light(.green)] {
            XCTAssertFalse(BatteryLink.needsConfirmation(other), "\(other)")
        }
    }

    // MARK: - Admission

    func testLinksAreIgnoredWhileControlLinksAreOffWhateverElseIsTrue() {
        for availability in [.checking, .unsupported, .off, .on] as [BatteryControlState.Availability] {
            for enabled in [false, true] {
                XCTAssertEqual(
                    BatteryLink.admission(controlLinks: false, availability: availability, controlEnabled: enabled),
                    .ignore, "\(availability) \(enabled)"
                )
            }
        }
    }

    func testALinkWaitsForTheFirstCheckOfTheBattery() {
        XCTAssertEqual(BatteryLink.admission(controlLinks: true, availability: .checking, controlEnabled: true), .wait)
        XCTAssertEqual(BatteryLink.admission(controlLinks: true, availability: .checking, controlEnabled: false), .wait)
    }

    func testALinkWhileControlIsNotOnSaysSoAndChangesNothing() {
        XCTAssertEqual(BatteryLink.admission(controlLinks: true, availability: .off, controlEnabled: false), .controlOff)
        // Control on in the controller but switched off in settings a moment ago.
        XCTAssertEqual(BatteryLink.admission(controlLinks: true, availability: .on, controlEnabled: false), .controlOff)
    }

    func testALinkOnAMacWithoutBatteryControlIsLeftAlone() {
        XCTAssertEqual(BatteryLink.admission(controlLinks: true, availability: .unsupported, controlEnabled: true), .ignore)
    }

    func testALinkRunsOnlyWhenControlLinksAndControlAreOn() {
        XCTAssertEqual(BatteryLink.admission(controlLinks: true, availability: .on, controlEnabled: true), .run)
    }
}
