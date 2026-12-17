import XCTest
@testable import TimeWeatherKit

final class GeocodingTests: XCTestCase {
    func testURLEncodesQueryAndLanguage() throws {
        let url = try XCTUnwrap(GeocodingService.url(query: "Hồ Chí Minh", language: "vi"))
        XCTAssertEqual(url.host, "geocoding-api.open-meteo.com")
        XCTAssertEqual(url.path, "/v1/search")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "name" }?.value, "Hồ Chí Minh")
        XCTAssertEqual(items.first { $0.name == "count" }?.value, "8")
        XCTAssertEqual(items.first { $0.name == "language" }?.value, "vi")
        XCTAssertEqual(items.first { $0.name == "format" }?.value, "json")
    }

    func testParseResults() throws {
        let json = #"{"results":[{"id":1566083,"name":"Ho Chi Minh City","latitude":10.82302,"longitude":106.62965,"country":"Vietnam","admin1":"Ho Chi Minh","timezone":"Asia/Ho_Chi_Minh"}]}"#
        let r = try GeocodingService.parse(Data(json.utf8))
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].timezone, "Asia/Ho_Chi_Minh")
        XCTAssertEqual(r[0].latitude, 10.82302, accuracy: 1e-6)
        XCTAssertEqual(r[0].admin1, "Ho Chi Minh")
        XCTAssertEqual(r[0].country, "Vietnam")
    }

    func testParseMissingResultsIsEmpty() throws {
        XCTAssertEqual(try GeocodingService.parse(Data(#"{"generationtime_ms":0.3}"#.utf8)), [])
    }

    func testParseDropsEntryWithoutCoordinates() throws {
        let json = #"{"results":[{"id":1,"name":"Good","latitude":1.5,"longitude":2.5},{"id":2,"name":"Bad","longitude":2.5}]}"#
        let r = try GeocodingService.parse(Data(json.utf8))
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].name, "Good")
        XCTAssertNil(r[0].timezone)
    }

    func testParseGarbageThrows() {
        XCTAssertThrowsError(try GeocodingService.parse(Data("<html>".utf8)))
    }

    func testEmptyQueryHasNoURL() {
        XCTAssertNil(GeocodingService.url(query: "   ", language: "en"))
    }
}
