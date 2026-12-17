import Foundation
import SettingsKit

/// Whether the app may read the device location (a CoreLocation-free mirror, so it can be tested).
public enum WeatherLocationAccess: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
}

/// What the weather views show while "Use current location" is on.
public enum WeatherLocationStatus: Equatable, Sendable {
    /// Weather for a known place is available (or a city from Settings is in use).
    case ready
    /// Waiting for the first location fix.
    case finding
    /// Location access is off (or no fix could be had at all).
    case off
}

/// A device location fix. `age` is how old it is when the decision is made.
public struct WeatherDeviceFix: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var age: TimeInterval

    public init(latitude: Double, longitude: Double, age: TimeInterval = 0) {
        self.latitude = latitude
        self.longitude = longitude
        self.age = age
    }
}

public enum WeatherLocationDecision: Equatable, Sendable {
    case fetch(latitude: Double, longitude: Double, name: String)
    case waiting
    case locationOff
}

/// Decides which place the weather is for. With "Use current location" on, the Settings city and
/// coordinates are never used: San Francisco is only the default of those fields.
public enum WeatherLocationResolver {
    /// A fix older than this is not used (a cached location from long ago is not "where I am").
    public static let maxFixAge: TimeInterval = 3600

    public static func isUsable(fixAge: TimeInterval) -> Bool {
        fixAge < maxFixAge
    }

    public static func resolve(
        config: WeatherLocationConfig,
        fix: WeatherDeviceFix?,
        placeName: String?,
        access: WeatherLocationAccess,
        allowStaleFix: Bool = false
    ) -> WeatherLocationDecision {
        guard config.useCurrentLocation else {
            return .fetch(latitude: config.latitude, longitude: config.longitude, name: config.cityName)
        }
        // Revoked permission wins over any fix kept from before.
        if access == .denied { return .locationOff }
        // An old fix is used only when asked to: after a fresh request failed, as a fallback.
        if let fix, allowStaleFix || isUsable(fixAge: fix.age) {
            let name = placeName.flatMap { $0.isEmpty ? nil : $0 } ?? L("Current location")
            return .fetch(latitude: fix.latitude, longitude: fix.longitude, name: name)
        }
        return .waiting
    }

    /// The name shown for a geocoded place: city, else region, else country.
    public static func placeName(locality: String?, administrativeArea: String?, country: String?) -> String? {
        for candidate in [locality, administrativeArea, country] {
            if let candidate, !candidate.isEmpty { return candidate }
        }
        return nil
    }
}
