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
    /// Source app when it could be identified (bundle id in the banner's identifier, or a leading app-name text).
    var appName: String?
    var bundleID: String?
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

    private struct Parsed { var title: String; var body: String; var actions: [HUDBannerAction]; var texts: [String]; var identifier: String }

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
        let ident: String = attr(window, kAXIdentifierAttribute) ?? ""
        return Parsed(title: texts[0], body: texts.dropFirst().joined(separator: " "), actions: Array(actions.prefix(4)), texts: texts, identifier: ident)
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
        let app = Self.identifyApp(p)
        let rawTitle = app?.dropsFirstText == true ? p.texts[1] : p.title
        let rawBody = app?.dropsFirstText == true ? p.texts.dropFirst(2).joined(separator: " ") : p.body
        let title = Self.redact(rawTitle, limit: 60)
        let body = Self.redact(rawBody, limit: 400)
        let key = title + "\u{1}" + body
        let now = Date()
        if let t = lastSeen[key], now.timeIntervalSince(t) < 3 { return }
        lastSeen[key] = now
        lastSeen = lastSeen.filter { now.timeIntervalSince($0.value) < 10 }

        var item = HUDBanner(title: title, body: body,
                             actions: p.actions, element: element)
        item.appName = app?.name; item.bundleID = app?.bundleID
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

    private struct AppGuess { var name: String?; var bundleID: String?; var dropsFirstText = false }

    /// Best effort: a bundle id inside the banner identifier, else a leading text equal to a running app's name.
    private static func identifyApp(_ p: Parsed) -> AppGuess? {
        let tokens = p.identifier.components(separatedBy: CharacterSet(charactersIn: "-: /|,"))
        for token in tokens where token.contains(".") && token.count > 5 {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: token) {
                let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                return AppGuess(name: name, bundleID: token)
            }
        }
        if p.texts.count >= 3 {
            let first = p.texts[0].lowercased()
            if let app = NSWorkspace.shared.runningApplications.first(where: { $0.activationPolicy != .prohibited && $0.localizedName?.lowercased() == first }) {
                return AppGuess(name: app.localizedName, bundleID: app.bundleIdentifier, dropsFirstText: true)
            }
        }
        return nil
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

@MainActor private enum HUDAppIcons {
    private static var cache: [String: NSImage] = [:]
    static func icon(_ bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let c = cache[bundleID] { return c }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        img.size = NSSize(width: 28, height: 28)
        cache[bundleID] = img
        return img
    }
}

private struct HUDAppBadge: View {
    let banner: HUDBanner
    var size: CGFloat = 28
    var body: some View {
        Group {
            if let icon = HUDAppIcons.icon(banner.bundleID) {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: "bell.fill").font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Circle().fill(Theme.card))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct HUDNotificationsView: View {
    @ObservedObject var center = HUDNotificationCenter.shared
    @State private var note = ""
    @State private var appFilter: String?
    @State private var selected: UUID?

    private var appNames: [String] {
        Array(Set(center.banners.compactMap(\.appName))).sorted()
    }

    private var visible: [HUDBanner] {
        guard let appFilter else { return center.banners }
        return center.banners.filter { $0.appName == appFilter }
    }

    var body: some View {
        if !AXIsProcessTrusted() {
            VStack(spacing: 8) {
                NotchHeader("Notifications")
                PermissionNeededView(kind: .accessibility)
            }
        } else if !center.isObserving {
            VStack(spacing: 8) {
                NotchHeader("Notifications")
                VStack(spacing: 6) {
                    Image(systemName: "bell.slash").font(.system(size: 22)).foregroundStyle(Theme.tertiary)
                    Text("Notification mirroring is off").font(.system(size: 12, weight: .semibold))
                    Text("Enable it in Volume HUD settings. Banners are read through Accessibility, kept in memory only.")
                        .font(.system(size: 10)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let id = selected, let banner = center.banners.first(where: { $0.id == id }) {
            detail(banner)
        } else {
            list
        }
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 6) {
            NotchHeader("Notifications") {
                if !center.banners.isEmpty {
                    Text("\(center.banners.count)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).frame(height: 16)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                        .accessibilityLabel("\(center.banners.count) notifications")
                }
            } trailing: {
                if !note.isEmpty { Text(note).font(.system(size: 10)).foregroundStyle(Theme.secondary) }
                appsMenu
                NotchIconButton(symbol: "checkmark.circle", size: 24, help: "Mark all read") { center.markAllRead() }
                    .accessibilityLabel("Mark all notifications read")
                NotchIconButton(symbol: "trash", size: 24, help: "Clear all") { center.clear(); appFilter = nil }
                    .accessibilityLabel("Clear all notifications")
            }
            if visible.isEmpty {
                VStack(spacing: 3) {
                    Text(center.banners.isEmpty ? "No banners captured yet" : "No notifications from this app")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    Text(center.status).font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                    Text("Banners hidden by Do Not Disturb or Focus can’t be mirrored.")
                        .font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(visible) { b in
                            row(b)
                            if b.id != visible.last?.id { Rectangle().fill(Theme.divider).frame(height: 0.5).padding(.leading, 38) }
                        }
                    }
                }
            }
        }
    }

    private var appsMenu: some View {
        Menu {
            Button("All apps") { appFilter = nil }
            if !appNames.isEmpty { Divider() }
            ForEach(appNames, id: \.self) { name in Button(name) { appFilter = name } }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.grid.2x2").font(.system(size: 9, weight: .bold))
                Text(appFilter ?? "Apps").font(.system(size: 10, weight: .semibold)).lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(appFilter == nil ? Theme.secondary : .black.opacity(0.6))
            }
            .foregroundStyle(appFilter == nil ? Color.white : Color.black)
            .padding(.horizontal, 8).frame(height: 20)
            .background(Capsule().fill(appFilter == nil ? Theme.card : Color.white))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .notchHelp("Filter by app")
    }

    private func row(_ b: HUDBanner) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .topLeading) {
                HUDAppBadge(banner: b)
                if !b.isRead { Circle().fill(Theme.blue).frame(width: 8, height: 8).overlay(Circle().stroke(Color.black, lineWidth: 1.5)) }
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(b.appName ?? "Notification").font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(b.date, style: .relative).font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1).environment(\.locale, BNFormat.locale)
                }
                Text(b.title).font(.system(size: 11, weight: .bold)).lineLimit(1).notchHelp(b.title)
                if !b.body.isEmpty {
                    Text(b.body).font(.system(size: 10.5)).foregroundStyle(Color.white.opacity(0.85)).lineLimit(2).notchHelp(b.body)
                }
            }
            HStack(spacing: 4) {
                NotchIconButton(symbol: "arrowshape.turn.up.left", size: 20, help: "Reply (opens the app)") { reply(b) }
                NotchIconButton(symbol: "arrow.up.forward.app", size: 20, help: "Open") { open(b) }
                NotchIconButton(symbol: "xmark", size: 20, help: "Dismiss") { center.remove(b.id) }
                    .accessibilityLabel("Dismiss notification")
            }
            .padding(.top, 8)
        }
        .padding(.vertical, 6).padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture { center.markRead(b.id); selected = b.id }
    }

    // MARK: Detail

    private func detail(_ b: HUDBanner) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                NotchChip("Back", symbol: "chevron.left") { selected = nil }
                HUDAppBadge(banner: b, size: 24)
                VStack(alignment: .leading, spacing: 0) {
                    Text(b.title).font(.system(size: 12, weight: .bold)).lineLimit(1)
                    Text(b.appName ?? "Notification").font(.system(size: 9)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if !note.isEmpty { Text(note).font(.system(size: 10)).foregroundStyle(Theme.secondary) }
                Text(b.date, style: .relative).font(.system(size: 9)).foregroundStyle(Theme.tertiary).environment(\.locale, BNFormat.locale)
                NotchIconButton(symbol: "arrow.up.forward.app", size: 24, help: "Open") { open(b) }
                NotchIconButton(symbol: "xmark", size: 24, help: "Dismiss") { center.remove(b.id); selected = nil }
                    .accessibilityLabel("Dismiss notification")
            }
            .frame(height: 28)
            Rectangle().fill(Theme.divider).frame(height: 0.5)
            ScrollView {
                Text(b.body.isEmpty ? "No message text." : b.body)
                    .font(.system(size: 12)).foregroundStyle(b.body.isEmpty ? Theme.tertiary : .white)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack(spacing: 6) {
                NotchPillButton(title: "Reply in app", symbol: "arrowshape.turn.up.left") { reply(b) }
                ForEach(b.actions.prefix(3)) { a in
                    NotchPillButton(title: a.name, prominent: false) { center.perform(a, on: b.id) { report($0) } }
                        .notchHelp(a.name)
                }
                Spacer()
            }
        }
    }

    // MARK: Actions

    /// Public APIs can't post a reply into another app, so this brings the source app forward.
    private func reply(_ b: HUDBanner) {
        if let id = b.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            center.markRead(b.id)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            center.open(b.id) { report($0) }
        }
    }

    private func open(_ b: HUDBanner) {
        if b.element != nil {
            center.open(b.id) { ok in
                if ok { report(true) } else { fallbackOpen(b) }
            }
        } else {
            fallbackOpen(b)
        }
    }

    private func fallbackOpen(_ b: HUDBanner) {
        if let id = b.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            report(true)
        } else {
            report(false)
        }
    }

    private func report(_ ok: Bool) {
        note = ok ? "Done" : "Banner already gone"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { note = "" }
    }
}
