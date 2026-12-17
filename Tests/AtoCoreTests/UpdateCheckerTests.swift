import XCTest
@testable import SettingsKit
@testable import AtoCore

final class UpdateCheckerTests: XCTestCase {
    private func v(_ s: String) throws -> AppVersion { try XCTUnwrap(AppVersion(s), s) }

    // MARK: - Versions

    func testLeadingVAndMissingPartsCompareEqual() throws {
        XCTAssertEqual(try v("2.0"), try v("2.0.0"))
        XCTAssertEqual(try v("v2.0.0"), try v("2.0.0"))
        XCTAssertEqual(try v("V2"), try v("2.0.0"))
    }

    func testNumericComparison() throws {
        XCTAssertGreaterThan(try v("v2.1.0"), try v("2.0.9"))
        XCTAssertGreaterThan(try v("2.10.0"), try v("2.9.0"))
        XCTAssertLessThan(try v("1.9.9"), try v("2.0.0"))
        XCTAssertGreaterThan(try v("2.0.0.1"), try v("2.0.0"))
    }

    func testPreReleaseIsOlderThanRelease() throws {
        XCTAssertLessThan(try v("2.1.0-beta.1"), try v("2.1.0"))
        XCTAssertGreaterThan(try v("2.1.0-beta.1"), try v("2.0.9"))
        XCTAssertLessThan(try v("2.1.0-beta.1"), try v("2.1.0-beta.2"))
        XCTAssertLessThan(try v("2.1.0-beta.2"), try v("2.1.0-beta.10"))
        XCTAssertLessThan(try v("2.1.0-alpha"), try v("2.1.0-beta"))
        XCTAssertLessThan(try v("2.1.0-beta"), try v("2.1.0-beta.1"))
        XCTAssertEqual(try v("2.1.0+build5"), try v("2.1.0"))
    }

    func testUnparseableVersions() {
        for text in ["", "latest", "v", "2.x", "2..1", "2.1.0-", "-1", "1.2.٣"] {
            XCTAssertNil(AppVersion(text), text)
        }
    }

    // MARK: - JSON and outcomes

    private func releaseJSON(tag: String, url: String = "https://github.com/ato/atobar/releases/tag/v2.1.0") -> Data {
        Data("""
        {"id": 1, "tag_name": "\(tag)", "name": "AtoBar", "draft": false, "prerelease": false,
         "html_url": "\(url)", "assets": [{"name": "AtoBar.zip"}]}
        """.utf8)
    }

    func testDecodesReleaseResponse() throws {
        let info = try JSONDecoder().decode(ReleaseInfo.self, from: releaseJSON(tag: "v2.1.0"))
        XCTAssertEqual(info.tagName, "v2.1.0")
        XCTAssertEqual(info.htmlURL.absoluteString, "https://github.com/ato/atobar/releases/tag/v2.1.0")
    }

    func testNewerReleaseIsAvailable() throws {
        let outcome = try UpdateChecker.evaluate(data: releaseJSON(tag: "v2.1.0"), current: "2.0.0", repository: "ato/atobar")
        XCTAssertEqual(outcome, .available(version: "2.1.0", releaseURL: try XCTUnwrap(URL(string: "https://github.com/ato/atobar/releases/tag/v2.1.0"))))
    }

    func testSameOrOlderReleaseIsUpToDate() throws {
        XCTAssertEqual(try UpdateChecker.evaluate(data: releaseJSON(tag: "2.0"), current: "2.0.0", repository: "ato/atobar"), .upToDate(latest: "2.0"))
        XCTAssertEqual(try UpdateChecker.evaluate(data: releaseJSON(tag: "v1.9.0"), current: "2.0.0", repository: "ato/atobar"), .upToDate(latest: "1.9.0"))
        XCTAssertEqual(try UpdateChecker.evaluate(data: releaseJSON(tag: "v2.1.0-beta.1"), current: "2.1.0", repository: "ato/atobar"), .upToDate(latest: "2.1.0-beta.1"))
    }

    func testBadResponsesThrow() {
        XCTAssertThrowsError(try UpdateChecker.evaluate(data: Data("{}".utf8), current: "2.0.0", repository: "ato/atobar")) {
            XCTAssertEqual($0 as? UpdateError, .badResponse)
        }
        XCTAssertThrowsError(try UpdateChecker.evaluate(data: releaseJSON(tag: "nightly"), current: "2.0.0", repository: "ato/atobar")) {
            XCTAssertEqual($0 as? UpdateError, .unreadableVersion("nightly"))
        }
        // The release page opens in the browser, so only https is accepted.
        XCTAssertThrowsError(try UpdateChecker.evaluate(data: releaseJSON(tag: "v3.0.0", url: "file:///etc/passwd"), current: "2.0.0", repository: "ato/atobar")) {
            XCTAssertEqual($0 as? UpdateError, .badResponse)
        }
    }

    func testReleasePageMustBelongToConfiguredRepository() throws {
        let bad = [
            "https://evil.example/x",
            "https://github.com.evil.example/ato/atobar/releases/tag/v3.0.0",
            "https://notgithub.com/ato/atobar/releases/tag/v3.0.0",
            "https://github.com/other/repo/releases/tag/v3.0.0",
            "https://github.com/ato/atobar-fork/releases/tag/v3.0.0",
            "https://github.com/ato/atobar",
            "http://github.com/ato/atobar/releases/tag/v3.0.0"
        ]
        for url in bad {
            XCTAssertThrowsError(try UpdateChecker.evaluate(data: releaseJSON(tag: "v3.0.0", url: url), current: "2.0.0", repository: "ato/atobar"), url) {
                XCTAssertEqual($0 as? UpdateError, .badResponse, url)
            }
        }
        // Host and owner/repo compare without regard to case.
        let ok = try UpdateChecker.evaluate(data: releaseJSON(tag: "v3.0.0", url: "https://GitHub.com/Ato/AtoBar/releases/tag/v3.0.0"), current: "2.0.0", repository: "ato/atobar")
        guard case .available = ok else { return XCTFail("expected update") }
    }

    func testStatusMapping() {
        XCTAssertNil(UpdateChecker.error(forStatus: 200))
        XCTAssertEqual(UpdateChecker.error(forStatus: 404), .noReleases)
        XCTAssertEqual(UpdateChecker.error(forStatus: 403, rateLimitRemaining: "0"), .rateLimited)
        XCTAssertEqual(UpdateChecker.error(forStatus: 403, rateLimitRemaining: "12"), .http(403))
        XCTAssertEqual(UpdateChecker.error(forStatus: 500), .http(500))
    }

    // MARK: - Request and transport

    func testRequestShape() throws {
        let request = try XCTUnwrap(UpdateChecker.request(repository: "ato/atobar"))
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/ato/atobar/releases/latest")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(request.timeoutInterval, 15)
    }

    private func response(_ status: Int, for url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func testCheckUsesInjectedTransport() async throws {
        var seen: URLRequest?
        let outcome = try await UpdateChecker.check(repository: "ato/atobar", current: "2.0.0") { request in
            seen = request
            return (self.releaseJSON(tag: "v2.0.1"), self.response(200, for: request.url!))
        }
        XCTAssertEqual(seen?.url?.host, "api.github.com")
        guard case .available(let version, _) = outcome else { return XCTFail("expected update") }
        XCTAssertEqual(version, "2.0.1")
    }

    func testCheckMapsFailures() async {
        do {
            _ = try await UpdateChecker.check(repository: "ato/atobar", current: "2.0.0") { _ in throw URLError(.notConnectedToInternet) }
            XCTFail("expected error")
        } catch { XCTAssertEqual(error as? UpdateError, .network) }
        do {
            _ = try await UpdateChecker.check(repository: "ato/atobar", current: "2.0.0") { request in (Data(), self.response(404, for: request.url!)) }
            XCTFail("expected error")
        } catch { XCTAssertEqual(error as? UpdateError, .noReleases) }
    }

    func testNoRepositoryMakesNoRequest() async {
        for repo in [nil, "", "   ", "not-a-repo", "a/b/c", "../x", "a b/c"] as [String?] {
            var requested = false
            do {
                _ = try await UpdateChecker.check(repository: repo, current: "2.0.0") { request in
                    requested = true
                    return (Data(), self.response(200, for: request.url!))
                }
                XCTFail("expected notConfigured for \(String(describing: repo))")
            } catch { XCTAssertEqual(error as? UpdateError, .notConfigured) }
            XCTAssertFalse(requested)
        }
    }

    // MARK: - Hidden until configured

    func testRepositoryParsing() {
        XCTAssertEqual(UpdateConfig.repository(from: "ato-lab/AtoBar"), "ato-lab/AtoBar")
        XCTAssertEqual(UpdateConfig.repository(from: " ato/atobar.app "), "ato/atobar.app")
        XCTAssertNil(UpdateConfig.repository(from: ""))
        XCTAssertNil(UpdateConfig.repository(from: nil))
        XCTAssertNil(UpdateConfig.repository(from: 5))
    }

    func testSupportLinkVisibility() {
        XCTAssertNil(UpdateConfig.supportURL(from: ""))
        XCTAssertNil(UpdateConfig.supportURL(from: "  "))
        XCTAssertNil(UpdateConfig.supportURL(from: nil))
        XCTAssertNil(UpdateConfig.supportURL(from: "http://example.com/support"))
        XCTAssertNil(UpdateConfig.supportURL(from: "javascript:alert(1)"))
        XCTAssertNil(UpdateConfig.supportURL(from: "https://"))
        XCTAssertNil(UpdateConfig.supportURL(from: "example.com"))
        XCTAssertEqual(UpdateConfig.supportURL(from: "https://github.com/sponsors/ato")?.absoluteString, "https://github.com/sponsors/ato")
    }

    /// The public build checks its own GitHub repository for updates, and its support link is the Ko-fi page.
    func testShippedInfoPlistPointsUpdatesAtPublicRepositoryAndShowsTheSupportLink() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Bundle/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertNotNil(plist[UpdateConfig.repositoryKey])
        XCTAssertNotNil(plist[UpdateConfig.supportURLKey])
        XCTAssertEqual(UpdateConfig.repository(from: plist[UpdateConfig.repositoryKey]), "loc-dp/atobar")
        XCTAssertEqual(UpdateConfig.supportURL(from: plist[UpdateConfig.supportURLKey])?.absoluteString, "https://ko-fi.com/locdp")
    }

    // MARK: - Weekly schedule

    func testWeeklyScheduleIsDue() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: nil, now: now))
        XCTAssertFalse(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-6 * day), now: now))
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-7 * day), now: now))
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(day), now: now), "a clock set back must not block checks")
        XCTAssertEqual(UpdateSchedule.nextCheck(lastCheck: now.addingTimeInterval(-2 * day), now: now), now.addingTimeInterval(5 * day))
        XCTAssertEqual(UpdateSchedule.nextCheck(lastCheck: nil, now: now), now)
    }

    // MARK: - Settings

    func testSettingsDefaultsAndRoundTrip() throws {
        let fresh = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"hasCompletedSetup": true}"#.utf8))
        XCTAssertFalse(fresh.checkUpdatesWeekly)
        XCTAssertNil(fresh.lastUpdateCheck)

        var settings = AppSettings()
        settings.checkUpdatesWeekly = true
        settings.lastUpdateCheck = Date(timeIntervalSince1970: 1_800_000_000)
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(back.checkUpdatesWeekly)
        XCTAssertEqual(back.lastUpdateCheck, settings.lastUpdateCheck)

        let bad = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"checkUpdatesWeekly": "yes", "lastUpdateCheck": "x"}"#.utf8))
        XCTAssertFalse(bad.checkUpdatesWeekly)
        XCTAssertNil(bad.lastUpdateCheck)
    }
}
