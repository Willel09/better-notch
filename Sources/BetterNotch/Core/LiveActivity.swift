import SwiftUI

/// Content shown beside the physical notch while it is collapsed
/// (now playing, timer, download, battery of a just-connected device, HUD …).
struct LiveActivity: Identifiable {
    let id: String
    /// Higher wins when several activities want the strip. Transient ones (HUD, banners) use 100+.
    var priority: Int = 0
    /// Left of the notch (≈ 28pt tall, keep it to an icon / artwork).
    var leading: AnyView
    /// Right of the notch (text, waveform, progress).
    var trailing: AnyView
    /// Optional extra row under the notch (widens the collapsed island). Keep ≤ 30pt tall.
    var below: AnyView? = nil
    var expires: Date? = nil
}

@MainActor
final class LiveActivityCenter: ObservableObject {
    static let shared = LiveActivityCenter()
    @Published private(set) var activities: [String: LiveActivity] = [:]
    private var timer: Timer?

    private init() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.purge() }
        }
    }

    /// Insert or replace a persistent activity.
    func set(_ a: LiveActivity) { activities[a.id] = a }

    func remove(_ id: String) { activities[id] = nil }

    /// Show something briefly (HUD, device connected, task finished…).
    func flash(_ a: LiveActivity, seconds: TimeInterval = 2.5) {
        var a = a
        a.expires = Date().addingTimeInterval(seconds)
        if a.priority < 100 { a.priority = 100 }
        activities[a.id] = a
    }

    var current: LiveActivity? {
        activities.values
            .filter { $0.expires.map { $0 > Date() } ?? true }
            .max { $0.priority < $1.priority }
    }

    private func purge() {
        let now = Date()
        let dead = activities.values.filter { ($0.expires ?? .distantFuture) <= now }.map(\.id)
        if !dead.isEmpty { dead.forEach { activities[$0] = nil } }
    }
}
