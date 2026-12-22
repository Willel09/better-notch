import Foundation
import SwiftUI

private struct WeatherCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Open-Meteo forecast and geocoding. No API key, no account.
enum WeatherAPI {
    private static let forecastBase = "https://api.open-meteo.com/v1/forecast"
    private static let geocodeBase = "https://geocoding-api.open-meteo.com/v1/search"

    enum APIError: LocalizedError {
        case badURL
        case badResponse(Int)

        var errorDescription: String? {
            switch self {
            case .badURL: "Bad weather request"
            case .badResponse(let code): "Weather service returned \(code)"
            }
        }
    }

    struct Place: Identifiable, Hashable, Sendable {
        let name: String
        let admin: String?
        let country: String?
        let latitude: Double
        let longitude: Double

        var id: String { "\(latitude),\(longitude)" }

        var subtitle: String? {
            let parts = [admin, country].compactMap { $0 }.filter { !$0.isEmpty && $0 != name }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    /// City search via the Open-Meteo geocoding endpoint.
    static func searchPlaces(_ query: String) async throws -> [Place] {
        guard var components = URLComponents(string: geocodeBase) else { throw APIError.badURL }
        components.queryItems = [
            URLQueryItem(name: "name", value: query),
            URLQueryItem(name: "count", value: "6"),
            URLQueryItem(name: "language", value: "en"),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let url = components.url else { throw APIError.badURL }
        return try await Task.detached(priority: .userInitiated) {
            let (data, response) = try await URLSession.shared.data(from: url)
            try WeatherAPI.checkStatus(response)
            let decoded = try JSONDecoder().decode(GeocodeResponse.self, from: data)
            return (decoded.results ?? []).map {
                Place(name: $0.name, admin: $0.admin1, country: $0.country,
                      latitude: $0.latitude, longitude: $0.longitude)
            }
        }.value
    }

    /// Current conditions, 12 hourly points and 7 daily points, parsed off the main thread.
    static func forecast(latitude: Double, longitude: Double, placeName: String) async throws -> WeatherSnapshot {
        guard var components = URLComponents(string: forecastBase) else { throw APIError.badURL }
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,relative_humidity_2m,apparent_temperature,is_day,weather_code,wind_speed_10m,pressure_msl,uv_index"),
            URLQueryItem(name: "hourly", value: "temperature_2m,weather_code,is_day,precipitation_probability"),
            URLQueryItem(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,sunrise,sunset,precipitation_probability_max"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "forecast_days", value: "7"),
            URLQueryItem(name: "wind_speed_unit", value: "kmh"),
            URLQueryItem(name: "temperature_unit", value: "celsius"),
        ]
        guard let url = components.url else { throw APIError.badURL }
        return try await Task.detached(priority: .userInitiated) {
            let (data, response) = try await URLSession.shared.data(from: url)
            try WeatherAPI.checkStatus(response)
            let snapshot = try WeatherAPI.decode(data, placeName: placeName, fetchedAt: Date())
            WeatherCache.save(data, place: placeName, latitude: latitude, longitude: longitude)
            return snapshot
        }.value
    }

    /// Parses an Open-Meteo forecast body (fresh or cached).
    nonisolated static func decode(_ data: Data, placeName: String, fetchedAt: Date) throws -> WeatherSnapshot {
            let decoder = JSONDecoder()
            // Not .convertFromSnakeCase: it turns "temperature_2m" into "temperature2M".
            decoder.keyDecodingStrategy = .custom { path in
                let raw = path.last!.stringValue
                let parts = raw.split(separator: "_")
                let camel = parts.enumerated().map { i, p in
                    i == 0 ? String(p) : p.prefix(1).uppercased() + p.dropFirst()
                }.joined()
                return WeatherCodingKey(stringValue: camel)
            }
            let forecast = try decoder.decode(ForecastResponse.self, from: data)
            return WeatherSnapshot(forecast: forecast, placeName: placeName, fetchedAt: fetchedAt)
    }

    fileprivate static func checkStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else { throw APIError.badResponse(http.statusCode) }
    }

    // MARK: Wire models

    fileprivate struct GeocodeResponse: Decodable {
        let results: [GeocodeResult]?
    }

    fileprivate struct GeocodeResult: Decodable {
        let name: String
        let latitude: Double
        let longitude: Double
        let admin1: String?
        let country: String?
    }

    fileprivate struct ForecastResponse: Decodable {
        let timezone: String
        let current: CurrentBlock
        let hourly: HourlyBlock
        let daily: DailyBlock
    }

    fileprivate struct CurrentBlock: Decodable {
        let time: String
        let temperature2m: Double
        let relativeHumidity2m: Double
        let apparentTemperature: Double
        let isDay: Int
        let weatherCode: Int
        let windSpeed10m: Double
        let pressureMsl: Double
        let uvIndex: Double
    }

    fileprivate struct HourlyBlock: Decodable {
        let time: [String]
        let temperature2m: [Double]
        let weatherCode: [Int]
        let isDay: [Int]
        let precipitationProbability: [Double?]?
    }

    fileprivate struct DailyBlock: Decodable {
        let time: [String]
        let weatherCode: [Int]
        let temperature2mMax: [Double]
        let temperature2mMin: [Double]
        let sunrise: [String]
        let sunset: [String]
        let precipitationProbabilityMax: [Double?]?
    }
}

/// Everything the weather UI needs, already formatted where it depends on the place's time zone.
struct WeatherSnapshot: Sendable {
    struct Now: Sendable {
        let temperature: Double
        let feelsLike: Double
        let humidity: Double
        let windKmh: Double
        let pressureHpa: Double
        let uv: Double
        let code: Int
        let isDay: Bool
        let sunrise: String
        let sunset: String
        /// 0 at sunrise, 1 at sunset; nil at night.
        let sunProgress: Double?
    }

    struct Hour: Identifiable, Sendable {
        let date: Date
        let label: String
        let temperature: Double
        let code: Int
        let isDay: Bool
        let rainChance: Int?
        var id: Date { date }
    }

    struct Day: Identifiable, Sendable {
        let date: Date
        let weekday: String
        let code: Int
        let high: Double
        let low: Double
        let rainChance: Int?
        var id: Date { date }
    }

    let place: String
    /// When the forecast was downloaded (older than now when shown from the launch cache).
    let fetchedAt: Date
    let timeZone: TimeZone
    let now: Now
    let hours: [Hour]
    let days: [Day]

    fileprivate init(forecast f: WeatherAPI.ForecastResponse, placeName: String, fetchedAt: Date) {
        self.fetchedAt = fetchedAt
        let tz = TimeZone(identifier: f.timezone) ?? .current
        let stamp = Self.formatter("yyyy-MM-dd'T'HH:mm", tz, posix: true)
        let dayStamp = Self.formatter("yyyy-MM-dd", tz, posix: true)
        let hourLabel = Self.formatter(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: BNFormat.locale) ?? "HH", tz, posix: false)
        let clock = Self.formatter(DateFormatter.dateFormat(fromTemplate: "jm", options: 0, locale: BNFormat.locale) ?? "HH:mm", tz, posix: false)
        let weekday = Self.formatter("EEE", tz, posix: true)  // English, matching the rest of the UI

        let cur = f.current
        let nowDate = stamp.date(from: cur.time) ?? Date()
        let sunriseToday = f.daily.sunrise.first.flatMap { stamp.date(from: $0) }.map { clock.string(from: $0) } ?? "–"
        let sunsetToday = f.daily.sunset.first.flatMap { stamp.date(from: $0) }.map { clock.string(from: $0) } ?? "–"
        var sunProgress: Double?
        if let rise = f.daily.sunrise.first.flatMap({ stamp.date(from: $0) }),
           let set = f.daily.sunset.first.flatMap({ stamp.date(from: $0) }), set > rise {
            let p = Date().timeIntervalSince(rise) / set.timeIntervalSince(rise)
            if p >= 0 && p <= 1 { sunProgress = p }
        }

        self.place = placeName
        self.timeZone = tz
        self.now = Now(
            temperature: cur.temperature2m,
            feelsLike: cur.apparentTemperature,
            humidity: cur.relativeHumidity2m,
            windKmh: cur.windSpeed10m,
            pressureHpa: cur.pressureMsl,
            uv: cur.uvIndex,
            code: cur.weatherCode,
            isDay: cur.isDay == 1,
            sunrise: sunriseToday,
            sunset: sunsetToday,
            sunProgress: sunProgress
        )

        var hours: [Hour] = []
        let hourCount = [f.hourly.time.count, f.hourly.temperature2m.count, f.hourly.weatherCode.count, f.hourly.isDay.count].min() ?? 0
        for i in 0..<hourCount {
            // Keeps the current hour (the forecast hour that contains "now") and the next 11.
            guard let date = stamp.date(from: f.hourly.time[i]), date > nowDate.addingTimeInterval(-3600) else { continue }
            hours.append(Hour(date: date, label: hourLabel.string(from: date), temperature: f.hourly.temperature2m[i],
                              code: f.hourly.weatherCode[i], isDay: f.hourly.isDay[i] == 1,
                              rainChance: f.hourly.precipitationProbability.flatMap { $0.indices.contains(i) ? $0[i] : nil }.map { Int($0.rounded()) }))
            if hours.count == 12 { break }
        }
        self.hours = hours

        var days: [Day] = []
        let dayCount = [f.daily.time.count, f.daily.weatherCode.count, f.daily.temperature2mMax.count, f.daily.temperature2mMin.count].min() ?? 0
        for i in 0..<dayCount {
            guard let date = dayStamp.date(from: f.daily.time[i]) else { continue }
            days.append(Day(date: date, weekday: weekday.string(from: date), code: f.daily.weatherCode[i],
                            high: f.daily.temperature2mMax[i], low: f.daily.temperature2mMin[i],
                            rainChance: f.daily.precipitationProbabilityMax.flatMap { $0.indices.contains(i) ? $0[i] : nil }.map { Int($0.rounded()) }))
        }
        self.days = days
    }

    private static func formatter(_ format: String, _ tz: TimeZone, posix: Bool) -> DateFormatter {
        let f = DateFormatter()
        f.locale = posix ? Locale(identifier: "en_US_POSIX") : BNFormat.locale
        f.timeZone = tz
        f.dateFormat = format
        return f
    }
}

/// WMO weather code → look, symbol, text and colours.
enum WeatherCondition: Sendable {
    case clear, partlyCloudy, overcast, fog, drizzle, rain, snow, storm

    init(code: Int) {
        switch code {
        case 0, 1: self = .clear
        case 2: self = .partlyCloudy
        case 3: self = .overcast
        case 45, 48: self = .fog
        case 51...57: self = .drizzle
        case 61...67, 80...82: self = .rain
        case 71...77, 85, 86: self = .snow
        case 95...99: self = .storm
        default: self = .overcast
        }
    }

    func symbol(isDay: Bool) -> String {
        switch self {
        case .clear: isDay ? "sun.max.fill" : "moon.stars.fill"
        case .partlyCloudy: isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case .overcast: "cloud.fill"
        case .fog: "cloud.fog.fill"
        case .drizzle: "cloud.drizzle.fill"
        case .rain: "cloud.rain.fill"
        case .snow: "cloud.snow.fill"
        case .storm: "cloud.bolt.rain.fill"
        }
    }

    static func text(for code: Int) -> String {
        switch code {
        case 0: "Clear sky"
        case 1: "Mainly clear"
        case 2: "Partly cloudy"
        case 3: "Overcast"
        case 45: "Fog"
        case 48: "Rime fog"
        case 51: "Light drizzle"
        case 53: "Drizzle"
        case 55: "Heavy drizzle"
        case 56: "Freezing drizzle"
        case 57: "Heavy freezing drizzle"
        case 61: "Light rain"
        case 63: "Rain"
        case 65: "Heavy rain"
        case 66: "Freezing rain"
        case 67: "Heavy freezing rain"
        case 71: "Light snow"
        case 73: "Snow"
        case 75: "Heavy snow"
        case 77: "Snow grains"
        case 80: "Light showers"
        case 81: "Showers"
        case 82: "Violent showers"
        case 85: "Snow showers"
        case 86: "Heavy snow showers"
        case 95: "Thunderstorm"
        case 96: "Thunderstorm, hail"
        case 99: "Severe thunderstorm, hail"
        default: "Overcast"
        }
    }

    /// Top and bottom colours of the notch backdrop. Night versions are darker.
    func palette(isDay: Bool) -> (Color, Color) {
        let values: ([Double], [Double]) = {
            switch self {
            case .clear: ([0.30, 0.53, 0.80, 0.55, 0.73, 0.90], [0.05, 0.08, 0.20, 0.02, 0.03, 0.08])
            case .partlyCloudy: ([0.36, 0.55, 0.78, 0.60, 0.73, 0.86], [0.08, 0.10, 0.20, 0.03, 0.04, 0.09])
            case .overcast: ([0.50, 0.54, 0.60, 0.26, 0.29, 0.34], [0.24, 0.26, 0.31, 0.08, 0.09, 0.12])
            case .fog: ([0.62, 0.64, 0.66, 0.34, 0.36, 0.38], [0.30, 0.31, 0.34, 0.10, 0.11, 0.13])
            case .drizzle, .rain: ([0.30, 0.42, 0.54, 0.12, 0.18, 0.26], [0.16, 0.22, 0.32, 0.05, 0.07, 0.11])
            case .snow: ([0.78, 0.86, 0.94, 0.48, 0.56, 0.66], [0.40, 0.46, 0.56, 0.14, 0.17, 0.24])
            case .storm: ([0.42, 0.30, 0.62, 0.16, 0.10, 0.28], [0.24, 0.16, 0.40, 0.07, 0.04, 0.13])
            }
        }()
        let c = isDay ? values.0 : values.1
        return (Color(red: c[0], green: c[1], blue: c[2]), Color(red: c[3], green: c[4], blue: c[5]))
    }
}

/// Last successful forecast on disk so the notch shows weather instantly at launch.
enum WeatherCache {
    private struct Meta: Codable { let place: String; let latitude: Double; let longitude: Double; let fetchedAt: Date }

    private static var directory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "BetterNotch", isDirectory: true)
    }
    private static var dataURL: URL? { directory?.appendingPathComponent("weather-forecast.json") }
    private static var metaURL: URL? { directory?.appendingPathComponent("weather-meta.json") }

    /// Call off the main thread.
    static func save(_ data: Data, place: String, latitude: Double, longitude: Double) {
        guard let dir = directory, let dataURL, let metaURL else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let meta = Meta(place: place, latitude: latitude, longitude: longitude, fetchedAt: Date())
        try? data.write(to: dataURL, options: .atomic)
        if let m = try? JSONEncoder().encode(meta) { try? m.write(to: metaURL, options: .atomic) }
    }

    /// Cached snapshot if it is under 12 hours old and (unless `anyPlace`) for the same coordinates. Call off the main thread.
    static func load(latitude: Double, longitude: Double, anyPlace: Bool) -> WeatherSnapshot? {
        guard let dataURL, let metaURL,
              let m = try? Data(contentsOf: metaURL), let meta = try? JSONDecoder().decode(Meta.self, from: m),
              Date().timeIntervalSince(meta.fetchedAt) < 12 * 3600,
              anyPlace || (abs(meta.latitude - latitude) < 0.05 && abs(meta.longitude - longitude) < 0.05),
              let data = try? Data(contentsOf: dataURL) else { return nil }
        return try? WeatherAPI.decode(data, placeName: meta.place, fetchedAt: meta.fetchedAt)
    }
}
