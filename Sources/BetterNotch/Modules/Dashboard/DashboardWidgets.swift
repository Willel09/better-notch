import AppKit
import EventKit
import SwiftUI

// MARK: - Shared environment

private struct DashWidgetTitledKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True when the Dashboard already draws a title row (icon + name) above a feature widget,
    /// so a module's `widgetView()` can skip its own heading.
    var dashboardTitlesWidget: Bool {
        get { self[DashWidgetTitledKey.self] }
        set { self[DashWidgetTitledKey.self] = newValue }
    }
}

// MARK: - Today's event count

/// Counts today's calendar events for the date card ("Today • 4 events"). EventKit runs off the main thread.
@MainActor
final class DashAgenda: ObservableObject {
    static let shared = DashAgenda()
    /// nil = no calendar access (the card then hides the count).
    @Published private(set) var todayCount: Int?
    @Published private(set) var remaining: Int = 0
    /// Today's events that have not ended yet, soonest first.
    @Published private(set) var upcoming: [DashEvent] = []
    private var running = false
    private var pending = false
    private var lastRefresh: Date?
    private static let minInterval: TimeInterval = 5 * 60

    /// `force` (calendar changed, card appeared) skips the five-minute throttle.
    func refresh(force: Bool = false) {
        guard Permissions.isGranted(.calendars) else { todayCount = nil; return }
        if !force, let last = lastRefresh, Date().timeIntervalSince(last) < Self.minInterval { return }
        guard !running else { if force { pending = true }; return }
        running = true
        lastRefresh = Date()
        // Same calendars the Calendar module shows (its saved selection; none saved = all).
        let selection: Set<String>? = {
            guard let s = UserDefaults.standard.string(forKey: prefKey("calendar", "selectedCalendars")),
                  let d = s.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(Set<String>.self, from: d)
        }()
        nonisolated(unsafe) let store = Permissions.eventStore
        DispatchQueue.global(qos: .utility).async {
            let cal = Calendar.current
            let now = Date()
            let start = cal.startOfDay(for: now)
            let end = cal.date(byAdding: .day, value: 1, to: start) ?? now.addingTimeInterval(86400)
            var calendars: [EKCalendar]? = nil
            if let selection {
                calendars = store.calendars(for: .event).filter { selection.contains($0.calendarIdentifier) }
            }
            var events: [EKEvent] = []
            if calendars.map({ !$0.isEmpty }) ?? true {
                events = store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: calendars))
                    .filter { e in
                        guard e.status != .canceled else { return false }
                        let me = e.attendees?.first { $0.isCurrentUser }
                        return me?.participantStatus != .declined
                    }
            }
            let total = events.count
            let open = events.filter { $0.endDate > now }.sorted { $0.startDate < $1.startDate }
            let left = open.count
            let list = open.prefix(6).map { e -> DashEvent in
                let c = NSColor(cgColor: e.calendar.cgColor)?.usingColorSpace(.sRGB)
                return DashEvent(id: (e.calendarItemIdentifier) + "\(e.startDate.timeIntervalSince1970)", title: e.title ?? "Event",
                                 start: e.startDate, end: e.endDate, allDay: e.isAllDay, location: e.location,
                                 rgb: [Double(c?.redComponent ?? 0.04), Double(c?.greenComponent ?? 0.52), Double(c?.blueComponent ?? 1)])
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.todayCount = total
                    self.remaining = left
                    self.upcoming = Array(list)
                    self.running = false
                    if self.pending { self.pending = false; self.refresh(force: true) }
                }
            }
        }
    }
}

struct DashEvent: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let location: String?
    let rgb: [Double]
    var color: Color { Color(red: rgb[0], green: rgb[1], blue: rgb[2]) }
}

// MARK: - Today's events card

/// Built-in agenda: the next events today with time range and calendar colour.
struct DashEventsCard: View {
    @ObservedObject private var agenda = DashAgenda.shared
    @ObservedObject private var registry = ModuleRegistry.shared

    var body: some View {
        Group {
            if agenda.todayCount == nil {
                DashEmptyLine(symbol: "lock", text: "Calendar access needed") { Permissions.request(.calendars) }
            } else if agenda.upcoming.isEmpty {
                DashEmptyLine(symbol: "calendar", text: (agenda.todayCount ?? 0) > 0 ? "Nothing else today" : "No events today")
            } else {
                GeometryReader { g in
                    let fit = max(1, Int((g.size.height + 8) / 38))
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(agenda.upcoming.prefix(fit)) { e in row(e) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
        }
        .onAppear { agenda.refresh() }
    }

    private func row(_ e: DashEvent) -> some View {
        Button { if registry.isEnabled("calendar") { Notch.open(tab: "calendar") } } label: {
            HStack(spacing: 9) {
                Image(systemName: "calendar").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(e.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    Text(e.allDay ? "All day" : "\(e.start.bnFormatted(.dateTime.hour().minute())) - \(e.end.bnFormatted(.dateTime.hour().minute()))")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary).monospacedDigit().lineLimit(1)
                }
                Spacer(minLength: 4)
                Circle().fill(e.color).frame(width: 7, height: 7)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([e.title, e.location].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

/// Compact centred one-line empty state.
struct DashEmptyLine: View {
    let symbol: String
    let text: String
    var action: (() -> Void)? = nil
    var body: some View {
        let label = HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(Theme.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        if let action {
            Button(action: action) { label.contentShape(Rectangle()) }.buttonStyle(.plain)
        } else {
            label
        }
    }
}

// MARK: - Date & clock card

struct DashDateCard: View {
    let wide: Bool
    @ObservedObject private var agenda = DashAgenda.shared
    @ObservedObject private var registry = ModuleRegistry.shared

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { ctx in
            if wide {
                HStack(spacing: 14) {
                    card(ctx.date)
                    VStack(spacing: 7) { DashProgressBars(now: ctx.date) }
                        .frame(maxWidth: 170)
                }
            } else {
                card(ctx.date)
            }
        }
        .onAppear { agenda.refresh() }
    }

    private var weather: WeatherModule? {
        registry.isEnabled("weather") ? registry.module("weather") as? WeatherModule : nil
    }

    private var city: String {
        if let p = weather?.snapshot?.place, !p.isEmpty { return p }
        let id = TimeZone.current.identifier
        return (id.split(separator: "/").last.map(String.init) ?? id).replacingOccurrences(of: "_", with: " ")
    }

    private func card(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: -1) {
                    Text(now.bnFormatted(.dateTime.weekday(.wide)).uppercased())
                        .font(.system(size: 9, weight: .bold)).tracking(0.4)
                        .foregroundStyle(Theme.blue).lineLimit(1)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(now.bnFormatted(.dateTime.day())).font(.system(size: 22, weight: .bold)).monospacedDigit()
                        Text(now.bnFormatted(.dateTime.month(.abbreviated))).font(.system(size: 12, weight: .bold))
                    }
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 0) {
                    Text(now.bnFormatted(.dateTime.hour().minute()))
                        .font(.system(size: 17, weight: .bold)).monospacedDigit().lineLimit(1)
                    Text(city).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary)
                        .lineLimit(1).truncationMode(.tail).help(city)
                }
            }
            Spacer(minLength: 3)
            if let w = weather { DashDateWeatherLine(weather: w) }
            Spacer(minLength: 3)
            todayLine
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var todayLine: some View {
        let line = HStack(spacing: 4) {
            Text("Today").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.blue)
            if let n = agenda.todayCount {
                Text("•").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.tertiary)
                Text(n == 1 ? "1 event" : "\(n) events").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        if registry.isEnabled("calendar") {
            Button { Notch.open(tab: "calendar") } label: { line.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(agenda.todayCount.map { "\($0) today, \(agenda.remaining) still to come. Open Calendar." } ?? "Open Calendar")
        } else {
            line
        }
    }
}

private struct DashDateWeatherLine: View {
    @ObservedObject var weather: WeatherModule
    @AppStorage(prefKey("weather", "fahrenheit")) private var fahrenheit = false

    var body: some View {
        if let s = weather.snapshot {
            HStack(spacing: 5) {
                Image(systemName: WeatherCondition(code: s.now.code).symbol(isDay: s.now.isDay))
                    .font(.system(size: 12)).symbolRenderingMode(.multicolor)
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(WeatherFormat.tempUnit(s.now.temperature, fahrenheit: fahrenheit)) \(WeatherCondition.text(for: s.now.code))")
                        .font(.system(size: 10, weight: .semibold)).lineLimit(1)
                    if let d = s.days.first {
                        Text("H: \(WeatherFormat.tempUnit(d.high, fahrenheit: fahrenheit))  L: \(WeatherFormat.tempUnit(d.low, fahrenheit: fahrenheit))")
                            .font(.system(size: 8.5, weight: .medium)).foregroundStyle(Theme.secondary).monospacedDigit().lineLimit(1)
                    }
                }
                Button { weather.refresh() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.tertiary)
                        .rotationEffect(.degrees(weather.isLoading ? 180 : 0))
                }
                .buttonStyle(.plain)
                .disabled(weather.isLoading)
                .help("Refresh weather")
                .accessibilityLabel("Refresh weather")
                Spacer(minLength: 0)
            }
        }
    }
}

/// Day / week / year bars used by the wide date card.
struct DashProgressBars: View {
    let now: Date
    var body: some View {
        let p = Self.progress(now)
        row("Day", p.0)
        row("Week", p.1)
        row("Year", p.2)
    }

    private func row(_ label: String, _ v: Double) -> some View {
        HStack(spacing: 5) {
            Text(label).font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.tertiary).frame(width: 26, alignment: .leading)
            NotchBar(value: v, tint: Theme.blue, height: 3)
            Text("\(Int(v * 100))%").font(.system(size: 8, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.secondary)
                .frame(width: 24, alignment: .trailing)
        }
    }

    static func progress(_ now: Date) -> (Double, Double, Double) {
        let cal = Calendar.current
        func frac(_ c: Calendar.Component) -> Double {
            guard let iv = cal.dateInterval(of: c, for: now) else { return 0 }
            return now.timeIntervalSince(iv.start) / iv.duration
        }
        return (frac(.day), frac(.weekOfYear), frac(.year))
    }
}

// MARK: - Day progress

/// Working-day countdown: "Starts in 2h 11m" before, "4h 52m left" during, a blue bar and a small tip.
struct DashDayProgress: View {
    @ObservedObject var module: DashboardModule

    private static let tips = [
        "Eyes need a break too. Look at something far away.",
        "One task at a time.",
        "Stand up and stretch for a minute.",
        "Have a glass of water.",
        "Close what you are done with.",
        "Breathe out slowly, twice.",
        "Small steps still move you forward.",
        "Write down the next step before you stop.",
    ]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let s = state(ctx.date)
            VStack(alignment: .leading, spacing: 3) {
                if let caption = s.caption {
                    Text(caption).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(s.big).font(.system(size: 18, weight: .bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    if let suffix = s.suffix {
                        Text(suffix).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
                    }
                }
                if s.showBar { NotchBar(value: s.fraction, tint: Theme.blue, height: 4).padding(.vertical, 2) }
                Spacer(minLength: 0)
                Text("— \(Self.tips[(Calendar.current.component(.hour, from: ctx.date)) % Self.tips.count]) —")
                    .font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityElement(children: .combine)
        }
    }

    private struct State {
        var caption: String?
        var big: String
        var suffix: String?
        var fraction: Double
        var showBar: Bool
    }

    private func state(_ now: Date) -> State {
        let start = DashDayProgress.clock(module.workStart, on: now)
        var end = DashDayProgress.clock(module.workEnd, on: now)
        let cal = Calendar.current
        if end <= start { end = cal.date(byAdding: .day, value: 1, to: end) ?? end }
        if now < start {
            return State(caption: "Starts in", big: Self.duration(start.timeIntervalSince(now)), suffix: nil, fraction: 0, showBar: false)
        }
        if now >= end {
            return State(caption: "Workday", big: "Done", suffix: "for today", fraction: 1, showBar: true)
        }
        let f = now.timeIntervalSince(start) / end.timeIntervalSince(start)
        return State(caption: nil, big: Self.duration(end.timeIntervalSince(now)), suffix: "left", fraction: f, showBar: true)
    }

    /// Wall-clock time `minutes` after midnight on `day`'s date (DST-safe: 09:00 stays 09:00).
    static func clock(_ minutes: Int, on day: Date) -> Date {
        let m = ((minutes % 1440) + 1440) % 1440
        return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: day) ?? day
    }

    static func duration(_ t: TimeInterval) -> String {
        let m = max(0, Int((t / 60).rounded(.up)))
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }

    static func hoursLabel(_ start: Int, _ end: Int) -> String {
        func f(_ m: Int) -> String { String(format: "%d:%02d", m / 60, m % 60) }
        return "\(f(start)) - \(f(end))"
    }
}

// MARK: - Calculator

struct DashCalculator: View {
    @State private var input = ""
    @State private var copied = false
    @FocusState private var focused: Bool

    var body: some View {
        let result = DashCalc.evaluate(input)
        VStack(spacing: 2) {
            Spacer(minLength: 0)
            if input.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("ƒ(x)").font(.system(size: 20, weight: .regular, design: .serif)).italic().foregroundStyle(Theme.tertiary)
                Text("Quick calculations").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1)
            } else {
                Text(result.map { "= \(DashCalc.format($0))" } ?? "…")
                    .font(.system(size: 18, weight: .bold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                    .foregroundStyle(result == nil ? Theme.tertiary : .white)
                    .textSelection(.enabled)
                Text(copied ? "Copied" : (result == nil ? "Keep typing" : "Return copies the result"))
                    .font(.system(size: 9, weight: .medium)).foregroundStyle(copied ? Theme.green : Theme.tertiary)
            }
            TextField("Type to calculate", text: $input)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .multilineTextAlignment(.center)
                .focused($focused)
                .padding(.horizontal, 6).frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(focused ? Theme.card : .clear))
                .onSubmit {
                    guard let r = result else { NSSound.beep(); return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(DashCalc.format(r), forType: .string)
                    copied = true
                }
                .onChange(of: input) { copied = false }
                .onExitCommand { input = "" }
                .accessibilityLabel("Calculator input")
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }
}

/// Small arithmetic parser: + − × ÷ ^ %, parentheses, sqrt sin cos tan log ln abs round, pi and e.
enum DashCalc {
    static func evaluate(_ text: String) -> Double? {
        var p = Parser(text)
        guard let v = p.expression(), p.atEnd, v.isFinite else { return nil }
        return v
    }

    static func format(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
        return String(format: "%.10g", v)
    }

    private struct Parser {
        let chars: [Character]
        var i = 0
        init(_ s: String) {
            chars = Array(s.lowercased()
                .replacingOccurrences(of: "×", with: "*").replacingOccurrences(of: "÷", with: "/")
                .replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: ",", with: ".")
                .filter { !$0.isWhitespace })
        }
        var atEnd: Bool { i >= chars.count }
        private var peek: Character? { i < chars.count ? chars[i] : nil }

        mutating func expression() -> Double? {
            guard var v = term() else { return nil }
            while let c = peek, c == "+" || c == "-" {
                i += 1
                guard let r = term() else { return nil }
                v = c == "+" ? v + r : v - r
            }
            return v
        }

        mutating func term() -> Double? {
            guard var v = power() else { return nil }
            while let c = peek, c == "*" || c == "/" || c == "%" || c == "(" || c.isLetter {
                if c == "(" || c.isLetter {
                    // Implicit multiplication: 2(3+1), 2pi.
                    guard let r = power() else { return nil }
                    v *= r
                    continue
                }
                i += 1
                if c == "%" && (peek == nil || peek == "+" || peek == "-" || peek == ")" || peek == "*" || peek == "/") {
                    v /= 100
                    continue
                }
                guard let r = power() else { return nil }
                if c == "*" { v *= r } else if c == "/" { v /= r } else { v = v.truncatingRemainder(dividingBy: r) }
            }
            return v
        }

        mutating func power() -> Double? {
            guard let base = unary() else { return nil }
            if peek == "^" {
                i += 1
                guard let e = power() else { return nil }
                return pow(base, e)
            }
            return base
        }

        mutating func unary() -> Double? {
            if peek == "-" { i += 1; return unary().map { -$0 } }
            if peek == "+" { i += 1; return unary() }
            return primary()
        }

        mutating func primary() -> Double? {
            guard let c = peek else { return nil }
            if c == "(" {
                i += 1
                let v = expression()
                if peek == ")" { i += 1 }
                return v
            }
            if c.isNumber || c == "." {
                var s = ""
                while let d = peek, d.isNumber || d == "." { s.append(d); i += 1 }
                return Double(s)
            }
            if c.isLetter {
                var name = ""
                while let d = peek, d.isLetter { name.append(d); i += 1 }
                switch name {
                case "pi": return .pi
                case "e": return M_E
                default:
                    guard let arg = unary() else { return nil }
                    switch name {
                    case "sqrt": return arg.squareRoot()
                    case "sin": return sin(arg)
                    case "cos": return cos(arg)
                    case "tan": return tan(arg)
                    case "log": return log10(arg)
                    case "ln": return log(arg)
                    case "abs": return abs(arg)
                    case "round": return arg.rounded()
                    default: return nil
                    }
                }
            }
            return nil
        }
    }
}

// MARK: - Quote card

/// Blue gradient card with a rotating quote (every five minutes) and a manual refresh.
struct DashQuoteCard: View {
    @ObservedObject var module: DashboardModule
    let wide: Bool
    @State private var manual = 0
    private static let period = 5

    var body: some View {
        TimelineView(.periodic(from: .now, by: 20)) { ctx in
            let cal = Calendar.current
            let minutes = cal.component(.hour, from: ctx.date) * 60 + cal.component(.minute, from: ctx.date)
            let q = MXQuotes.quote(offset: minutes / Self.period + manual, includeBuiltIn: module.quotesBuiltIn)
            let next = Self.period - minutes % Self.period
            VStack(alignment: .trailing, spacing: 3) {
                Text(q.text)
                    .font(.system(size: wide ? 13 : 12, weight: .bold))
                    .multilineTextAlignment(.trailing)
                    .lineLimit(wide ? 3 : 4).minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                if !q.author.isEmpty {
                    Text("— \(q.author)").font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                Spacer(minLength: 0)
                HStack {
                    Text("Next in \(next) min").font(.system(size: 8.5, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                    Spacer(minLength: 0)
                    Button { withAnimation(.easeInOut(duration: 0.2)) { manual += 1 } } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .bold))
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Color.black.opacity(0.4)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next quote")
                    .help("Next quote")
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.30, blue: 0.55), Color(red: 0.05, green: 0.09, blue: 0.20)],
                                         startPoint: .topTrailing, endPoint: .bottomLeading))
            )
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
            .contentShape(Rectangle())
            .contextMenu {
                Button("Copy quote") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(q.author.isEmpty ? q.text : "\(q.text) — \(q.author)", forType: .string)
                }
            }
        }
    }
}
