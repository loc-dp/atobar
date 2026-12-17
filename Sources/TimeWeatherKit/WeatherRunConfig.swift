import Foundation
import SettingsKit

/// The slice of settings that decides how the weather service runs. Equatable, so a
/// pipeline can restart the service only when one of these values actually changes.
public struct WeatherRunConfig: Equatable, Sendable {
    public let enabled: Bool
    public let location: WeatherLocationConfig
    public let refreshMinutes: Int

    public init(settings: AppSettings) {
        let module = settings.modules.first { $0.id == .weather }
        self.enabled = module?.enabled ?? false
        self.refreshMinutes = module?.weatherRefreshMinutes ?? 15
        self.location = settings.weatherLocation
    }
}
