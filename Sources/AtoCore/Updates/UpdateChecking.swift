import Foundation

/// Reads the two optional Info.plist keys that switch release features on. Both are empty in the
/// shipped plist, and an empty or invalid value means the feature is hidden and sends no request.
public enum UpdateConfig {
    public static let repositoryKey = "AtoBarUpdateRepository"
    public static let supportURLKey = "AtoBarSupportURL"

    /// `owner/repo` when the value is that shape, else nil.
    public static func repository(from value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..",
                  part.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        }
        return text
    }

    /// The https URL for the "Support AtoBar" link, or nil (link hidden) when the value is empty,
    /// not a URL, not https, or has no host.
    public static func supportURL(from value: Any?) -> URL? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    public static func latestReleaseURL(repository: String) -> URL? {
        URL(string: "https://api.github.com/repos/\(repository)/releases/latest")
    }
}

/// What the latest GitHub release means for the running version.
public enum UpdateOutcome: Equatable, Sendable {
    case upToDate(latest: String)
    case available(version: String, releaseURL: URL)
}

public enum UpdateError: Error, Equatable, Sendable {
    case notConfigured
    case network
    case noReleases
    case rateLimited
    case http(Int)
    case badResponse
    case unreadableVersion(String)
}

/// The fields of GitHub's "latest release" response that the check needs.
public struct ReleaseInfo: Decodable, Equatable, Sendable {
    public let tagName: String
    public let htmlURL: URL

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
    }

    public init(tagName: String, htmlURL: URL) {
        self.tagName = tagName
        self.htmlURL = htmlURL
    }
}

public enum UpdateChecker {
    public static let timeout: TimeInterval = 15

    public static func request(repository: String) -> URLRequest? {
        guard let url = UpdateConfig.latestReleaseURL(repository: repository) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return request
    }

    /// True when `url` is an https page on github.com under `/<owner>/<repo>/`, so the browser only
    /// ever opens a page of the configured repository.
    public static func isReleasePage(_ url: URL, repository: String) -> Bool {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com" else { return false }
        return url.path.lowercased().hasPrefix("/" + repository.lowercased() + "/")
    }

    /// Compares a release response with the running version. `html_url` must be a github.com page of `repository`.
    public static func evaluate(data: Data, current: String, repository: String) throws -> UpdateOutcome {
        guard let installed = AppVersion(current) else { throw UpdateError.unreadableVersion(current) }
        guard let release = try? JSONDecoder().decode(ReleaseInfo.self, from: data),
              isReleasePage(release.htmlURL, repository: repository) else { throw UpdateError.badResponse }
        guard let latest = AppVersion(release.tagName) else { throw UpdateError.unreadableVersion(release.tagName) }
        guard latest > installed else { return .upToDate(latest: latest.description) }
        return .available(version: latest.description, releaseURL: release.htmlURL)
    }

    /// Maps an HTTP status to the error it means, nil for 200.
    public static func error(forStatus status: Int, rateLimitRemaining: String? = nil) -> UpdateError? {
        switch status {
        case 200: return nil
        case 404: return .noReleases
        case 403 where rateLimitRemaining == "0": return .rateLimited
        case 429: return .rateLimited
        default: return .http(status)
        }
    }

    /// One request, no download or install. `load` is the transport (an ephemeral URLSession by default).
    public static func check(
        repository: String?,
        current: String,
        load: (URLRequest) async throws -> (Data, URLResponse) = UpdateChecker.liveTransport
    ) async throws -> UpdateOutcome {
        guard let repository = UpdateConfig.repository(from: repository),
              let request = request(repository: repository) else { throw UpdateError.notConfigured }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await load(request)
        } catch {
            throw UpdateError.network
        }
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badResponse }
        let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
        if let failure = error(forStatus: http.statusCode, rateLimitRemaining: remaining) { throw failure }
        return try evaluate(data: data, current: current, repository: repository)
    }

    /// An ephemeral session, so nothing is cached or stored.
    public static func liveTransport(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }
}

/// Weekly schedule for the optional automatic check.
public enum UpdateSchedule {
    public static let interval: TimeInterval = 7 * 24 * 3600

    /// True when never checked, a week has passed, or the stored date is in the future (clock change).
    public static func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        return lastCheck > now || now.timeIntervalSince(lastCheck) >= interval
    }

    /// When the next automatic check should run; `now` when already due.
    public static func nextCheck(lastCheck: Date?, now: Date) -> Date {
        guard let lastCheck, !isDue(lastCheck: lastCheck, now: now) else { return now }
        return lastCheck.addingTimeInterval(interval)
    }
}
