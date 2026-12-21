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
    /// Insertion sequence per id; ties in priority go to the most recently inserted activity.
    private var sequence: [String: Int] = [:]
    private var nextSeq = 0
    private var purgeTimer: Timer?

    private init() {}

    /// Insert or replace a persistent activity.
    func set(_ a: LiveActivity) { store(a) }

    func remove(_ id: String) {
        guard activities[id] != nil else { return }
        activities[id] = nil
        sequence[id] = nil
        schedulePurge()
    }

    /// Show something briefly (HUD, device connected, task finished…).
    func flash(_ a: LiveActivity, seconds: TimeInterval = 2.5) {
        var a = a
        a.expires = Date().addingTimeInterval(max(0.1, seconds))
        if a.priority < 100 { a.priority = 100 }
        store(a)
    }

    var current: LiveActivity? {
        let now = Date()
        let candidates = activities.values.map {
            LiveActivityRanking.Candidate(id: $0.id, priority: $0.priority, expires: $0.expires, seq: sequence[$0.id] ?? 0)
        }
        return LiveActivityRanking.winner(candidates, now: now).flatMap { activities[$0] }
    }

    private func store(_ a: LiveActivity) {
        if activities[a.id] == nil || sequence[a.id] == nil {
            nextSeq += 1
            sequence[a.id] = nextSeq
        }
        activities[a.id] = a
        schedulePurge()
    }

    /// One-shot timer at the next expiry instead of polling twice a second forever.
    private func schedulePurge() {
        purgeTimer?.invalidate()
        purgeTimer = nil
        let now = Date()
        let candidates = activities.values.map { LiveActivityRanking.Candidate(id: $0.id, priority: $0.priority, expires: $0.expires, seq: 0) }
        guard let next = LiveActivityRanking.nextExpiry(candidates, now: now) else {
            if activities.values.contains(where: { ($0.expires ?? .distantFuture) <= now }) { purge() }
            return
        }
        let t = Timer(fire: next.addingTimeInterval(0.01), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.purge() }
        }
        RunLoop.main.add(t, forMode: .common)
        purgeTimer = t
    }

    private func purge() {
        let now = Date()
        let dead = activities.values.filter { ($0.expires ?? .distantFuture) <= now }.map(\.id)
        for id in dead { activities[id] = nil; sequence[id] = nil }
        schedulePurge()
    }
}
