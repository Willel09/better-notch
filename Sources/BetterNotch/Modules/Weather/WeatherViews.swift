import SwiftUI

enum WeatherFormat {
    static func temp(_ celsius: Double, fahrenheit: Bool) -> String {
        let v = fahrenheit ? celsius * 9 / 5 + 32 : celsius
        return "\(Int(v.rounded()))°"
    }

    /// "22°C" / "72°F".
    static func tempUnit(_ celsius: Double, fahrenheit: Bool) -> String {
        temp(celsius, fahrenheit: fahrenheit) + (fahrenheit ? "F" : "C")
    }

    static func wind(_ kmh: Double, fahrenheit: Bool) -> String {
        fahrenheit ? "\(Int((kmh * 0.621371).rounded())) mph" : "\(Int(kmh.rounded())) km/h"
    }

    /// Chance of rain for the current hour, falling back to today's maximum.
    static func rainNow(_ s: WeatherSnapshot) -> Int {
        s.hours.first?.rainChance ?? s.days.first?.rainChance ?? 0
    }
}

// MARK: - Notch tab

struct WeatherTabView: View {
    @ObservedObject var module: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false
    @AppStorage(prefKey("weather", "compact")) private var compact = false
    @AppStorage(prefKey("weather", "fillNotch")) private var fillNotch = true
    @AppStorage(prefKey("weather", "animateSky")) private var animateSky = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            Group {
                if let s = module.snapshot {
                    content(s)
                } else if let err = module.errorText {
                    VStack(spacing: 6) {
                        Image(systemName: "cloud.slash.fill").font(.system(size: 22)).foregroundStyle(Theme.blue)
                        Text("Weather unavailable").font(.system(size: 12, weight: .semibold))
                        Text(err).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                            .multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: 320)
                        NotchPillButton(title: "Try again", symbol: "arrow.clockwise") { module.refresh() }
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
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { background }
        .onChange(of: compact) { ModuleRegistry.shared.objectWillChange.send() }
        .contextMenu {
            Toggle("Compact height", isOn: $compact)
            Toggle("Sky fills the whole notch", isOn: $fillNotch)
            Toggle("Animated sky", isOn: $animateSky)
            Button("Refresh") { module.refresh() }
        }
    }

    // MARK: background

    @ViewBuilder private var background: some View {
        if let s = module.snapshot {
            let sky = WeatherSky(condition: WeatherCondition(code: s.now.code), isDay: s.now.isDay,
                                 sunProgress: s.now.sunProgress, animate: animateSky && !reduceMotion)
            if fillNotch {
                // The notch clips its content to the island shape, so the sky can overshoot every edge.
                sky.padding(.horizontal, -14).padding(.bottom, -14).padding(.top, -60)
            } else {
                sky.clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                    .padding(.top, 28)
            }
        }
    }

    // MARK: header

    private var header: some View {
        let s = module.snapshot
        return NotchHeader("Weather", subtitle: s?.place) {
            if let stale = module.staleText {
                Text(stale).font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            if module.refreshFailed {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9)).foregroundStyle(Theme.orange)
                    .notchHelp("Couldn't refresh. Showing the last forecast.")
                    .accessibilityLabel("Forecast may be out of date")
            }
            if let note = module.note {
                Image(systemName: "location.slash").font(.system(size: 9)).foregroundStyle(.white.opacity(0.7)).notchHelp(note)
                    .accessibilityLabel(note)
            }
        } trailing: {
            if let s {
                WeatherSunTime(symbol: "sunrise.fill", time: s.now.sunrise, label: "Sunrise")
                WeatherSunTime(symbol: "sunset.fill", time: s.now.sunset, label: "Sunset")
            }
            if module.isLoading {
                ProgressView().controlSize(.mini).frame(width: 22, height: 22)
            } else {
                NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh weather") { module.refresh() }
            }
        }
        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
    }

    // MARK: content

    private func content(_ s: WeatherSnapshot) -> some View {
        let cond = WeatherCondition(code: s.now.code)
        return VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(alignment: .center, spacing: 12) {
                current(s, cond)
                Spacer(minLength: 8)
                stats(s)
            }
            if !compact { WeatherSectionTitle(text: "Hourly") }
            WeatherHourRow(hours: Array(s.hours.prefix(12)), fahrenheit: fahrenheit)
            if !compact {
                WeatherSectionTitle(text: "7-Day Forecast")
                HStack(spacing: 0) {
                    ForEach(Array(s.days.prefix(7).enumerated()), id: \.element.id) { i, d in
                        WeatherDayCell(day: d, today: i == 0, fahrenheit: fahrenheit)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
    }

    private func current(_ s: WeatherSnapshot, _ cond: WeatherCondition) -> some View {
        HStack(alignment: .center, spacing: 10) {
            WeatherBigIcon(symbol: cond.symbol(isDay: s.now.isDay), size: compact ? 30 : 38)
            VStack(alignment: .leading, spacing: 1) {
                Text(WeatherFormat.tempUnit(s.now.temperature, fahrenheit: fahrenheit))
                    .font(.system(size: compact ? 24 : 30, weight: .bold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text(WeatherCondition.text(for: s.now.code))
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                Text(hiLo(s))
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(0.75)).monospacedDigit().lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func hiLo(_ s: WeatherSnapshot) -> String {
        var parts: [String] = []
        if let d = s.days.first {
            parts.append("H: \(WeatherFormat.tempUnit(d.high, fahrenheit: fahrenheit))  L: \(WeatherFormat.tempUnit(d.low, fahrenheit: fahrenheit))")
        }
        parts.append("Feels \(WeatherFormat.temp(s.now.feelsLike, fahrenheit: fahrenheit))")
        return parts.joined(separator: "  ·  ")
    }

    private func stats(_ s: WeatherSnapshot) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
            WeatherStat(symbol: "wind", value: WeatherFormat.wind(s.now.windKmh, fahrenheit: fahrenheit), label: "Wind")
            WeatherStat(symbol: "drop.fill", value: "\(WeatherFormat.rainNow(s))%", label: "Chance of rain")
            WeatherStat(symbol: "humidity.fill", value: "\(Int(s.now.humidity.rounded()))%", label: "Humidity")
        }
        .notchHelp("UV index \(Int(s.now.uv.rounded())) · Pressure \(Int(s.now.pressureHpa.rounded())) hPa")
    }
}

private struct WeatherSectionTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
            .accessibilityAddTraits(.isHeader)
    }
}

private struct WeatherSunTime: View {
    let symbol: String
    let time: String
    let label: String
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).symbolRenderingMode(.hierarchical)
            Text(time).font(.system(size: 10, weight: .semibold)).monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(time)")
        .notchHelp(label)
    }
}

/// White weather glyph with a soft glow, like a sun drawn on the sky.
struct WeatherBigIcon: View {
    let symbol: String
    var size: CGFloat = 38
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.white)
            .shadow(color: .white.opacity(0.35), radius: 6)
            .accessibilityHidden(true)
    }
}

private struct WeatherStat: View {
    let symbol: String
    let value: String
    let label: String
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).frame(width: 13)
                .foregroundStyle(.white.opacity(0.85))
            Text(value).font(.system(size: 11, weight: .bold)).monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(value)")
    }
}

private struct WeatherHourRow: View {
    let hours: [WeatherSnapshot.Hour]
    let fahrenheit: Bool
    var body: some View {
        GeometryReader { g in
            let count = max(3, min(hours.count, Int(g.size.width / 40)))
            HStack(spacing: 0) {
                ForEach(Array(hours.prefix(count).enumerated()), id: \.element.id) { i, h in
                    WeatherHourCell(hour: h, now: i == 0, fahrenheit: fahrenheit)
                }
            }
        }
        .frame(height: 48)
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
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(now ? 1 : 0.75)).lineLimit(1)
            Image(systemName: WeatherCondition(code: hour.code).symbol(isDay: hour.isDay))
                .font(.system(size: 12)).symbolRenderingMode(.multicolor).frame(height: 14)
            Text(WeatherFormat.tempUnit(hour.temperature, fahrenheit: fahrenheit))
                .font(.system(size: 10, weight: .bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            Text(hour.rainChance.map { $0 >= 10 ? "\($0)%" : " " } ?? " ")
                .font(.system(size: 7, weight: .bold)).foregroundStyle(Color(red: 0.75, green: 0.9, blue: 1)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(hover ? 0.14 : 0)))
        .onHover { hover = $0 }
        .notchHelp("\(hour.label): \(WeatherCondition.text(for: hour.code))\(hour.rainChance.map { ", \($0)% rain" } ?? "")")
        .accessibilityElement(children: .combine)
    }
}

private struct WeatherDayCell: View {
    let day: WeatherSnapshot.Day
    let today: Bool
    let fahrenheit: Bool
    @State private var hover = false
    var body: some View {
        VStack(spacing: 2) {
            Text(today ? "Today" : day.weekday.capitalized.replacingOccurrences(of: ".", with: ""))
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(today ? 1 : 0.75)).lineLimit(1)
            HStack(spacing: 4) {
                Image(systemName: WeatherCondition(code: day.code).symbol(isDay: true))
                    .font(.system(size: 11)).symbolRenderingMode(.multicolor)
                Text(WeatherFormat.temp(day.high, fahrenheit: fahrenheit))
                    .font(.system(size: 10, weight: .bold)).monospacedDigit().lineLimit(1).fixedSize()
                Text(WeatherFormat.temp(day.low, fahrenheit: fahrenheit))
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.65)).monospacedDigit().lineLimit(1).fixedSize()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(hover ? 0.14 : 0)))
        .onHover { hover = $0 }
        .notchHelp("\(WeatherCondition.text(for: day.code))\(day.rainChance.map { ", \($0)% chance of rain" } ?? "")")
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Dashboard widget

/// Dashboard card: big glyph and temperature with the city, plus wind / rain / humidity.
struct WeatherWidgetView: View {
    @ObservedObject var module: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false

    var body: some View {
        if let s = module.snapshot {
            let cond = WeatherCondition(code: s.now.code)
            ViewThatFits(in: .horizontal) {
                wide(s, cond)
                narrow(s, cond)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { Notch.open(tab: "weather") }
            .notchHelp("\(s.place): \(WeatherCondition.text(for: s.now.code)). Click for the forecast.")
        } else {
            VStack(spacing: 6) {
                if module.errorText == nil { ProgressView().controlSize(.small) }
                else { Image(systemName: "cloud.slash.fill").font(.system(size: 16)).foregroundStyle(Theme.tertiary) }
                Text(module.errorText == nil ? "Loading…" : "Offline")
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary)
                if module.errorText != nil {
                    Button("Retry") { module.refresh() }.buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.blue)
                }
            }
            .notchHelp(module.errorText ?? "Loading the forecast")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func main(_ s: WeatherSnapshot, _ cond: WeatherCondition, icon: CGFloat) -> some View {
        HStack(spacing: 8) {
            Image(systemName: cond.symbol(isDay: s.now.isDay))
                .font(.system(size: icon)).symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(WeatherFormat.tempUnit(s.now.temperature, fahrenheit: fahrenheit))
                    .font(.system(size: 21, weight: .bold)).monospacedDigit().lineLimit(1)
                Text(s.place).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                Text(module.staleText ?? WeatherCondition.text(for: s.now.code)).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }
    }

    private func stats(_ s: WeatherSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            row("wind", WeatherFormat.wind(s.now.windKmh, fahrenheit: fahrenheit), Theme.secondary)
            row("drop.fill", "\(WeatherFormat.rainNow(s))%", Theme.blue)
            row("humidity.fill", "\(Int(s.now.humidity.rounded()))%", Color(red: 0.55, green: 0.8, blue: 1))
        }
    }

    private func row(_ symbol: String, _ value: String, _ tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(tint).frame(width: 12)
            Text(value).font(.system(size: 11, weight: .bold)).monospacedDigit().lineLimit(1).fixedSize()
        }
    }

    private func wide(_ s: WeatherSnapshot, _ cond: WeatherCondition) -> some View {
        HStack(spacing: 12) {
            main(s, cond, icon: 34).fixedSize()
            stats(s).fixedSize()
        }
    }

    private func narrow(_ s: WeatherSnapshot, _ cond: WeatherCondition) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            main(s, cond, icon: 26)
            HStack(spacing: 8) {
                row("wind", WeatherFormat.wind(s.now.windKmh, fahrenheit: fahrenheit), Theme.secondary)
                row("drop.fill", "\(WeatherFormat.rainNow(s))%", Theme.blue)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
    @AppStorage(prefKey("weather", "fillNotch")) private var fillNotch = true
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
                Text("Compact keeps temperature, condition, wind, rain, humidity and the next hours. Full height adds the 7-day forecast. Sunrise and sunset sit in the header; hover the stats for UV and pressure.")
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
