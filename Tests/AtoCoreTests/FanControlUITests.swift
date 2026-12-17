import XCTest
@testable import SettingsKit
@testable import AtoCore

final class FanControlUITests: XCTestCase {
    // MARK: - FanCurvePoint identity

    func testFanCurvePointEncodesNoIDKey() throws {
        let data = try JSONEncoder().encode(FanCurvePoint(temperatureCelsius: 60, rpmPercent: 40))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["temperatureCelsius", "rpmPercent"])
    }

    func testFanCurvePointDecodesOldJSONAndIgnoresAnyID() throws {
        let old = Data(#"{"temperatureCelsius":55,"rpmPercent":30}"#.utf8)
        let decoded = try JSONDecoder().decode(FanCurvePoint.self, from: old)
        XCTAssertEqual(decoded, FanCurvePoint(temperatureCelsius: 55, rpmPercent: 30))

        let withID = Data(#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","temperatureCelsius":55,"rpmPercent":30}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(FanCurvePoint.self, from: withID), decoded)
    }

    func testFanCurvePointRoundTripKeepsValuesAndIDsStayDistinct() throws {
        let points = [
            FanCurvePoint(temperatureCelsius: 40, rpmPercent: 20),
            FanCurvePoint(temperatureCelsius: 40, rpmPercent: 20)
        ]
        XCTAssertEqual(points[0], points[1])
        XCTAssertNotEqual(points[0].id, points[1].id)

        let roundTripped = try JSONDecoder().decode([FanCurvePoint].self, from: JSONEncoder().encode(points))
        XCTAssertEqual(roundTripped, points)
        XCTAssertNotEqual(roundTripped[0].id, roundTripped[1].id)
    }

    // MARK: - Per-fan clamp

    private let left = FanReading(id: 0, label: "Left", currentRPM: 2000, minRPM: 1200, maxRPM: 6000)
    private let right = FanReading(id: 1, label: "Right", currentRPM: 2200, minRPM: 1400, maxRPM: 6500)

    func testClampedTargetRPMStaysWithinEachFansOwnLimits() {
        XCTAssertEqual(left.clampedTargetRPM(6400), 6000)
        XCTAssertEqual(right.clampedTargetRPM(6400), 6400)
        XCTAssertEqual(left.clampedTargetRPM(1300), 1300)
        XCTAssertEqual(right.clampedTargetRPM(1300), 1400)
        XCTAssertEqual(left.clampedTargetRPM(3000), 3000)
    }

    func testClampedTargetRPMMatchesSliderRangeForDegenerateFan() {
        let stuck = FanReading(id: 2, label: "Stuck", currentRPM: 0, minRPM: 1000, maxRPM: 1000)
        XCTAssertEqual(stuck.manualTargetRange, 1000...1100)
        XCTAssertEqual(stuck.clampedTargetRPM(5000), 1100)
        XCTAssertEqual(stuck.clampedTargetRPM(0), 1000)
    }
}
