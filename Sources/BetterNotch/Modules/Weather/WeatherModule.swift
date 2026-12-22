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
    var preferredHeight: CGFloat { UserDefaults.standard.bool(forKey: WeatherPrefs.key("compact")) ? 152 : 236 }
    let permissions: [PermissionKind] = [.location]

    @Published private(set) var snapshot: WeatherSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    /// Shown when the current location was requested but could not be used.
    @Published private(set) var note: String?
    /// True when the last refresh failed but an older forecast is still on screen.
    @Published private(set) var refreshFailed = false
    /// True while the forecast on screen came from the launch cache.
    @Published private(set) var fromCache = false

    /// "Updated 12m ago" while an older forecast is shown (cache or failed refresh); nil when fresh.
    var staleText: String? {
        guard let s = snapshot, fromCache || refreshFailed else { return nil }
        let m = max(1, Int(Date().timeIntervalSince(s.fetchedAt) / 60))
        return m < 60 ? "Updated \(m)m ago" : "Updated \(m / 60)h ago"
    }

    private let locator = WeatherLocator()
    private var timer: Timer?
    private var loadTask: Task<Void, Never>?
    private var generation = 0
    private var lastLocationName: String?

    /// Reverse-geocodes to the nearest city name; nil when offline or unknown.
    private static func cityName(for c: CLLocationCoordinate2D) async -> String? {
        let geocoder = CLGeocoder()
        let marks = try? await geocoder.reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude))
        let m = marks?.first
        return m?.locality ?? m?.subAdministrativeArea ?? m?.administrativeArea ?? m?.name
    }

    func start() {
        loadCached()
        refresh()
        timer?.invalidate()
        let t = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Optional temperature glance in the collapsed strip (lowest priority, so anything else wins).
    func updateLiveActivity() {
        let center = LiveActivityCenter.shared
        guard UserDefaults.standard.bool(forKey: WeatherPrefs.key("showInStrip")), let s = snapshot else {
            center.remove("weather.now"); return
        }
        let cond = WeatherCondition(code: s.now.code)
        let f = WeatherPrefs.current.fahrenheit
        center.set(LiveActivity(
            id: "weather.now", priority: -10,
            leading: AnyView(Image(systemName: cond.symbol(isDay: s.now.isDay)).font(.system(size: 14)).symbolRenderingMode(.multicolor)),
            trailing: AnyView(Text(WeatherFormat.temp(s.now.temperature, fahrenheit: f))
                .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(.white))))
    }

    func stop() {
        LiveActivityCenter.shared.remove("weather.now")
        timer?.invalidate()
        timer = nil
        loadTask?.cancel()
        loadTask = nil
        locator.cancel()
        isLoading = false
    }

    /// Shows the last saved forecast right away; the live refresh replaces it when it lands.
    private func loadCached() {
        guard snapshot == nil else { return }
        let prefs = WeatherPrefs.current
        Task { [weak self] in
            let cached = await Task.detached(priority: .userInitiated) {
                WeatherCache.load(latitude: prefs.lat, longitude: prefs.lon, anyPlace: prefs.useLocation)
            }.value
            guard let self, let cached, self.snapshot == nil else { return }
            self.snapshot = cached
            self.fromCache = true
            self.errorText = nil
            self.updateLiveActivity()
        }
    }

    /// Called after the user changes the city, location or units.
    func reload() { refresh() }

    func refresh() {
        loadTask?.cancel()
        locator.cancel()
        generation += 1
        let gen = generation
        isLoading = true
        loadTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if self.snapshot == nil { self.errorText = nil }
            let prefs = WeatherPrefs.current
            var latitude = prefs.lat
            var longitude = prefs.lon
            var place = prefs.cityName
            var newNote: String?

            if prefs.useLocation {
                if let coord = await self.locator.currentCoordinate() {
                    latitude = coord.latitude
                    longitude = coord.longitude
                    place = await Self.cityName(for: coord) ?? self.lastLocationName ?? "My location"
                    self.lastLocationName = place == "My location" ? self.lastLocationName : place
                } else {
                    newNote = "Location unavailable, showing \(prefs.cityName)."
                }
            }

            guard !Task.isCancelled else { return }
            do {
                let snap = try await WeatherAPI.forecast(latitude: latitude, longitude: longitude, placeName: place)
                guard !Task.isCancelled else { return }
                self.snapshot = snap
                self.fromCache = false
                self.errorText = nil
                self.refreshFailed = false
                self.updateLiveActivity()
            } catch {
                guard !Task.isCancelled else { return }
                if self.snapshot == nil {
                    self.errorText = "Couldn't load the forecast. Check your connection."
                } else {
                    self.refreshFailed = true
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
    struct Current: Sendable {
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
    // Each lookup owns its manager, so late delegate callbacks identify their original request.
    private var manager: CLLocationManager?
    private var continuation: CheckedContinuation<CLLocationCoordinate2D?, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var requested = false

    func currentCoordinate() async -> CLLocationCoordinate2D? {
        cancel()
        return await withCheckedContinuation { cont in
            let manager = CLLocationManager()
            self.manager = manager
            continuation = cont
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyKilometer
            timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard !Task.isCancelled, self.manager === manager else { return }
                self.finish(nil)
            }
            switch manager.authorizationStatus {
            case .notDetermined: manager.requestWhenInUseAuthorization()
            case .authorized, .authorizedAlways: requested = true; manager.requestLocation()
            default: finish(nil)
            }
        }
    }

    func cancel() { finish(nil) }

    private func finish(_ coordinate: CLLocationCoordinate2D?) {
        timeoutTask?.cancel()
        timeoutTask = nil
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        requested = false
        let cont = continuation
        continuation = nil
        cont?.resume(returning: coordinate)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let coordinate = locations.last?.coordinate
        Task { @MainActor in
            guard self.manager === manager else { return }
            self.finish(coordinate)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            guard self.manager === manager else { return }
            self.finish(nil)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.manager === manager else { return }
            switch manager.authorizationStatus {
            case .authorized, .authorizedAlways:
                if !self.requested { self.requested = true; manager.requestLocation() }
            case .denied, .restricted: self.finish(nil)
            default: break
            }
        }
    }
}
