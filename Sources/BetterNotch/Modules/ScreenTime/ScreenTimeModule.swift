import AppKit
import SwiftUI
import CoreGraphics

@MainActor
final class ScreenTimeModule: NotchModule, ObservableObject {
    let id = "screentime", title = "Screen Time", symbol = "hourglass", category = ModuleCategory.productivity
    let summary = "See where your time goes by app and category. Data stays on your Mac."
    let hasNotchTab = true
    @Published private(set) var totals: [String: Double] = [:]
    @Published private(set) var switches = 0
    @AppStorage(prefKey("screentime", "excluded")) private var excluded = ""
    @AppStorage(prefKey("screentime", "dayStart")) private var dayStart = 0
    @AppStorage(prefKey("screentime", "mapping")) private var mapping = ""
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var current = ""
    private var last = Date()
    private let categories: [String: String] = ["com.apple.Safari":"browser", "com.google.Chrome":"browser", "org.mozilla.firefox":"browser", "com.apple.mail":"communication", "com.apple.MobileSMS":"communication", "com.tinyspeck.slackmacgap":"communication", "com.apple.Music":"entertainment", "com.spotify.client":"entertainment", "com.apple.FinalCut":"productivity", "com.microsoft.VSCode":"dev", "com.apple.dt.Xcode":"dev"]
    private var file: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("BetterNotch/screentime/\(dayKey).json") }
    private var dayKey: String { let d = Calendar.current.date(byAdding: .hour, value: -dayStart, to: Date()) ?? Date(); return DateFormatter.localizedString(from: d, dateStyle: .short, timeStyle: .none) }
    func start() {
        load(); activate(NSWorkspace.shared.frontmostApplication)
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in Task { @MainActor in self?.activate(n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication) } }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
    }
    func stop() { timer?.invalidate(); timer = nil; if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }; observer = nil; save() }
    private func activate(_ app: NSRunningApplication?) { tick(); let next = app?.bundleIdentifier ?? "Unknown"; if next != current { if !current.isEmpty { switches += 1 }; current = next }; last = Date() }
    private func tick() { let now = Date(); let elapsed = now.timeIntervalSince(last); last = now; if CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) <= 120, !current.isEmpty, !excluded.split(separator: ",").map(String.init).contains(current) { totals[current, default: 0] += elapsed; save() } }
    private func load() { if let d = try? Data(contentsOf: file), let x = try? JSONDecoder().decode([String: Double].self, from: d) { totals = x } }
    private func save() { let url = file; let data = try? JSONEncoder().encode(totals); DispatchQueue.global(qos: .utility).async { try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true); if let data { try? data.write(to: url, options: .atomic) } } }
    private func category(_ bundle: String) -> String { mapping.split(separator: "\n").first(where: { $0.hasPrefix(bundle + "=") }).map { String($0.split(separator: "=").last ?? "other") } ?? categories[bundle] ?? (bundle.contains("Xcode") || bundle.contains("Code") ? "dev" : "other") }
    private var total: Double { totals.values.reduce(0,+) }
    private var categoryTotals: [String: Double] {
        var result: [String: Double] = [:]
        for (app, time) in totals { result[category(app), default: 0] += time }
        return result
    }
    func notchView() -> AnyView {
        AnyView(VStack(alignment: .leading, spacing: 9) {
            HStack { Text("Today").font(.headline); Spacer(); Text("\(Int(total/3600))h \(Int(total/60)%60)m · \(switches) switches").foregroundStyle(Theme.secondary) }
            HStack(spacing: 12) {
                ScreenTimeDonut(values: categoryTotals)
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(totals.sorted { $0.value > $1.value }.prefix(5), id: \.key) { app, time in
                        HStack { Image(systemName: "app.fill").foregroundStyle(Theme.accent); Text(app.components(separatedBy: ".").last ?? app).lineLimit(1); Spacer(); Text("\(Int(time/60))m").foregroundStyle(Theme.secondary) }.font(.system(size: 11))
                    }
                }
            }
            Spacer()
        }.padding(12).notchStyle())
    }
    func widgetView() -> AnyView? { AnyView(HStack { ScreenTimeDonut(values: categoryTotals); VStack(alignment: .leading) { Text("Screen time").font(.caption); Text("\(Int(total/3600))h \(Int(total/60)%60)m").font(.headline) } }.notchStyle()) }
    func settingsView() -> AnyView? { AnyView(Form { TextField("Excluded bundle IDs (comma-separated)", text: $excluded); Stepper("Day starts at \(dayStart):00", value: $dayStart, in: 0...12); TextField("Custom categories (bundle.id=category, one per line)", text: $mapping, axis: .vertical); Button("Reset today's data", role: .destructive) { self.totals = [:]; self.save() } }.formStyle(.grouped)) }
}
private struct ScreenTimeDonut: View { let values: [String: Double]; var body: some View { let sum = max(values.values.reduce(0,+),1); ZStack { Circle().stroke(Theme.card, lineWidth: 7); Circle().trim(from: 0, to: min(values.values.reduce(0,+)/sum,1)).stroke(Theme.accent, style: StrokeStyle(lineWidth: 7,lineCap: .round)).rotationEffect(.degrees(-90)); Image(systemName: "clock").font(.system(size: 12)) }.frame(width: 42,height: 42) } }
