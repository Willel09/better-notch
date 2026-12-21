import SwiftUI

enum WeatherFormat {
    static func temp(_ celsius: Double, fahrenheit: Bool) -> String {
        let v = fahrenheit ? celsius * 9 / 5 + 32 : celsius
        return "\(Int(v.rounded()))°"
    }

    static func wind(_ kmh: Double, fahrenheit: Bool) -> String {
        fahrenheit ? "\(Int((kmh * 0.621371).rounded())) mph" : "\(Int(kmh.rounded())) km/h"
    }
}

// MARK: - Notch tab

struct WeatherTabView: View {
    @ObservedObject var module: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false

    var body: some View {
        Group {
            if let s = module.snapshot {
                content(s)
            } else if let err = module.errorText {
                VStack(spacing: 8) {
                    Image(systemName: "cloud.slash.fill").font(.system(size: 22)).foregroundStyle(Theme.accent)
                    Text(err).font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    Button("Try again") { module.refresh() }.buttonStyle(.borderedProminent).controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading weather…").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(_ s: WeatherSnapshot) -> some View {
        let cond = WeatherCondition(code: s.now.code)
        let palette = cond.palette(isDay: s.now.isDay)
        let today = s.days.first
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(s.place).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1)
                        if let note = module.note {
                            Image(systemName: "location.slash").font(.system(size: 9)).foregroundStyle(Theme.tertiary).help(note)
                        }
                    }
                    HStack(spacing: 8) {
                        Image(systemName: cond.symbol(isDay: s.now.isDay))
                            .font(.system(size: 30))
                            .symbolRenderingMode(.multicolor)
                        Text(WeatherFormat.temp(s.now.temperature, fahrenheit: fahrenheit))
                            .font(.system(size: 40, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                    }
                    Text(WeatherCondition.text(for: s.now.code))
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
                    Text(hiLoFeels(today, s.now.feelsLike))
                        .font(.system(size: 10)).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
                .frame(width: 200, alignment: .leading)

                chips(s)
                    .frame(maxWidth: .infinity)
            }

            hourlyStrip(s)
            dailyStrip(s)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            WeatherBackdrop(top: palette.0, bottom: palette.1)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        )
    }

    private func hiLoFeels(_ day: WeatherSnapshot.Day?, _ feels: Double) -> String {
        var parts: [String] = []
        if let day {
            parts.append("H \(WeatherFormat.temp(day.high, fahrenheit: fahrenheit))")
            parts.append("L \(WeatherFormat.temp(day.low, fahrenheit: fahrenheit))")
        }
        parts.append("Feels \(WeatherFormat.temp(feels, fahrenheit: fahrenheit))")
        return parts.joined(separator: " · ")
    }

    private func chips(_ s: WeatherSnapshot) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)
        return LazyVGrid(columns: columns, spacing: 6) {
            WeatherChip(symbol: "drop.fill", label: "Humidity", value: "\(Int(s.now.humidity.rounded()))%")
            WeatherChip(symbol: "wind", label: "Wind", value: WeatherFormat.wind(s.now.windKmh, fahrenheit: fahrenheit))
            WeatherChip(symbol: "sun.max.fill", label: "UV index", value: "\(Int(s.now.uv.rounded()))")
            WeatherChip(symbol: "gauge", label: "Pressure", value: "\(Int(s.now.pressureHpa.rounded())) hPa")
            WeatherChip(symbol: "sunrise.fill", label: "Sunrise", value: s.now.sunrise)
            WeatherChip(symbol: "sunset.fill", label: "Sunset", value: s.now.sunset)
        }
    }

    private func hourlyStrip(_ s: WeatherSnapshot) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(s.hours.enumerated()), id: \.element.id) { i, h in
                VStack(spacing: 3) {
                    Text(i == 0 ? "Now" : h.label)
                        .font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary)
                    Image(systemName: WeatherCondition(code: h.code).symbol(isDay: h.isDay))
                        .font(.system(size: 13)).symbolRenderingMode(.multicolor)
                    Text(WeatherFormat.temp(h.temperature, fahrenheit: fahrenheit))
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card))
    }

    private func dailyStrip(_ s: WeatherSnapshot) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(s.days.enumerated()), id: \.element.id) { i, d in
                HStack(spacing: 3) {
                    Text(i == 0 ? "Today" : d.weekday.capitalized.replacingOccurrences(of: ".", with: ""))
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
                        .lineLimit(1).fixedSize()
                    Image(systemName: WeatherCondition(code: d.code).symbol(isDay: true))
                        .font(.system(size: 11)).symbolRenderingMode(.multicolor)
                    Text(WeatherFormat.temp(d.high, fahrenheit: fahrenheit))
                        .font(.system(size: 10, weight: .semibold)).monospacedDigit().lineLimit(1).fixedSize()
                    Text(WeatherFormat.temp(d.low, fahrenheit: fahrenheit))
                        .font(.system(size: 10)).foregroundStyle(Theme.tertiary).monospacedDigit().lineLimit(1).fixedSize()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card))
    }
}

private struct WeatherChip: View {
    let symbol: String
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 9)).foregroundStyle(Theme.tertiary)
                Text(value).font(.system(size: 11, weight: .semibold)).monospacedDigit().lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.black.opacity(0.25)))
    }
}

private struct WeatherBackdrop: View {
    let top: Color
    let bottom: Color

    var body: some View {
        LinearGradient(colors: [top.opacity(0.55), bottom.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

// MARK: - Dashboard widget

struct WeatherWidgetView: View {
    @ObservedObject var module: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false

    var body: some View {
        if let s = module.snapshot {
            let cond = WeatherCondition(code: s.now.code)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center) {
                    Image(systemName: cond.symbol(isDay: s.now.isDay))
                        .font(.system(size: 22))
                        .symbolRenderingMode(.multicolor)
                    Spacer(minLength: 0)
                    Text(WeatherFormat.temp(s.now.temperature, fahrenheit: fahrenheit))
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                Text(s.place).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                Text(WeatherCondition.text(for: s.now.code))
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        } else {
            VStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(module.errorText == nil ? "Loading…" : "Offline")
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Settings

struct WeatherSettingsView: View {
    let module: WeatherModule
    @AppStorage(prefKey("weather", "useLocation")) private var useLocation = false
    @AppStorage(prefKey("weather", "cityName")) private var cityName = WeatherPrefs.defaultCity
    @AppStorage(prefKey("weather", "cityLat")) private var cityLat = WeatherPrefs.defaultLat
    @AppStorage(prefKey("weather", "cityLon")) private var cityLon = WeatherPrefs.defaultLon
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false

    @State private var query = ""
    @State private var results: [WeatherAPI.Place] = []
    @State private var searching = false
    @State private var searchError: String?

    var body: some View {
        Form {
            Section("Location") {
                Toggle("Use my current location", isOn: $useLocation)
                    .onChange(of: useLocation) { module.reload() }
                if useLocation && !Permissions.isGranted(.location) {
                    Text("Location access is off. Better Notch shows \(cityName) until you allow it.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Open Location settings") { Permissions.request(.location) }
                }
                LabeledContent("City") { Text(cityName) }
                HStack {
                    TextField("Search for a city", text: $query)
                        .onSubmit { search() }
                    Button("Search") { search() }
                        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || searching)
                }
                if searching {
                    ProgressView().controlSize(.small)
                }
                if let searchError {
                    Text(searchError).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(results) { place in
                    Button { choose(place) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(place.name)
                            if let sub = place.subtitle {
                                Text(sub).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Section("Units") {
                Picker("Temperature", selection: $fahrenheit) {
                    Text("°C").tag(false)
                    Text("°F").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: fahrenheit) { module.reload() }
            }
            Section {
                Button("Refresh now") { module.reload() }
            }
        }
        .formStyle(.grouped)
    }

    private func search() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searching = true
        searchError = nil
        Task {
            do {
                let found = try await WeatherAPI.searchPlaces(q)
                results = found
                if found.isEmpty { searchError = "No city found for \u{201C}\(q)\u{201D}." }
            } catch {
                results = []
                searchError = "Search failed. Check your connection."
            }
            searching = false
        }
    }

    private func choose(_ place: WeatherAPI.Place) {
        cityName = place.name
        cityLat = place.latitude
        cityLon = place.longitude
        useLocation = false
        results = []
        query = ""
        searchError = nil
        module.reload()
    }
}
