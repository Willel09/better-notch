import SwiftUI
import CoreLocation

/// Forecast for a chosen city or the current location. Data from Open-Meteo, refreshed every 15 minutes.
@MainActor
final class WeatherModule: NotchModule, ObservableObject {
    let id = "weather"
    let title = "Weather"
    let symbol = "cloud.sun.fill"
    let category = ModuleCategory.productivity
    let summary = "Live forecast from Open-Meteo. No API key needed."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 190
    let permissions: [PermissionKind] = [.location]

    @Published private(set) var snapshot: WeatherSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    /// Shown when the current location was requested but could not be used.
    @Published private(set) var note: String?

    private let locator = WeatherLocator()
    private var timer: Timer?
    private var loadTask: Task<Void, Never>?
    private var generation = 0

    func start() {
        refresh()
        timer?.invalidate()
        let t = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        loadTask?.cancel()
        loadTask = nil
    }

    /// Called after the user changes the city, location or units.
    func reload() { refresh() }

    func refresh() {
        loadTask?.cancel()
        generation += 1
        let gen = generation
        isLoading = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            let prefs = WeatherPrefs.current
            var latitude = prefs.lat
            var longitude = prefs.lon
            var place = prefs.cityName
            var newNote: String?

            if prefs.useLocation {
                if let coord = await self.locator.currentCoordinate() {
                    latitude = coord.latitude
                    longitude = coord.longitude
                    place = "My location"
                } else {
                    newNote = "Location unavailable, showing \(prefs.cityName)."
                }
            }

            do {
                let snap = try await WeatherAPI.forecast(latitude: latitude, longitude: longitude, placeName: place)
                guard !Task.isCancelled else { return }
                self.snapshot = snap
                self.errorText = nil
            } catch {
                guard !Task.isCancelled else { return }
                if self.snapshot == nil {
                    self.errorText = "Couldn't load the forecast. Check your connection."
                }
            }
            self.note = newNote
            if gen == self.generation { self.isLoading = false }
        }
    }

    func notchView() -> AnyView { AnyView(WeatherTabView(module: self)) }

    func widgetView() -> AnyView? { AnyView(WeatherWidgetView(module: self)) }

    func settingsView() -> AnyView? { AnyView(WeatherSettingsView(module: self)) }

    func quickActions() -> [QuickAction] {
        [
            QuickAction(id: "weather.refresh", title: "Refresh weather", symbol: "arrow.clockwise",
                        keywords: ["weather", "forecast", "update"]) { [weak self] in self?.refresh() }
        ]
    }
}

/// Saved location and units, read straight from defaults so the module works without a view.
enum WeatherPrefs {
    struct Current {
        let useLocation: Bool
        let cityName: String
        let lat: Double
        let lon: Double
        let fahrenheit: Bool
    }

    static let defaultCity = "Stockholm"
    static let defaultLat = 59.3293
    static let defaultLon = 18.0686

    static func key(_ k: String) -> String { prefKey("weather", k) }

    static var current: Current {
        let d = UserDefaults.standard
        return Current(
            useLocation: d.bool(forKey: key("useLocation")),
            cityName: d.string(forKey: key("cityName")) ?? defaultCity,
            lat: d.object(forKey: key("cityLat")) as? Double ?? defaultLat,
            lon: d.object(forKey: key("cityLon")) as? Double ?? defaultLon,
            fahrenheit: d.bool(forKey: key("fahrenheit"))
        )
    }
}

/// One-shot location lookup. Resolves to nil on denial, error or after a timeout.
@MainActor
final class WeatherLocator: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<CLLocationCoordinate2D?, Never>?
    private var timeoutTask: Task<Void, Never>?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func currentCoordinate() async -> CLLocationCoordinate2D? {
        finish(nil)
        return await withCheckedContinuation { cont in
            continuation = cont
            timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                self.finish(nil)
            }
            switch manager.authorizationStatus {
            case .notDetermined: manager.requestWhenInUseAuthorization()
            case .authorized, .authorizedAlways: manager.requestLocation()
            default: finish(nil)
            }
        }
    }

    private func finish(_ coordinate: CLLocationCoordinate2D?) {
        timeoutTask?.cancel()
        timeoutTask = nil
        let cont = continuation
        continuation = nil
        cont?.resume(returning: coordinate)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let coordinate = locations.last?.coordinate
        Task { @MainActor in self.finish(coordinate) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.continuation != nil else { return }
            switch self.manager.authorizationStatus {
            case .authorized, .authorizedAlways: self.manager.requestLocation()
            case .denied, .restricted: self.finish(nil)
            default: break
            }
        }
    }
}
