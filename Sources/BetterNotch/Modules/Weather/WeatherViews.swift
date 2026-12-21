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
                VStack(spacing: 6) {
                    Image(systemName: "cloud.slash.fill").font(.system(size: 22)).foregroundStyle(Theme.accent)
                    Text("Weather unavailable").font(.system(size: 12, weight: .semibold))
                    Text(err).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: 320)
                    Button("Try again") { module.refresh() }.buttonStyle(.borderedProminent).controlSize(.small)
                        .disabled(module.isLoading)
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

    @AppStorage(prefKey("weather", "compact")) private var compact = false
    @AppStorage(prefKey("weather", "fillNotch")) private var fillNotch = false
    @AppStorage(prefKey("weather", "animateSky")) private var animateSky = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func content(_ s: WeatherSnapshot) -> some View {
        let cond = WeatherCondition(code: s.now.code)
        let today = s.days.first
        let sky = WeatherSky(condition: cond, isDay: s.now.isDay, sunProgress: s.now.sunProgress, animate: animateSky && !reduceMotion)
        return Group {
            if compact {
                HStack(alignment: .center, spacing: 12) {
                    current(s, cond, today, big: false)
                        .frame(width: 176, alignment: .leading)
                    hourlyStrip(s, perHour: 40, max: 8)
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .top, spacing: 14) {
                        current(s, cond, today, big: true)
                            .frame(width: 190, alignment: .leading)
                        chips(s).frame(maxWidth: .infinity)
                    }
                    hourlyStrip(s, perHour: 38, max: 12)
                    dailyStrip(s)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if fillNotch {
                sky.padding(.horizontal, -14).padding(.bottom, -14)
            } else {
                sky.clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            }
        }
        .onChange(of: compact) { ModuleRegistry.shared.objectWillChange.send() }
        .contextMenu {
            Toggle("Compact height", isOn: $compact)
            Toggle("Fill the whole notch", isOn: $fillNotch)
            Toggle("Animated sky", isOn: $animateSky)
            Button("Refresh") { module.refresh() }
        }
    }

    private func current(_ s: WeatherSnapshot, _ cond: WeatherCondition, _ today: WeatherSnapshot.Day?, big: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(s.place).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .lineLimit(1).truncationMode(.tail).help(s.place)
                if module.refreshFailed {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9)).foregroundStyle(.orange)
                        .help("Couldn't refresh. Showing the last forecast.")
                        .accessibilityLabel("Forecast may be out of date")
                }
                if let note = module.note {
                    Image(systemName: "location.slash").font(.system(size: 9)).foregroundStyle(Theme.tertiary).help(note)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: cond.symbol(isDay: s.now.isDay))
                    .font(.system(size: big ? 30 : 24))
                    .symbolRenderingMode(.multicolor)
                Text(WeatherFormat.temp(s.now.temperature, fahrenheit: fahrenheit))
                    .font(.system(size: big ? 40 : 32, weight: .semibold, design: .rounded))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }
            Text(WeatherCondition.text(for: s.now.code))
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
            Text(hiLoFeels(today, s.now.feelsLike))
                .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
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

    private func hourlyStrip(_ s: WeatherSnapshot, perHour: CGFloat, max maxCount: Int) -> some View {
        GeometryReader { g in
            let count = Swift.max(3, Swift.min(maxCount, Int(g.size.width / perHour)))
            WeatherHourRow(hours: Array(s.hours.prefix(count)), fahrenheit: fahrenheit)
                .frame(maxHeight: .infinity)
        }
        .frame(minHeight: 56, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.22)))
    }

    private func dailyStrip(_ s: WeatherSnapshot) -> some View {
        GeometryReader { g in
            let count = Swift.max(3, Swift.min(s.days.count, Int(g.size.width / 78)))
            HStack(spacing: 0) {
                ForEach(Array(s.days.prefix(count).enumerated()), id: \.element.id) { i, d in
                    WeatherDayCell(day: d, today: i == 0, fahrenheit: fahrenheit)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.22)))
    }

}

private struct WeatherHourRow: View {
    let hours: [WeatherSnapshot.Hour]
    let fahrenheit: Bool
    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(hours.enumerated()), id: \.element.id) { i, h in
                WeatherHourCell(hour: h, now: i == 0, fahrenheit: fahrenheit)
            }
        }
        .padding(.vertical, 5)
    }
}

private struct WeatherHourCell: View {
    let hour: WeatherSnapshot.Hour
    let now: Bool
    let fahrenheit: Bool
    @State private var hover = false
    var body: some View {
        VStack(spacing: 3) {
            Text(now ? "Now" : hour.label)
                .font(.system(size: 9, weight: .medium)).foregroundStyle(now ? Theme.accent : Theme.secondary).lineLimit(1)
            Image(systemName: WeatherCondition(code: hour.code).symbol(isDay: hour.isDay))
                .font(.system(size: 13)).symbolRenderingMode(.multicolor)
            Text(WeatherFormat.temp(hour.temperature, fahrenheit: fahrenheit))
                .font(.system(size: 11, weight: .semibold)).monospacedDigit().lineLimit(1)
            if let r = hour.rainChance, r >= 20 {
                Text("\(r)%").font(.system(size: 8, weight: .semibold)).foregroundStyle(Color(red: 0.55, green: 0.8, blue: 1)).monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(hover ? 0.1 : 0)))
        .onHover { hover = $0 }
        .help("\(hour.label): \(WeatherCondition.text(for: hour.code))\(hour.rainChance.map { ", \($0)% rain" } ?? "")")
        .accessibilityElement(children: .combine)
    }
}

private struct WeatherDayCell: View {
    let day: WeatherSnapshot.Day
    let today: Bool
    let fahrenheit: Bool
    @State private var hover = false
    var body: some View {
        HStack(spacing: 3) {
            Text(today ? "Today" : day.weekday.capitalized.replacingOccurrences(of: ".", with: ""))
                .font(.system(size: 10, weight: .medium)).foregroundStyle(today ? Theme.accent : Theme.secondary)
                .lineLimit(1).fixedSize()
            Image(systemName: WeatherCondition(code: day.code).symbol(isDay: true))
                .font(.system(size: 11)).symbolRenderingMode(.multicolor)
            Text(WeatherFormat.temp(day.high, fahrenheit: fahrenheit))
                .font(.system(size: 10, weight: .semibold)).monospacedDigit().lineLimit(1).fixedSize()
            Text(WeatherFormat.temp(day.low, fahrenheit: fahrenheit))
                .font(.system(size: 10)).foregroundStyle(Theme.tertiary).monospacedDigit().lineLimit(1).fixedSize()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(hover ? 0.1 : 0)))
        .onHover { hover = $0 }
        .help(day.rainChance.map { "\($0)% chance of rain" } ?? "")
        .accessibilityElement(children: .combine)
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
                Text(label).font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1)
                Text(value).font(.system(size: 11, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.black.opacity(0.25)))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Dashboard widget

struct WeatherWidgetView: View {
    @ObservedObject var module: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false

    private func widgetBody(_ s: WeatherSnapshot, _ cond: WeatherCondition, showHiLo: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center) {
                Image(systemName: cond.symbol(isDay: s.now.isDay))
                    .font(.system(size: 26))
                    .symbolRenderingMode(.multicolor)
                Spacer(minLength: 0)
                Text(WeatherFormat.temp(s.now.temperature, fahrenheit: fahrenheit))
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }
            Spacer(minLength: 0).frame(maxHeight: 12)
            Text(s.place).font(.system(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            Text(WeatherCondition.text(for: s.now.code))
                .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
            if showHiLo, let d = s.days.first {
                Text("H \(WeatherFormat.temp(d.high, fahrenheit: fahrenheit))  L \(WeatherFormat.temp(d.low, fahrenheit: fahrenheit))")
                    .font(.system(size: 9)).foregroundStyle(Theme.tertiary).monospacedDigit().lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .help("\(s.place): \(WeatherCondition.text(for: s.now.code))")
    }

    var body: some View {
        if let s = module.snapshot {
            let cond = WeatherCondition(code: s.now.code)
            ViewThatFits(in: .vertical) {
                widgetBody(s, cond, showHiLo: true)
                widgetBody(s, cond, showHiLo: false)
            }
        } else {
            VStack(spacing: 6) {
                if module.errorText == nil { ProgressView().controlSize(.small) }
                else { Image(systemName: "cloud.slash.fill").font(.system(size: 16)).foregroundStyle(Theme.tertiary) }
                Text(module.errorText == nil ? "Loading…" : "Offline")
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary)
            }
            .help(module.errorText ?? "Loading the forecast")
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
    @AppStorage(prefKey("weather", "compact")) private var compact = false
    @AppStorage(prefKey("weather", "fillNotch")) private var fillNotch = false
    @AppStorage(prefKey("weather", "animateSky")) private var animateSky = true
    @AppStorage(prefKey("weather", "showInStrip")) private var showInStrip = false

    @State private var query = ""
    @State private var results: [WeatherAPI.Place] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var searchToken = 0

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
                    .accessibilityLabel("Use \(place.name)\(place.subtitle.map { ", \($0)" } ?? "")")
                }
            }
            Section("Units") {
                Picker("Units", selection: $fahrenheit) {
                    Text("°C · km/h").tag(false)
                    Text("°F · mph").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: fahrenheit) { module.updateLiveActivity() }
            }
            Section("Display") {
                Toggle("Compact height", isOn: $compact)
                    .onChange(of: compact) { ModuleRegistry.shared.objectWillChange.send() }
                Toggle("Fill the whole notch with the sky", isOn: $fillNotch)
                Toggle("Animated sky (clouds, rain, snow, stars)", isOn: $animateSky)
                Toggle("Show temperature in the collapsed notch", isOn: $showInStrip)
                    .onChange(of: showInStrip) { module.updateLiveActivity() }
                Text("Compact keeps temperature, condition, high/low, feels-like and the next hours. Full height adds humidity, wind, UV, pressure, sunrise, sunset and 7 days.")
                    .font(.caption).foregroundStyle(.secondary)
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
        searchToken += 1
        let token = searchToken
        Task {
            do {
                let found = try await WeatherAPI.searchPlaces(q)
                guard token == searchToken else { return }
                results = found
                if found.isEmpty { searchError = "No city found for \u{201C}\(q)\u{201D}." }
            } catch {
                guard token == searchToken else { return }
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
