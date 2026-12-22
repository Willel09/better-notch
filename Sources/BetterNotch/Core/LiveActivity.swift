import SwiftUI

/// Content shown beside the physical notch while it is collapsed
/// (now playing, timer, download, battery of a just-connected device, HUD …).
struct LiveActivity: Identifiable {
    let id: String
    /// Higher wins when several activities want the strip. Transient ones (HUD, banners) use 100+.
    var priority: Int = 0
    /// Left of the notch (≈ 20pt rounded icon / artwork, ≤ 78pt wide).
    var leading: AnyView
    /// Right of the notch (short value, waveform, progress; ≤ 78pt wide).
    var trailing: AnyView
    /// Optional extra row under the notch (widens the collapsed island). Keep ≤ 30pt tall.
    var below: AnyView? = nil
    var expires: Date? = nil
    /// Optional inline controls shown instead of `trailing` while the pointer rests on the right
    /// side of the collapsed strip (≤ 100pt wide, e.g. waveform + prev / play / next).
    /// While they are shown, hovering that side does not open the notch.
    var hoverTrailing: AnyView? = nil
    /// Name/description/icon for the Live Activities manager. Defaults to the owning module
    /// (matched by the id prefix before the first ".").
    var title: String? = nil
    var subtitle: String? = nil
    var symbol: String? = nil
    /// Optional content fingerprint (e.g. "\(title)|\(isPlaying)|\(minutesLeft)"). When a `set()`
    /// repeats the same id with an equal non-nil signature and equal metadata, nothing is published.
    /// Leave nil if the views change on their own schedule (they are then always refreshed).
    var signature: String? = nil

    /// Same id, metadata and (non-nil) signature: re-setting it would change nothing visible.
    func isSameContent(as o: LiveActivity) -> Bool {
        guard let s = signature, s == o.signature else { return false }
        return id == o.id && priority == o.priority && expires == o.expires && title == o.title && subtitle == o.subtitle
            && symbol == o.symbol && (below == nil) == (o.below == nil) && (hoverTrailing == nil) == (o.hoverTrailing == nil)
    }
}

@MainActor
final class LiveActivityCenter: ObservableObject {
    static let shared = LiveActivityCenter()
    @Published private(set) var activities: [String: LiveActivity] = [:]
    /// Activity the user pinned to the strip ("Focus"). Transient flashes still show briefly on top.
    @Published private(set) var focusedID: String? = UserDefaults.standard.string(forKey: LiveActivityCenter.focusKey)
    /// Seconds between rotating persistent activities; 0 = off (highest priority wins).
    @Published private(set) var rotationSeconds: Double = UserDefaults.standard.double(forKey: LiveActivityCenter.rotationKey)
    /// Advances on every rotation step.
    @Published private var rotationTick = 0

    static let focusKey = "core.liveActivities.focus"
    static let rotationKey = "core.liveActivities.rotation"
    static let rotationChoices: [Double] = [0, 3, 5, 10, 15, 30, 60]

    /// Insertion sequence per id; ties in priority go to the most recently inserted activity.
    private var sequence: [String: Int] = [:]
    private var nextSeq = 0
    private var purgeTimer: Timer?
    private var rotationTimer: Timer?
    private var lastHadPersistent = false

    private init() {}

    /// Insert or replace a persistent activity.
    func set(_ a: LiveActivity) {
        if let old = activities[a.id], old.isSameContent(as: a) { return }
        store(a)
    }

    /// The focus that actually applies: the Live Activities feature is installed and the activity is running.
    var effectiveFocusID: String? {
        guard let f = focusedID, let a = activities[f], a.expires == nil,
              ModuleRegistry.shared.isEnabled("liveactivities") else { return nil }
        return f
    }

    /// A focus was chosen but its activity is not running right now.
    var focusIsStale: Bool { focusedID != nil && effectiveFocusID == nil }

    func remove(_ id: String) {
        guard activities[id] != nil else { return }
        activities[id] = nil
        sequence[id] = nil
        schedulePurge()
        updateRotationTimer()
    }

    /// Show something briefly (HUD, device connected, task finished…).
    func flash(_ a: LiveActivity, seconds: TimeInterval = 2.5) {
        var a = a
        a.expires = Date().addingTimeInterval(max(0.1, seconds))
        if a.priority < 100 { a.priority = 100 }
        store(a)
    }

    // MARK: user choices (Live Activities manager)

    func focus(_ id: String?) {
        focusedID = id
        if let id { UserDefaults.standard.set(id, forKey: Self.focusKey) } else { UserDefaults.standard.removeObject(forKey: Self.focusKey) }
        updateRotationTimer()
    }

    func setRotation(_ seconds: Double) {
        rotationSeconds = max(0, seconds)
        UserDefaults.standard.set(rotationSeconds, forKey: Self.rotationKey)
        rotationTick = 0
        updateRotationTimer()
    }

    /// Persistent (non-expiring) activities in a stable display order: priority, then age.
    var persistent: [LiveActivity] {
        let now = Date()
        return activities.values
            .filter { $0.expires.map { $0 > now } ?? true }
            .filter { $0.expires == nil }
            .sorted { ($0.priority, -(sequence[$0.id] ?? 0)) > ($1.priority, -(sequence[$1.id] ?? 0)) }
    }

    /// What the collapsed strip shows right now.
    var current: LiveActivity? {
        let now = Date()
        let candidates = activities.values.map {
            LiveActivityRanking.Candidate(id: $0.id, priority: $0.priority, expires: $0.expires, seq: sequence[$0.id] ?? 0)
        }
        guard let winnerID = LiveActivityRanking.winner(candidates, now: now), let winner = activities[winnerID] else { return nil }
        // Brief flashes (volume HUD, "connected", "done") always get their moment.
        if winner.expires != nil { return winner }
        if let f = effectiveFocusID, let a = activities[f] { return a }
        let list = persistent
        if rotationSeconds > 0, list.count > 1 { return list[rotationTick % list.count] }
        return winner
    }

    // MARK: display metadata

    func title(_ a: LiveActivity) -> String { a.title ?? owner(a)?.title ?? a.id.capitalized }
    func symbol(_ a: LiveActivity) -> String { a.symbol ?? owner(a)?.symbol ?? "bolt.fill" }
    func ownerID(_ a: LiveActivity) -> String? { owner(a)?.id }

    private func owner(_ a: LiveActivity) -> NotchModule? {
        let prefix = a.id.split(separator: ".").first.map(String.init) ?? a.id
        return ModuleRegistry.shared.module(prefix) ?? ModuleRegistry.shared.module(a.id)
    }

    // MARK: storage

    private func store(_ a: LiveActivity) {
        if activities[a.id] == nil || sequence[a.id] == nil {
            nextSeq += 1
            sequence[a.id] = nextSeq
        }
        activities[a.id] = a
        schedulePurge()
        updateRotationTimer()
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
        updateRotationTimer()
    }

    /// Lets the Live Activities tab hide/show itself when nothing persistent is running.
    private func noteContentChange() {
        let has = !persistent.isEmpty
        guard has != lastHadPersistent else { return }
        lastHadPersistent = has
        NotificationCenter.default.post(name: .notchTabContentChanged, object: "liveactivities")
    }

    /// Rotation only ticks while it can change something: on, nothing focused, ≥ 2 persistent activities.
    private func updateRotationTimer() {
        noteContentChange()
        let focusedAlive = effectiveFocusID != nil
        let wanted = rotationSeconds > 0 && !focusedAlive && persistent.count > 1
        if !wanted {
            rotationTimer?.invalidate(); rotationTimer = nil
            return
        }
        if let t = rotationTimer, t.isValid, abs(t.timeInterval - rotationSeconds) < 0.01 { return }
        rotationTimer?.invalidate()
        let t = Timer(timeInterval: rotationSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rotationTick &+= 1 }
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        rotationTimer = t
    }
}
