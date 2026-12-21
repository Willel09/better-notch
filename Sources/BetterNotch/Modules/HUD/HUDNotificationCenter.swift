import SwiftUI
import AppKit
@preconcurrency import ApplicationServices

// MARK: - Banner observation via public Accessibility API only
//
// Opt-in. Attaches an AXObserver to the macOS Notification Center process
// (com.apple.notificationcenterui) and reacts to banner windows being created.
// No private databases, no polling: everything is run-loop driven.
// Items live in memory only and are wiped on lock, sleep, stop or "Clear".

struct HUDBanner: Identifiable {
    let id = UUID()
    let date = Date()
    var title: String
    var body: String
    var actions: [HUDBannerAction]
    var isRead = false
    /// Redacted snapshot of the AX element, valid only while the banner is on screen.
    fileprivate var element: AXUIElement?
}

struct HUDBannerAction: Identifiable {
    let id = UUID()
    let name: String
    fileprivate let raw: String
    fileprivate let target: AXUIElement
}

@MainActor
final class HUDNotificationCenter: ObservableObject {
    static let shared = HUDNotificationCenter()

    @Published private(set) var banners: [HUDBanner] = []
    @Published private(set) var isObserving = false
    @Published private(set) var status = "Off"

    private static let bundleID = "com.apple.notificationcenterui"
    private static let maxItems = 30

    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var observedPID: pid_t = 0
    private var workspaceTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var lastSeen: [String: Date] = [:]
    private var generation = 0
    private var locked = false
    private var sleeping = false
    private let axQueue = DispatchQueue(label: "bn.hud.ax", qos: .utility)

    var unreadCount: Int { banners.filter { !$0.isRead }.count }

    // MARK: Lifecycle

    func start() {
        guard !isObserving else { return }
        guard AXIsProcessTrusted() else { status = "Accessibility permission needed"; return }
        isObserving = true
        let ws = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleeping = true; self?.clear() }
        })
        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleeping = false }
        })
        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if app?.bundleIdentifier == Self.bundleID { self?.attach() }
            }
        })
        workspaceTokens.append(ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if app?.bundleIdentifier == Self.bundleID { self?.detach(); self?.status = "Waiting for Notification Center" }
            }
        })
        let dn = DistributedNotificationCenter.default()
        distributedTokens.append(dn.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.locked = true; self?.clear() }
        })
        distributedTokens.append(dn.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.locked = false }
        })
        attach()
    }

    func stop() {
        detach()
        for t in workspaceTokens { NSWorkspace.shared.notificationCenter.removeObserver(t) }
        for t in distributedTokens { DistributedNotificationCenter.default().removeObserver(t) }
        workspaceTokens = []; distributedTokens = []
        isObserving = false
        sleeping = false
        locked = false
        status = "Off"
        clear()
    }

    private func attach() {
        detach()
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first else {
            status = "Waiting for Notification Center"; return
        }
        let pid = app.processIdentifier
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let center = Unmanaged<HUDNotificationCenter>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            DispatchQueue.main.async { MainActor.assumeIsolated { center.handle(element: element, notification: name) } }
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { status = "Could not observe"; return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var ok = false
        for n in [kAXWindowCreatedNotification, kAXCreatedNotification] {
            if AXObserverAddNotification(obs, appEl, n as CFString, refcon) == .success { ok = true }
        }
        guard ok else { status = "Notification Center refused observation"; return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs; appElement = appEl; observedPID = pid
        status = "Listening for banners"
    }

    private func detach() {
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil; appElement = nil; observedPID = 0
    }

    // MARK: Events

    private func handle(element: AXUIElement, notification: String) {
        guard isObserving, !locked, !sleeping else { return }
        let epoch = generation
        // Banner content is populated a moment after the window appears: one delayed read, no polling.
        axQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            AXUIElementSetMessagingTimeout(element, 0.5)
            guard let parsed = Self.parse(element) else { return }
            DispatchQueue.main.async {
                guard self?.generation == epoch else { return }
                self?.ingest(parsed, element: element)
            }
        }
    }

    private struct Parsed { var title: String; var body: String; var actions: [HUDBannerAction] }

    private nonisolated static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    /// Walks the banner subtree (bounded) collecting static text and press-able actions.
    private nonisolated static func parse(_ window: AXUIElement) -> Parsed? {
        let subrole: String = attr(window, kAXSubroleAttribute) ?? ""
        // Only notification banners / alerts; ignore widget panels, Notification Center panel etc.
        guard subrole.contains("Banner") || subrole.contains("Alert") else { return nil }
        var texts: [String] = []
        var actions: [HUDBannerAction] = []
        var budget = 60
        func visit(_ el: AXUIElement, depth: Int) {
            guard budget > 0, depth < 8 else { return }
            budget -= 1
            let r: String = attr(el, kAXRoleAttribute) ?? ""
            if r == kAXStaticTextRole as String {
                if let s: String = attr(el, kAXValueAttribute), !s.isEmpty { texts.append(s) }
            }
            var names: CFArray?
            if AXUIElementCopyActionNames(el, &names) == .success, let list = names as? [String] {
                for raw in list where raw != kAXPressAction as String || r == kAXButtonRole as String {
                    guard let label = label(for: raw, element: el) else { continue }
                    guard redact(label, limit: 48) == label, redact(raw, limit: 256) == raw else { continue }
                    if !actions.contains(where: { $0.name == label }) { actions.append(HUDBannerAction(name: label, raw: raw, target: el)) }
                }
            }
            if let kids: [AXUIElement] = attr(el, kAXChildrenAttribute) { for k in kids { visit(k, depth: depth + 1) } }
        }
        visit(window, depth: 0)
        guard !texts.isEmpty else { return nil }
        return Parsed(title: texts[0], body: texts.dropFirst().joined(separator: " "), actions: Array(actions.prefix(4)))
    }

    private nonisolated static func label(for raw: String, element: AXUIElement) -> String? {
        if raw.hasPrefix("Name:") {
            // "Name:Close\nTarget:0x0\nSelector:(null)"
            let first = raw.dropFirst(5).split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            return first.isEmpty ? nil : first
        }
        if raw == kAXPressAction as String {
            let t: String? = attr(element, kAXTitleAttribute) ?? attr(element, kAXDescriptionAttribute)
            return (t?.isEmpty == false) ? t : nil
        }
        return nil
    }

    private func ingest(_ p: Parsed, element: AXUIElement) {
        guard isObserving else { return }
        let title = Self.redact(p.title, limit: 60)
        let body = Self.redact(p.body, limit: 140)
        let key = title + "\u{1}" + body
        let now = Date()
        if let t = lastSeen[key], now.timeIntervalSince(t) < 3 { return }
        lastSeen[key] = now
        lastSeen = lastSeen.filter { now.timeIntervalSince($0.value) < 10 }

        let item = HUDBanner(title: title, body: body,
                             actions: p.actions, element: element)
        banners.insert(item, at: 0)
        if banners.count > Self.maxItems {
            banners.removeLast(banners.count - Self.maxItems)
        }
        flashRedacted()
    }

    /// Collapsed strip never shows content: only a generic bell and the unread count.
    private func flashRedacted() {
        let n = unreadCount
        LiveActivityCenter.shared.flash(LiveActivity(
            id: "hud.notifications", priority: 150,
            leading: AnyView(Image(systemName: "bell.badge.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)),
            trailing: AnyView(Text(n > 1 ? "\(n) new" : "New").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white))),
            seconds: 2)
    }

    // MARK: User controls

    func markRead(_ id: UUID) {
        if let i = banners.firstIndex(where: { $0.id == id }) { banners[i].isRead = true }
    }

    func markAllRead() { for i in banners.indices { banners[i].isRead = true } }

    func remove(_ id: UUID) { banners.removeAll { $0.id == id } }

    func clear() {
        generation &+= 1
        banners.removeAll()
        lastSeen.removeAll()
        LiveActivityCenter.shared.remove("hud.notifications")
    }

    /// Performs a native action if the banner is still on screen. Returns false when it already went away.
    func perform(_ action: HUDBannerAction, on id: UUID, completion: @escaping (Bool) -> Void) {
        guard let b = banners.first(where: { $0.id == id }),
              let el = b.actions.first(where: { $0.id == action.id })?.target else { completion(false); return }
        markRead(id)
        let raw = action.raw
        axQueue.async {
            AXUIElementSetMessagingTimeout(el, 0.5)
            let ok = AXUIElementPerformAction(el, raw as CFString) == .success
            DispatchQueue.main.async { completion(ok) }
        }
    }

    /// Default click-through (opens the source app) via the banner's own AXPress, when available.
    func open(_ id: UUID, completion: @escaping (Bool) -> Void) {
        guard let b = banners.first(where: { $0.id == id }), let el = b.element else { completion(false); return }
        markRead(id)
        axQueue.async {
            AXUIElementSetMessagingTimeout(el, 0.5)
            let ok = AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
            DispatchQueue.main.async { completion(ok) }
        }
    }

    // MARK: Privacy

    /// Masks one-time codes, long digit runs, tokens and URLs' query strings, then truncates.
    nonisolated static func redact(_ s: String, limit: Int) -> String {
        var out = s
        let patterns: [String] = [
            #"\b\d{4,}\b"#,                           // codes, card/phone numbers
            #"\b\d{3}[- ]\d{3}\b"#,                   // 123-456
            #"\b[A-Za-z0-9_\-]{24,}\b"#,              // tokens / keys
            #"(?i)(password|passcode|pin|secret)\s*[:=]?\s*\S+"#,
            #"(\?|&)[^\s=]+=[^\s&]+"#                 // query strings
        ]
        for p in patterns {
            out = out.replacingOccurrences(of: p, with: "•••", options: .regularExpression)
        }
        return out.count > limit ? String(out.prefix(limit)) + "…" : out
    }
}

// MARK: - Notch tab

struct HUDNotificationsView: View {
    @ObservedObject var center = HUDNotificationCenter.shared
    @State private var note = ""

    var body: some View {
        if !AXIsProcessTrusted() {
            PermissionNeededView(kind: .accessibility)
        } else if !center.isObserving {
            VStack(spacing: 6) {
                Image(systemName: "bell.slash").font(.system(size: 22)).foregroundStyle(Theme.tertiary)
                Text("Notification mirroring is off").font(.system(size: 12, weight: .semibold))
                Text("Enable it in Volume HUD settings. Banners are read through Accessibility, kept in memory only.")
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 6) {
                HStack {
                    NotchLabel(text: "Notifications")
                    if center.unreadCount > 0 {
                        Text("\(center.unreadCount)").font(.system(size: 10, weight: .bold)).padding(.horizontal, 5)
                            .background(Capsule().fill(Theme.accent)).foregroundStyle(.black)
                    }
                    Spacer()
                    if !note.isEmpty { Text(note).font(.system(size: 10)).foregroundStyle(Theme.secondary) }
                    NotchIconButton(symbol: "checkmark.circle", size: 22, help: "Mark all read") { center.markAllRead() }
                        .accessibilityLabel("Mark all notifications read")
                    NotchIconButton(symbol: "trash", size: 22, help: "Clear all") { center.clear() }
                        .accessibilityLabel("Clear all notifications")
                }
                if center.banners.isEmpty {
                    VStack(spacing: 3) {
                        Text("No banners captured yet").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        Text(center.status).font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                        Text("Banners hidden by Do Not Disturb or Focus can’t be mirrored.")
                            .font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 4) { ForEach(center.banners) { row($0) } }
                    }
                }
            }
        }
    }

    private func row(_ b: HUDBanner) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(b.isRead ? Color.clear : Theme.accent).frame(width: 6, height: 6).padding(.top, 5)
            VStack(alignment: .leading, spacing: 1) {
                Text(b.title).font(.system(size: 11, weight: .semibold)).lineLimit(1).help(b.title)
                if !b.body.isEmpty { Text(b.body).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(2).help(b.body) }
                Text(b.date, style: .time).font(.system(size: 9)).foregroundStyle(Theme.tertiary)
            }
            Spacer(minLength: 4)
            ForEach(b.actions.prefix(2)) { a in
                Button { center.perform(a, on: b.id) { report($0) } } label: {
                    Text(a.name).lineLimit(1).frame(maxWidth: 80)
                }
                .buttonStyle(.bordered).controlSize(.mini).help(a.name)
            }
            if b.element != nil {
                NotchIconButton(symbol: "arrow.up.forward.app", size: 20, help: "Open (only while the banner is still on screen)") {
                    center.open(b.id) { report($0) }
                }
                .accessibilityLabel("Open banner")
            }
            NotchIconButton(symbol: b.isRead ? "xmark" : "checkmark", size: 20, help: b.isRead ? "Dismiss" : "Mark read") {
                if b.isRead { center.remove(b.id) } else { center.markRead(b.id) }
            }
            .accessibilityLabel(b.isRead ? "Dismiss notification" : "Mark notification read")
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card))
    }

    private func report(_ ok: Bool) {
        note = ok ? "Done" : "Banner already gone"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { note = "" }
    }
}
