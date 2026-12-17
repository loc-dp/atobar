import Foundation

/// One match from the Open-Meteo geocoding search.
public struct GeocodingResult: Identifiable, Equatable, Sendable {
    public let id: Int
    public let name: String
    public let admin1: String?
    public let country: String?
    public let latitude: Double
    public let longitude: Double
    public let timezone: String?

    public init(id: Int, name: String, admin1: String?, country: String?, latitude: Double, longitude: Double, timezone: String?) {
        self.id = id
        self.name = name
        self.admin1 = admin1
        self.country = country
        self.latitude = latitude
        self.longitude = longitude
        self.timezone = timezone
    }
}

/// City search against https://open-meteo.com/en/docs/geocoding-api (no key needed).
public enum GeocodingService {
    public struct BadResponse: Error {}

    public static func url(query: String, language: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "geocoding-api.open-meteo.com"
        components.path = "/v1/search"
        components.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "count", value: "8"),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "format", value: "json")
        ]
        return components.url
    }

    /// Entries are read one by one, so a bad entry is dropped and the rest of the list stays.
    public static func parse(_ data: Data) throws -> [GeocodingResult] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw BadResponse() }
        guard let entries = root["results"] as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let id = (entry["id"] as? NSNumber)?.intValue,
                  let name = entry["name"] as? String, !name.isEmpty,
                  let latitude = (entry["latitude"] as? NSNumber)?.doubleValue,
                  let longitude = (entry["longitude"] as? NSNumber)?.doubleValue,
                  (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
            return GeocodingResult(
                id: id, name: name,
                admin1: entry["admin1"] as? String, country: entry["country"] as? String,
                latitude: latitude, longitude: longitude,
                timezone: entry["timezone"] as? String
            )
        }
    }

    public static func search(_ query: String, language: String, session: URLSession = .shared) async throws -> [GeocodingResult] {
        guard let url = url(query: query, language: language) else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BadResponse() }
        return try parse(data)
    }
}
