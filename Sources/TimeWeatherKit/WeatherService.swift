import Combine
import Foundation
import SettingsKit
#if os(macOS)
import CoreLocation
#endif

public struct HourlyForecast: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let timeLabel: String
    public let temperatureCelsius: Double
    public let weatherCode: Int
    public let precipChancePercent: Int

    public init(id: String, timeLabel: String, temperatureCelsius: Double, weatherCode: Int, precipChancePercent: Int) {
        self.id = id
        self.timeLabel = timeLabel
        self.temperatureCelsius = temperatureCelsius
        self.weatherCode = weatherCode
        self.precipChancePercent = precipChancePercent
    }
}

public struct DailyForecast: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let dayLabel: String
    public let highCelsius: Double
    public let lowCelsius: Double
    public let weatherCode: Int
    public let precipChancePercent: Int

    public init(id: String, dayLabel: String, highCelsius: Double, lowCelsius: Double, weatherCode: Int, precipChancePercent: Int) {
        self.id = id
        self.dayLabel = dayLabel
        self.highCelsius = highCelsius
        self.lowCelsius = lowCelsius
        self.weatherCode = weatherCode
        self.precipChancePercent = precipChancePercent
    }
}

extension DailyForecast {
    /// The day as `locale` writes a day and month: "10/12" in Vietnamese, "12/10" in US English.
    /// `id` is the forecast's local date ("yyyy-MM-dd"); `dayLabel` stands in when it does not parse.
    public func localizedDayLabel(locale: Locale = .current) -> String {
        let parts = id.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let utc = TimeZone(identifier: "UTC") else { return dayLabel }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
        else { return dayLabel }
        return DateFormatCache.string(from: date, template: "dM", timeZone: utc, locale: locale)
    }
}

public struct WeatherSnapshot: Codable, Equatable, Sendable {
    public var locationName: String = "Unknown"
    public var temperatureCelsius: Double = 0
    public var feelsLikeCelsius: Double = 0
    public var highCelsius: Double = 0
    public var lowCelsius: Double = 0
    public var humidityPercent: Double = 0
    public var dewPointCelsius: Double = 0
    public var windSpeedKmh: Double = 0
    public var pressureHpa: Double = 1013
    public var visibilityKm: Double = 10
    public var precipChancePercent: Int = 0
    public var weatherCode: Int = 0
    public var conditionText: String = "Clear"
    public var symbolName: String = "sun.max.fill"
    public var hourly: [HourlyForecast] = []
    public var daily: [DailyForecast] = []
    public var updatedAt: Date? = nil

    public init() {}
}

/// One weather refresh at a time. A request made while one is in flight is kept (the latest
/// wins) and run once when the in-flight one finishes, so a location change is never dropped.
struct WeatherRefreshQueue<Value> {
    private(set) var isRunning = false
    private var pending: Value?

    /// The value to run now, or nil when a run is in flight (the value then runs afterwards).
    mutating func request(_ value: Value) -> Value? {
        if isRunning {
            pending = value
            return nil
        }
        isRunning = true
        return value
    }

    /// Call when a run finishes: the value to run next, or nil when nothing waits (now idle).
    mutating func finish() -> Value? {
        if let next = pending {
            pending = nil
            return next
        }
        isRunning = false
        return nil
    }
}

@MainActor
public final class WeatherService: NSObject, ObservableObject {
    @Published public private(set) var current: WeatherSnapshot = WeatherSnapshot()
    @Published public private(set) var isRefreshing: Bool = false
    /// What the views show when there is no weather yet: a search for the location, or "location off".
    @Published public private(set) var locationStatus: WeatherLocationStatus = .ready

    private var timer: Timer?
    private var isRunning = false
    private var lastLocation: WeatherLocationConfig = WeatherLocationConfig()
    private var refreshQueue = WeatherRefreshQueue<WeatherLocationConfig>()
    /// True when `current` was fetched for the device location, so it may be kept while waiting.
    private var snapshotIsForCurrentLocation = false

    #if os(macOS)
    private let locationManager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var access: WeatherLocationAccess = .notDetermined
    private var detectedLocation: CLLocation?
    private var placeName: String?
    private var geocodedLocation: CLLocation?
    /// A location error other than "unknown" with no fix to fall back on.
    private var locationFailedWithoutFix = false
    private var locationRetry: Task<Void, Never>?
    private var retryAttempts = 0
    /// A fresh location request failed, so a fix older than an hour may stand in for it.
    private var staleFixAllowed = false
    #endif

    public override init() {
        super.init()
        #if os(macOS)
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
        #endif
    }

    /// Preview and marketing renders only.
    /// Shows fixed weather instead of a fetched one. It starts no fetch, timer or location request.
    public func loadDemo(current: WeatherSnapshot, status: WeatherLocationStatus) {
        self.current = current
        locationStatus = status
    }

    public func start(location: WeatherLocationConfig, refreshMinutes: Int) {
        self.lastLocation = location
        isRunning = true
        #if os(macOS)
        if location.useCurrentLocation {
            staleFixAllowed = false
            retryAttempts = 0
            beginLocating()
        } else {
            forgetDeviceLocation()
        }
        #endif
        timer?.invalidate()
        let interval = TimeInterval(max(5, refreshMinutes) * 60)
        let newTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshNow(location: self.lastLocation)
            }
        }
        newTimer.tolerance = 60
        timer = newTimer
        Task {
            await refresh(location: location)
        }
    }

    /// Stops the refresh timer (and any location lookup). `start` resumes it.
    public func stop() {
        timer?.invalidate()
        timer = nil
        isRunning = false
        #if os(macOS)
        locationRetry?.cancel()
        locationRetry = nil
        locationManager.stopUpdatingLocation()
        #endif
    }

    /// A refresh the user or the timer asked for. With the device location on, a fresh fix is
    /// requested first and the fetch follows when it lands (or fails, reusing the last fix).
    public func refreshNow(location: WeatherLocationConfig) async {
        #if os(macOS)
        if location.useCurrentLocation {
            updateAccess()
            if access == .authorized {
                locationManager.requestLocation()
                return
            }
        }
        #endif
        await refresh(location: location)
    }

    /// Fetches the weather for `location`. A call made while a fetch is in flight is not dropped:
    /// the latest such location is fetched once more when the in-flight fetch finishes.
    public func refresh(location: WeatherLocationConfig) async {
        guard var next = refreshQueue.request(location) else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        while true {
            await fetch(location: next)
            guard let pending = refreshQueue.finish() else { break }
            next = pending
        }
    }

    private func fetch(location: WeatherLocationConfig) async {
        let decision = WeatherLocationResolver.resolve(
            config: location,
            fix: deviceFix,
            placeName: currentPlaceName,
            access: effectiveAccess,
            allowStaleFix: staleFixAllowedNow
        )
        let lat: Double, lon: Double, name: String
        switch decision {
        case .waiting:
            // Keep a snapshot only if it is for the device location and still recent.
            locationStatus = .finding
            let recent = current.updatedAt.map { WeatherLocationResolver.isUsable(fixAge: -$0.timeIntervalSinceNow) } ?? false
            if !(snapshotIsForCurrentLocation && recent) {
                current = WeatherSnapshot()
                snapshotIsForCurrentLocation = false
            }
            return
        case .locationOff:
            locationStatus = .off
            current = WeatherSnapshot()
            snapshotIsForCurrentLocation = false
            return
        case .fetch(let la, let lo, let n):
            lat = la
            lon = lo
            name = n
        }
        locationStatus = .ready

        let urlString = "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m,relative_humidity_2m,apparent_temperature,dew_point_2m,precipitation_probability,weather_code,surface_pressure,wind_speed_10m,visibility&hourly=temperature_2m,weather_code,precipitation_probability&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max&forecast_days=7&timezone=auto"

        guard let url = URL(string: urlString) else { return }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            let (data, _) = try await URLSession.shared.data(for: request)
            if var parsed = Self.parseOpenMeteo(data: data, cityName: name) {
                // The place name may have been found while the request was running.
                if location.useCurrentLocation, let found = currentPlaceName { parsed.locationName = found }
                snapshotIsForCurrentLocation = location.useCurrentLocation
                self.current = parsed
            }
        } catch {
            // Preserve last cached weather snapshot on transient network failures.
        }
    }

    private var deviceFix: WeatherDeviceFix? {
        #if os(macOS)
        return detectedLocation.map {
            WeatherDeviceFix(
                latitude: $0.coordinate.latitude,
                longitude: $0.coordinate.longitude,
                age: -$0.timestamp.timeIntervalSinceNow
            )
        }
        #else
        return nil
        #endif
    }

    private var staleFixAllowedNow: Bool {
        #if os(macOS)
        return staleFixAllowed
        #else
        return false
        #endif
    }

    private var currentPlaceName: String? {
        #if os(macOS)
        return placeName
        #else
        return nil
        #endif
    }

    private var effectiveAccess: WeatherLocationAccess {
        #if os(macOS)
        return locationFailedWithoutFix ? .denied : access
        #else
        return .authorized
        #endif
    }

    private static func parseOpenMeteo(data: Data, cityName: String) -> WeatherSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cur = root["current"] as? [String: Any] else {
            return nil
        }

        var snap = WeatherSnapshot()
        snap.locationName = cityName
        snap.temperatureCelsius = (cur["temperature_2m"] as? Double) ?? 0
        snap.feelsLikeCelsius = (cur["apparent_temperature"] as? Double) ?? snap.temperatureCelsius
        snap.humidityPercent = (cur["relative_humidity_2m"] as? Double) ?? 0
        snap.dewPointCelsius = (cur["dew_point_2m"] as? Double) ?? 0
        snap.windSpeedKmh = (cur["wind_speed_10m"] as? Double) ?? 0
        snap.pressureHpa = (cur["surface_pressure"] as? Double) ?? 1013
        snap.visibilityKm = ((cur["visibility"] as? Double) ?? 10000) / 1000.0
        snap.precipChancePercent = (cur["precipitation_probability"] as? Int) ?? 0
        let code = (cur["weather_code"] as? Int) ?? 0
        snap.weatherCode = code
        let mapped = mapWMO(code)
        snap.conditionText = mapped.label
        snap.symbolName = mapped.symbol
        snap.updatedAt = Date()

        if let daily = root["daily"] as? [String: Any],
           let times = daily["time"] as? [String],
           let highs = daily["temperature_2m_max"] as? [Double],
           let lows = daily["temperature_2m_min"] as? [Double],
           let codes = daily["weather_code"] as? [Int] {
            let precips = (daily["precipitation_probability_max"] as? [Int]) ?? Array(repeating: 0, count: times.count)
            snap.highCelsius = highs.first ?? snap.temperatureCelsius
            snap.lowCelsius = lows.first ?? snap.temperatureCelsius
            let count = min(times.count, highs.count, lows.count, codes.count)
            snap.daily = (0..<count).map { i in
                DailyForecast(
                    id: times[i],
                    dayLabel: String(times[i].suffix(5)),
                    highCelsius: highs[i],
                    lowCelsius: lows[i],
                    weatherCode: codes[i],
                    precipChancePercent: i < precips.count ? precips[i] : 0
                )
            }
        }

        if let hourly = root["hourly"] as? [String: Any],
           let times = hourly["time"] as? [String],
           let temps = hourly["temperature_2m"] as? [Double],
           let codes = hourly["weather_code"] as? [Int] {
            let precips = (hourly["precipitation_probability"] as? [Int]) ?? Array(repeating: 0, count: times.count)
            // Open-Meteo starts at 00:00 of the first day; show the next 12 hours from now.
            let available = min(times.count, temps.count, codes.count)
            let offset = (root["utc_offset_seconds"] as? Int) ?? TimeZone.current.secondsFromGMT()
            let start = min(hourlyStartIndex(times: times, now: Date(), utcOffsetSeconds: offset), available)
            let end = min(start + 12, available)
            snap.hourly = (start..<end).map { i in
                HourlyForecast(
                    id: times[i],
                    timeLabel: String(times[i].suffix(5)),
                    temperatureCelsius: temps[i],
                    weatherCode: codes[i],
                    precipChancePercent: i < precips.count ? precips[i] : 0
                )
            }
        }

        return snap
    }

    /// Index of the entry for the current hour in the location's own time zone, or `times.count`
    /// when every entry is already past. `times` are local ISO strings such as `2026-12-10T14:00`,
    /// which sort the same as the moments they name.
    nonisolated static func hourlyStartIndex(times: [String], now: Date, utcOffsetSeconds: Int) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour], from: now.addingTimeInterval(TimeInterval(utcOffsetSeconds)))
        let currentHour = String(format: "%04d-%02d-%02dT%02d:00", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0)
        return times.firstIndex { $0 >= currentHour } ?? times.count
    }

    /// Failed location lookups are retried this many times in a row before the periodic refresh takes over.
    nonisolated static let locationRetryLimit = 4

    /// Seconds to wait before the next location retry, or nil once the retries are used up.
    /// 10 s, 30 s, 60 s, then 5 minutes.
    nonisolated static func locationRetryPause(afterAttempts attempts: Int) -> UInt64? {
        let pauses: [UInt64] = [10, 30, 60, 300]
        guard attempts >= 0, attempts < locationRetryLimit, attempts < pauses.count else { return nil }
        return pauses[attempts]
    }

    public static func mapWMO(_ code: Int) -> (label: String, symbol: String) {
        switch code {
        case 0: return ("Clear", "sun.max.fill")
        case 1, 2: return ("Partly Cloudy", "cloud.sun.fill")
        case 3: return ("Overcast", "cloud.fill")
        case 45, 48: return ("Fog", "cloud.fog.fill")
        case 51, 53, 55, 61, 63, 65, 80, 81, 82: return ("Rain", "cloud.rain.fill")
        case 71, 73, 75, 77, 85, 86: return ("Snow", "cloud.snow.fill")
        case 95, 96, 99: return ("Thunderstorm", "cloud.bolt.rain.fill")
        default: return ("Cloudy", "cloud.fill")
        }
    }
}

#if os(macOS)
extension WeatherService {
    private func updateAccess() {
        switch locationManager.authorizationStatus {
        case .notDetermined: access = .notDetermined
        case .denied, .restricted: access = .denied
        default: access = .authorized
        }
    }

    /// Asks for permission or a location, and takes a recent location macOS already has.
    private func beginLocating() {
        updateAccess()
        switch access {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorized:
            if !hasFreshFix, let cached = locationManager.location,
               WeatherLocationResolver.isUsable(fixAge: -cached.timestamp.timeIntervalSinceNow) {
                accept(cached)
            }
            locationManager.requestLocation()
        case .denied:
            break
        }
    }

    /// Whether the kept fix is recent enough to stand for "where I am now".
    private var hasFreshFix: Bool {
        detectedLocation.map { WeatherLocationResolver.isUsable(fixAge: -$0.timestamp.timeIntervalSinceNow) } ?? false
    }

    /// Current location is off: drop the fix and its name so they cannot reappear later.
    private func forgetDeviceLocation() {
        detectedLocation = nil
        placeName = nil
        geocodedLocation = nil
        locationFailedWithoutFix = false
        staleFixAllowed = false
        retryAttempts = 0
        locationRetry?.cancel()
        locationRetry = nil
        geocoder.cancelGeocode()
        snapshotIsForCurrentLocation = false
    }

    private func accept(_ location: CLLocation) {
        detectedLocation = location
        locationFailedWithoutFix = false
        staleFixAllowed = false
        retryAttempts = 0
        locationRetry?.cancel()
        locationRetry = nil
        resolvePlaceName(for: location)
    }

    /// Names the fix by reverse geocoding it. A failure keeps the last known name.
    private func resolvePlaceName(for location: CLLocation) {
        if placeName != nil, let last = geocodedLocation, last.distance(from: location) < 1000 { return }
        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            let name = placemarks?.first.flatMap {
                WeatherLocationResolver.placeName(locality: $0.locality, administrativeArea: $0.administrativeArea, country: $0.country)
            }
            Task { @MainActor [weak self] in
                guard let self, let name else { return }
                self.placeName = name
                self.geocodedLocation = location
                if self.snapshotIsForCurrentLocation { self.current.locationName = name }
            }
        }
    }

    fileprivate func authorizationChanged() async {
        updateAccess()
        locationFailedWithoutFix = false
        guard isRunning, lastLocation.useCurrentLocation else { return }
        if access == .authorized { locationManager.requestLocation() }
        await refresh(location: lastLocation)
    }

    fileprivate func received(_ locations: [CLLocation]) async {
        // CoreLocation delivers oldest first, so the last is the newest; a stale cached fix is ignored.
        guard let fix = locations.last, fix.horizontalAccuracy >= 0,
              WeatherLocationResolver.isUsable(fixAge: -fix.timestamp.timeIntervalSinceNow) else { return }
        accept(fix)
        guard isRunning, lastLocation.useCurrentLocation else { return }
        await refresh(location: lastLocation)
    }

    fileprivate func failed(code: Int) async {
        guard isRunning, lastLocation.useCurrentLocation else { return }
        if code == CLError.denied.rawValue {
            access = .denied
        } else if code == CLError.locationUnknown.rawValue {
            // Transient: keep waiting, and ask again with a growing pause until there is a fresh fix.
            if !hasFreshFix { scheduleLocationRetry() }
            if detectedLocation != nil { staleFixAllowed = true }
        } else if detectedLocation == nil {
            locationFailedWithoutFix = true
        } else {
            staleFixAllowed = true
        }
        // With a fix this reuses it (even an old one, since the fresh request failed); without
        // one it shows the waiting or location-off state.
        await refresh(location: lastLocation)
    }

    private func scheduleLocationRetry() {
        locationRetry?.cancel()
        // After the cap the normal refresh timer takes over; a good fix or a restart resets the count.
        guard let seconds = Self.locationRetryPause(afterAttempts: retryAttempts) else { return }
        retryAttempts += 1
        locationRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.isRunning, self.lastLocation.useCurrentLocation,
                  !self.hasFreshFix, self.access == .authorized else { return }
            self.locationManager.requestLocation()
        }
    }
}

extension WeatherService: CLLocationManagerDelegate {
    nonisolated public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            await self?.authorizationChanged()
        }
    }

    nonisolated public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            await self?.received(locations)
        }
    }

    nonisolated public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let code = (error as NSError).code
        Task { @MainActor [weak self] in
            await self?.failed(code: code)
        }
    }
}
#endif
