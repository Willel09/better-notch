import Combine
import AppKit
import Carbon.HIToolbox
import ImageIO
import LocalAuthentication
import OSLog
import SwiftUI
import UniformTypeIdentifiers

@MainActor
public final class ClipboardModule: NotchModule, ObservableObject {
    public struct Item: Identifiable, Codable, Sendable {
        public enum Content: Codable, Equatable, Sendable {
            case text(String)
            case image(Data)
            case files([URL])
        }

        public let id: UUID
        public let content: Content
        public fileprivate(set) var copiedAt: Date
        public fileprivate(set) var isPinned = false
        fileprivate var preview: Data? = nil
        /// Bundle id of the app that was in front when the item was copied (older entries: nil).
        public fileprivate(set) var sourceApp: String? = nil

        public var title: String {
            switch content {
            case .text(let text): return String(text.prefix(160)).split(separator: "\n").joined(separator: " ")
            case .image: return "Image"
            case .files(let urls):
                let first = urls.first?.lastPathComponent ?? "Files"
                return urls.count > 1 ? "\(first) and \(urls.count - 1) more" : first
            }
        }

        public var symbol: String {
            switch content {
            case .text: "text.alignleft"
            case .image: "photo"
            case .files: "doc"
            }
        }

        func matches(_ query: String) -> Bool {
            switch content {
            case .text(let text): text.localizedStandardContains(query)
            case .image: title.localizedStandardContains(query)
            case .files(let urls): urls.contains { $0.path.localizedStandardContains(query) }
            }
        }
    }

    let id = "clipboard"
    let title = "Clipboard"
    let symbol = "doc.on.clipboard.fill"
    let category = ModuleCategory.files
    let summary = "Searchable clipboard history with pins, previews, plain-text paste, link cleaning, a lock and clear-on-sleep."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        if isLocked { return 130 }
        let n = items.count
        if n == 0 { return 100 }
        let list = 30 + 34 + CGFloat(min(n, 5)) * 33
        return min(254, max(list, showPreview ? 160 : 100))
    }
    private var lastHeightCount = -1
    private func postHeightIfNeeded() {
        let key = isLocked ? -2 : min(items.count, 6)
        guard key != lastHeightCount else { return }
        lastHeightCount = key
        NotificationCenter.default.post(name: .notchTabContentChanged, object: id)
    }

    @Published public private(set) var items: [Item] = [] { didSet { revision &+= 1; postHeightIfNeeded() } }
    /// Bumped on every history change so views can cache filtered lists cheaply.
    @Published fileprivate private(set) var revision = 0
    @AppStorage(prefKey("clipboard", "limit")) fileprivate var limit = 200
    /// Shortcut registration results, shown in settings when another app already owns the combo.
    @Published fileprivate private(set) var openShortcutConflict = false
    @Published fileprivate private(set) var plainShortcutConflict = false
    /// Texts larger than this are not recorded (they stay on the clipboard) so history memory stays bounded.
    fileprivate static let maxTextBytes = 2 * 1024 * 1024
    @AppStorage(prefKey("clipboard", "autoClean")) fileprivate var autoClean = false
    @AppStorage(prefKey("clipboard", "autoClearMinutes")) fileprivate var autoClearMinutes = 0
    @AppStorage(prefKey("clipboard", "pasteOnClick")) fileprivate var pasteOnClick = false
    @AppStorage(prefKey("clipboard", "lockEnabled")) fileprivate var lockEnabled = false { didSet { if lockEnabled && !oldValue { unlockedAt = Date() } } }
    @AppStorage(prefKey("clipboard", "lockAfterMinutes")) fileprivate var lockAfterMinutes = 0
    @AppStorage(prefKey("clipboard", "sleepClear")) fileprivate var sleepClear: ClipboardSleepClear = .off
    @AppStorage(prefKey("clipboard", "paused")) fileprivate var paused = false { didSet { objectWillChange.send() } }
    @AppStorage(prefKey("clipboard", "showPreview")) fileprivate var showPreview = true
    @AppStorage(prefKey("clipboard", "ignoredApps")) fileprivate var ignoredApps = ClipboardModule.defaultIgnoredApps
    /// Opt-in disk history. Unset = decided once at start: on if history files already exist (older installs), else off.
    fileprivate static let persistKey = prefKey("clipboard", "persistHistory")
    @AppStorage(ClipboardModule.persistKey) fileprivate var persistHistory = false
    /// Number of entries saved on disk (nil = not counted yet).
    @Published fileprivate private(set) var diskItemCount: Int?

    /// Password managers: never recorded, even if they forget to mark their items as concealed.
    fileprivate static let defaultIgnoredApps = "com.1password.1password,com.agilebits.onepassword7,com.bitwarden.desktop,com.apple.Passwords,com.apple.keychainaccess"

    /// True while history is hidden behind Touch ID / the login password.
    @Published public private(set) var isLocked = false { didSet { postHeightIfNeeded() } }
    private var unlockedAt: Date?
    private var sleepObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var authenticating = false
    /// Bumped on lock, sleep, screen lock and stop so a pending Touch ID / password result is ignored.
    private var authGeneration = 0
    private var authContext: LAContext?
    /// Shown in the locked view when authentication is unavailable or failed.
    @Published fileprivate private(set) var lockError: String?

    fileprivate static let openKey = prefKey("clipboard", "openShortcut")
    fileprivate static let plainKey = prefKey("clipboard", "plainShortcut")
    fileprivate static let defaultOpen = Shortcut(keyCode: UInt32(kVK_ANSI_V),
                                                  modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)
    fileprivate static let defaultPlain = Shortcut(keyCode: UInt32(kVK_ANSI_V),
                                                   modifiers: NSEvent.ModifierFlags([.control, .option, .shift]).rawValue)

    private static let ignoredTypes = Set([
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"
    ].map { NSPasteboard.PasteboardType($0) })
    private static let trackingKeys: Set<String> = [
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "ttclid", "twclid", "li_fat_id",
        "si", "igshid", "mc_eid", "mc_cid", "_hsenc", "_hsmi", "mkt_tok", "yclid"
    ]

    private var timer: Timer?
    private var openHotKey: HotKey?
    private var plainHotKey: HotKey?
    private var pasteWork: DispatchWorkItem?
    private var session: UUID?
    private var loaded = false
    private var pendingClearKeepingPins: Bool?
    private var changeCount = 0
    private var lastChange: Date?
    /// Bumped on every history boundary (clear, sleep/lock clearing, clipboard clear, stop). Pending image
    /// conversions and disk merges started under an older generation are dropped instead of re-adding data.
    private let generation = ClipboardGeneration()

    var tabIsEmpty: Bool { items.isEmpty && !isLocked }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "clipboard", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard session == nil else { return }
        let session = UUID()
        self.session = session
        changeCount = NSPasteboard.general.changeCount
        bindShortcuts()
        isLocked = lockEnabled
        installSleepObservers()

        let explicit = UserDefaults.standard.object(forKey: Self.persistKey) as? Bool
        generation.bump()
        ClipboardHistoryStore.queue.async { [weak self] in
            // Existing installs keep their saved history; new installs start memory-only.
            let persist = explicit ?? ClipboardHistoryStore.hasSavedItems()
            let saved = persist ? ClipboardHistoryStore.load() : []
            DispatchQueue.main.async {
                guard let self, self.session == session else { return }
                if explicit == nil { self.persistHistory = persist }
                var visible = saved
                if let keep = self.pendingClearKeepingPins {
                    self.pendingClearKeepingPins = nil
                    visible = keep ? saved.filter(\.isPinned) : []
                    let removed = Set(saved.map(\.id)).subtracting(visible.map(\.id))
                    ClipboardHistoryStore.queue.async { ClipboardHistoryStore.save(nil, removing: removed) }
                }
                self.items = visible.sorted { $0.copiedAt > $1.copiedAt }
                self.loaded = true
                self.trimHistory()
                self.poll()
            }
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        tabWatch = nil
        timer?.invalidate()
        timer = nil
        openHotKey = nil
        plainHotKey = nil
        openShortcutConflict = false
        plainShortcutConflict = false
        pasteWork?.cancel()
        pasteWork = nil
        session = nil
        generation.bump()
        loaded = false
        lastChange = nil
        items = []
        for (center, o) in sleepObservers { center.removeObserver(o) }
        sleepObservers.removeAll()
        invalidateAuthentication()
        isLocked = false
        unlockedAt = nil
        lockError = nil
    }

    // MARK: lock, pause, sleep clearing

    private func installSleepObservers() {
        guard sleepObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let dist = DistributedNotificationCenter.default()
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWillSleepOrLock() }
        }
        sleepObservers = [
            (ws, ws.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          self.isIgnoredSource(app.bundleIdentifier) else { return }
                    // Skip a copy made just before switching away, between two polls.
                    self.changeCount = NSPasteboard.general.changeCount
                    self.lastChange = nil
                }
            }),
            (ws, ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: handler)),
            (ws, ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: handler)),
            (ws, ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main, using: handler)),
            (dist, dist.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main, using: handler)),
        ]
    }

    private func systemWillSleepOrLock() {
        guard session != nil else { return }
        invalidateAuthentication()
        if lockEnabled { lock() }
        switch sleepClear {
        case .off: break
        case .clipboard: clearSystemClipboard()
        case .clipboardAndHistory:
            clearSystemClipboard()
            clearHistory(keepPinned: true)
        }
    }

    private func clearSystemClipboard() {
        generation.bump()
        changeCount = NSPasteboard.general.clearContents()
        lastChange = nil
    }

    fileprivate func clearHistory(keepPinned: Bool) {
        guard loaded else {
            if session != nil { pendingClearKeepingPins = (pendingClearKeepingPins ?? true) && keepPinned }
            return
        }
        generation.bump()
        replaceHistory(with: keepPinned ? items.filter(\.isPinned) : [])
    }

    fileprivate func lock() {
        guard lockEnabled else { return }
        invalidateAuthentication()
        isLocked = true
        unlockedAt = nil
    }

    fileprivate func unlock() {
        guard isLocked else { return }
        authenticate(reason: "show your clipboard history") { [weak self] in
            self?.isLocked = false
            self?.unlockedAt = Date()
        }
    }

    /// Settings: turning the lock off while locked needs the same authentication as unlocking.
    fileprivate func setLockEnabled(_ on: Bool) {
        if on || !isLocked {
            lockEnabled = on
            if !on { isLocked = false; lockError = nil }
            return
        }
        authenticate(reason: "turn off the clipboard history lock") { [weak self] in
            self?.lockEnabled = false
            self?.isLocked = false
        }
    }

    /// Runs `success` only if the user authenticates and nothing invalidated the request meanwhile.
    /// Without any usable authentication method the history stays locked and an error is shown.
    private func authenticate(reason: String, success: @escaping () -> Void) {
        guard !authenticating, session != nil else { return }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            lockError = "Can't authenticate: \(error?.localizedDescription ?? "no password or Touch ID available"). History stays locked."
            return
        }
        lockError = nil
        authenticating = true
        authContext = context
        let generation = authGeneration
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] ok, err in
            let message = err?.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.authGeneration == generation else { return }
                    self.authenticating = false
                    self.authContext = nil
                    guard self.session != nil else { return }
                    if ok {
                        self.lockError = nil
                        success()
                    } else if let message, (err as? LAError)?.code != .userCancel {
                        self.lockError = message
                    }
                }
            }
        }
    }

    private func invalidateAuthentication() {
        authGeneration &+= 1
        authContext?.invalidate()
        authContext = nil
        authenticating = false
    }

    // MARK: disk persistence

    /// Called when the user flips "Save history on disk". Turning it on merges what is on disk
    /// and writes the current history; turning it off stops writing but leaves files until deleted.
    fileprivate func persistenceChanged() {
        guard loaded, let session else { return }
        guard persistHistory else { refreshDiskCount(); return }
        let mergeGeneration = generation.current
        ClipboardHistoryStore.queue.async { [weak self, generation] in
            guard generation.isCurrent(mergeGeneration) else { return }
            let disk = ClipboardHistoryStore.load()
            DispatchQueue.main.async {
                guard let self, self.session == session, self.persistHistory,
                      self.generation.isCurrent(mergeGeneration) else { return }
                var merged = self.items
                for item in disk where !merged.contains(where: { $0.id == item.id || $0.content == item.content }) {
                    merged.append(item)
                }
                merged.sort { $0.copiedAt > $1.copiedAt }
                self.items = merged
                self.trimHistory()
                let keep = self.items
                ClipboardHistoryStore.queue.async { [weak self] in
                    for item in keep where !disk.contains(where: { $0.id == item.id }) { ClipboardHistoryStore.save(item, removing: []) }
                    DispatchQueue.main.async { self?.refreshDiskCount() }
                }
            }
        }
    }

    fileprivate func refreshDiskCount() {
        ClipboardHistoryStore.queue.async { [weak self] in
            let count = ClipboardHistoryStore.savedCount()
            DispatchQueue.main.async { self?.diskItemCount = count }
        }
    }

    /// Explicit user action: removes every history file from disk. In-memory history is untouched.
    fileprivate func deleteDiskHistory() {
        ClipboardHistoryStore.queue.async { [weak self] in
            ClipboardHistoryStore.deleteAll()
            DispatchQueue.main.async { self?.refreshDiskCount() }
        }
    }

    private func relockIfIdle(_ now: Date) {
        guard lockEnabled, !isLocked, lockAfterMinutes > 0, let unlockedAt,
              now.timeIntervalSince(unlockedAt) >= Double(lockAfterMinutes) * 60 else { return }
        lock()
    }

    private func isIgnoredSource(_ bundleID: String?) -> Bool {
        guard let b = bundleID?.lowercased() else { return false }
        return InputAppList.parse(ignoredApps).contains { b.hasPrefix($0.lowercased()) }
    }

    fileprivate func bindShortcuts() {
        openHotKey = nil
        plainHotKey = nil
        openShortcutConflict = false
        plainShortcutConflict = false
        guard session != nil else { return }
        if let shortcut = Shortcut.load(Self.openKey, default: Self.defaultOpen) {
            openHotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.flags) { [weak self] in
                guard let self, self.session != nil else { return }
                Notch.open(tab: self.id)
            }
            openShortcutConflict = openHotKey == nil
        }
        if let shortcut = Shortcut.load(Self.plainKey, default: Self.defaultPlain) {
            plainHotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.flags) { [weak self] in
                guard self?.session != nil else { return }
                self?.pastePlainText()
            }
            plainShortcutConflict = plainHotKey == nil
        }
    }

    /// Unpinned items that a new limit would delete right away.
    fileprivate func itemsDropped(byLimit newLimit: Int) -> Int {
        let pinned = items.lazy.filter(\.isPinned).count
        let unpinned = items.count - pinned
        return max(0, unpinned - max(0, min(newLimit, 500) - pinned))
    }

    private func isIgnored(_ pasteboard: NSPasteboard) -> Bool {
        let matches: ([NSPasteboard.PasteboardType]) -> Bool = { !Self.ignoredTypes.isDisjoint(with: $0) }
        return matches(pasteboard.types ?? []) || pasteboard.pasteboardItems?.contains { matches($0.types) } == true
    }

    private func poll() {
        guard loaded, let session else { return }
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        let now = Date()
        relockIfIdle(now)
        guard count != changeCount else {
            if autoClearMinutes > 0, let lastChange,
               now.timeIntervalSince(lastChange) >= Double(autoClearMinutes) * 60,
               pasteboard.changeCount == count {
                clearSystemClipboard()
            }
            return
        }

        changeCount = count
        lastChange = nil
        guard !isIgnored(pasteboard) else { return }
        lastChange = now
        let source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard canRecord(source: source) else { return }

        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty {
            guard pasteboard.changeCount == count else { return }
            record(.files(files), at: now, source: source)
        } else if let image = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            guard pasteboard.changeCount == count, image.count <= ClipboardHistoryStore.maxImageInput else { return }
            let imageGeneration = generation.current
            ClipboardHistoryStore.queue.async { [weak self, generation] in
                guard generation.isCurrent(imageGeneration),
                      let image = ClipboardHistoryStore.png(from: image),
                      generation.isCurrent(imageGeneration) else { return }
                DispatchQueue.main.async {
                    guard let self, self.session == session, self.generation.isCurrent(imageGeneration) else { return }
                    self.record(.image(image.data), at: now, preview: image.preview, source: source)
                }
            }
        } else if let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL),
                  text.utf8.count <= Self.maxTextBytes,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  pasteboard.changeCount == count {
            let cleaned = autoClean ? Self.cleanURL(text) : text
            if cleaned != text { write(.text(cleaned), to: pasteboard) }
            record(.text(cleaned), at: now, source: source)
        }
    }

    private static func cleanURL(_ text: String) -> String {
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard link.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              var parts = URLComponents(string: link),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              parts.host?.isEmpty == false, let query = parts.percentEncodedQuery else { return text }

        let fields = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = fields.filter { field in
            let rawKey = String(field.prefix(while: { $0 != "=" }))
            let key = (rawKey.removingPercentEncoding ?? rawKey).lowercased()
            return !key.hasPrefix("utm_") && !trackingKeys.contains(key)
        }
        guard kept.count != fields.count else { return text }
        parts.percentEncodedQuery = kept.allSatisfy(\.isEmpty) ? nil : kept.joined(separator: "&")
        return parts.string ?? text
    }

    /// The single eligibility rule for adding anything to history: running, loaded, not paused,
    /// and the source app is not excluded.
    private func canRecord(source: String?) -> Bool {
        session != nil && loaded && !paused && !isIgnoredSource(source)
    }

    /// Every insertion goes through here, so paused and excluded sources are enforced in one place.
    private func record(_ content: Item.Content, at date: Date, preview: Data? = nil, source: String?) {
        guard canRecord(source: source) else { return }
        var updated = items
        var item = Item(id: UUID(), content: content, copiedAt: date, preview: preview, sourceApp: source)
        if let index = updated.firstIndex(where: { $0.content == content }) {
            guard updated[index].copiedAt <= date else { return }
            item = updated.remove(at: index)
            item.copiedAt = date
            if item.sourceApp == nil { item.sourceApp = source }
        }
        let index = updated.firstIndex { $0.copiedAt < date } ?? updated.endIndex
        updated.insert(item, at: index)
        replaceHistory(with: updated, saving: item)
    }

    fileprivate func trimHistory() {
        if loaded { replaceHistory(with: items) }
    }

    private func replaceHistory(with updated: [Item], saving item: Item? = nil) {
        var unpinnedCount = 0
        let available = max(0, min(limit, 500) - updated.lazy.filter(\.isPinned).count)
        let kept = updated.filter {
            if $0.isPinned { return true }
            unpinnedCount += 1
            return unpinnedCount <= available
        }
        let keptIDs = Set(kept.map(\.id))
        let removed = Set(items.map(\.id)).subtracting(keptIDs)
        let saved = item.flatMap { keptIDs.contains($0.id) ? $0 : nil }
        guard saved != nil || !removed.isEmpty else { return }
        items = kept
        // New data reaches disk only when persistence is on; removals always apply, so deleting is never undone.
        let toWrite = persistHistory ? saved : nil
        ClipboardHistoryStore.queue.async { ClipboardHistoryStore.save(toWrite, removing: removed) }
    }

    fileprivate func togglePin(_ item: Item) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        var updated = items
        updated[index].isPinned.toggle()
        replaceHistory(with: updated, saving: updated[index])
    }

    fileprivate func delete(_ item: Item) {
        replaceHistory(with: items.filter { $0.id != item.id })
    }

    func copy(_ item: Item, allowPaste: Bool = false) {
        guard loaded, !isLocked, items.contains(where: { $0.id == item.id }) else { return }
        let content: Item.Content
        if autoClean, case .text(let text) = item.content { content = .text(Self.cleanURL(text)) }
        else { content = item.content }
        guard write(content, to: .general) else { return }
        record(content, at: Date(), preview: item.preview, source: item.sourceApp)
        guard allowPaste, pasteOnClick, Permissions.isGranted(.accessibility) else { return }
        Notch.collapse()
        if let notchPanel = NSApp.keyWindow as? NotchPanel { notchPanel.resignKey() }
        schedulePaste()
    }

    @discardableResult
    private func write(_ content: Item.Content, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        let wrote: Bool
        switch content {
        case .text(let text): wrote = pasteboard.setString(text, forType: .string)
        case .image(let data): wrote = pasteboard.setData(data, forType: .png)
        case .files(let urls): wrote = pasteboard.writeObjects(urls.map { $0 as NSURL })
        }
        changeCount = pasteboard.changeCount
        lastChange = wrote ? Date() : nil
        return wrote
    }

    private func pastePlainText() {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard loaded, !isIgnored(pasteboard), let text = pasteboard.string(forType: .string),
              pasteboard.changeCount == count else { return }
        guard Permissions.isGranted(.accessibility) else {
            Permissions.request(.accessibility)
            return
        }
        // The destination may differ from the copying app. Never log transformed pastes.
        let plain = autoClean ? Self.cleanURL(text) : text
        if write(.text(plain), to: pasteboard) {
            schedulePaste()
        }
    }

    private func cleanCurrentURL() {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard loaded, !isIgnored(pasteboard),
              let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL) else { return }
        let cleaned = Self.cleanURL(text)
        guard cleaned != text, pasteboard.changeCount == count else { return }
        write(.text(cleaned), to: pasteboard)
    }

    private func schedulePaste() {
        pasteWork?.cancel()
        let count = changeCount
        let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let work = DispatchWorkItem { [weak self] in
            guard self?.session != nil, NSPasteboard.general.changeCount == count,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target,
                  Permissions.isGranted(.accessibility),
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        pasteWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func notchView() -> AnyView { AnyView(ClipboardHistoryView(module: self)) }
    func widgetView() -> AnyView? { AnyView(ClipboardHistoryWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(ClipboardHistorySettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "clipboard.open", title: "Open Clipboard History", symbol: symbol,
                     keywords: ["copy", "paste"]) { Notch.open(tab: "clipboard") },
         QuickAction(id: "clipboard.cleanURL", title: "Clean Copied URL", symbol: "link",
                     keywords: ["copy", "tracking", "utm"]) { [weak self] in self?.cleanCurrentURL() },
         QuickAction(id: "clipboard.pause", title: "Pause Clipboard History", symbol: "pause.circle",
                     keywords: ["clipboard", "private", "incognito", "resume"],
                     isOn: { [weak self] in self?.paused ?? false }) { [weak self] in self?.paused.toggle() },
         QuickAction(id: "clipboard.clearNow", title: "Clear Clipboard", symbol: "clear",
                     keywords: ["clipboard", "empty", "wipe"]) { [weak self] in self?.clearSystemClipboard() }]
            + (lockEnabled ? [QuickAction(id: "clipboard.lock", title: "Lock Clipboard History", symbol: "lock",
                                          keywords: ["clipboard", "private", "hide"]) { [weak self] in self?.lock() }] : [])
    }
}

/// Thread-safe history generation, readable from the store queue and the main actor.
private final class ClipboardGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var current: Int { lock.withLock { value } }
    @discardableResult func bump() -> Int { lock.withLock { value &+= 1; return value } }
    func isCurrent(_ v: Int) -> Bool { current == v }
}

fileprivate enum ClipboardSleepClear: String, CaseIterable {
    case off, clipboard, clipboardAndHistory
    var label: String {
        switch self {
        case .off: "Do nothing"
        case .clipboard: "Clear the clipboard"
        case .clipboardAndHistory: "Clear the clipboard and unpinned history"
        }
    }
}

private enum ClipboardHistoryStore {
    static let queue = DispatchQueue(label: "app.betternotch.clipboard.history", qos: .utility)
    static let maxImageInput = 24 * 1024 * 1024
    private static let maxPNG = 4 * 1024 * 1024
    private static let logger = Logger(subsystem: "app.betternotch", category: "clipboard")

    private static func directory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("BetterNotch/clipboard", isDirectory: true)
    }

    static func load() -> [ClipboardModule.Item] {
        do {
            let directory = try directory()
            guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let decoder = PropertyListDecoder()
            return urls.filter { $0.pathExtension == "plist" }.compactMap { url in
                do {
                    let item = try decoder.decode(ClipboardModule.Item.self, from: Data(contentsOf: url))
                    return url.deletingPathExtension().lastPathComponent == item.id.uuidString ? item : nil
                } catch {
                    logger.error("Could not read a clipboard history entry")
                    return nil
                }
            }
        } catch {
            logger.error("Could not load clipboard history")
            return []
        }
    }

    static func hasSavedItems() -> Bool { savedCount() > 0 }

    static func savedCount() -> Int {
        guard let directory = try? directory(),
              let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return 0 }
        return urls.filter { $0.pathExtension == "plist" }.count
    }

    static func deleteAll() {
        guard let directory = try? directory(),
              let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in urls where url.pathExtension == "plist" { try? FileManager.default.removeItem(at: url) }
    }

    static func save(_ item: ClipboardModule.Item?, removing ids: Set<UUID>) {
        do {
            let directory = try directory()
            if let item {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try encoder.encode(item).write(to: directory.appendingPathComponent("\(item.id.uuidString).plist"),
                                               options: .atomic)
            }
            for id in ids {
                let url = directory.appendingPathComponent("\(id.uuidString).plist")
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
        } catch {
            logger.error("Could not update clipboard history on disk")
        }
    }

    static func png(from data: Data) -> (data: Data, preview: Data?)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_000_000 else { return nil }
        let png: Data
        if CGImageSourceGetType(source) == UTType.png.identifier as CFString {
            guard data.count <= maxPNG else { return nil }
            png = data
        } else {
            guard let converted = renderPNG(from: source, maxSize: max(width, height)), converted.count <= maxPNG else { return nil }
            png = converted
        }
        return (png, renderPNG(from: source, maxSize: 48))
    }

    private static func renderPNG(from source: CGImageSource, maxSize: Int) -> Data? {
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize
        ] as CFDictionary),
              let buffer = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return buffer as Data
    }
}

private struct ClipboardFilterKey: Equatable {
    let query: String
    let revision: Int
}

private struct ClipboardHistoryView: View {
    @ObservedObject var module: ClipboardModule
    @State private var search = ""
    /// Row under the pointer or picked with the arrow keys; drives the highlight and the preview.
    @State private var current: UUID?
    /// Filtered, pinned-first list. Cached so hovering does not re-scan the whole history.
    @State private var ordered: [ClipboardModule.Item]

    init(module: ClipboardModule) {
        self.module = module
        _ordered = State(initialValue: Self.filter(module.items, query: ""))
    }

    var body: some View {
        if module.isLocked {
            ClipboardLockedView(module: module)
        } else {
            content
                .task(id: ClipboardFilterKey(query: search.trimmingCharacters(in: .whitespacesAndNewlines),
                                             revision: module.revision)) {
                    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Debounce typing; history changes with an empty query apply at once.
                    if !query.isEmpty {
                        try? await Task.sleep(for: .milliseconds(120))
                        guard !Task.isCancelled else { return }
                    }
                    ordered = Self.filter(module.items, query: query)
                    if let current, !ordered.contains(where: { $0.id == current }) { self.current = nil }
                }
        }
    }

    private static func filter(_ items: [ClipboardModule.Item], query: String) -> [ClipboardModule.Item] {
        let matches = query.isEmpty ? items : items.filter { $0.matches(query) }
        return matches.filter(\.isPinned) + matches.filter { !$0.isPinned }
    }

    private func move(_ step: Int) {
        guard !ordered.isEmpty else { return }
        let index = ordered.firstIndex { $0.id == current }.map { $0 + step } ?? (step > 0 ? 0 : ordered.count - 1)
        current = ordered[max(0, min(ordered.count - 1, index))].id
    }

    private var emptyText: String {
        if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "No matching items." }
        return module.paused ? "Recording is paused. New copies are not saved." : "Copied items appear here."
    }

    private var content: some View {
        let focused = ordered.first { $0.id == current } ?? ordered.first
        return VStack(spacing: 6) {
            NotchHeader("Clipboard", subtitle: "\(module.items.count) items") {
                if module.paused {
                    NotchChip("Paused", symbol: "pause.circle.fill", tint: Theme.orange) { module.paused = false }
                        .notchHelp("Recording is paused. Click to resume.")
                }
            } trailing: {
                if module.lockEnabled {
                    NotchIconButton(symbol: "lock", size: 22, help: "Lock history") { module.lock() }
                }
            }
            HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
                        .accessibilityHidden(true)
                    TextField("Search clipboard history", text: $search)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search clipboard history")
                        .onSubmit { if let focused { module.copy(focused, allowPaste: true) } }
                        .onKeyPress(.downArrow) { move(1); return .handled }
                        .onKeyPress(.upArrow) { move(-1); return .handled }
                        .onKeyPress(.escape) {
                            guard !search.isEmpty else { return .ignored }
                            search = ""
                            return .handled
                        }
                }
                .padding(.horizontal, 10).frame(height: 28)
                .background(Theme.card, in: Capsule())

                if ordered.isEmpty {
                    Text(emptyText)
                        .foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(ordered) { item in
                                    row(item, highlighted: item.id == (current ?? focused?.id))
                                        .id(item.id)
                                }
                            }
                        }
                        .onChange(of: current) {
                            if let current { proxy.scrollTo(current) }
                        }
                    }
                }
            }
            if module.showPreview, let focused {
                NotchVDivider()
                ClipboardPreviewPane(item: focused)
                    .frame(width: 230)
                    .frame(maxHeight: .infinity)
            }
            }
        }
        .font(.system(size: 12))
    }

    private func row(_ item: ClipboardModule.Item, highlighted: Bool) -> some View {
        HStack(spacing: 6) {
            Button { module.copy(item, allowPaste: true) } label: {
                ClipboardHistoryLabel(item: item)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .notchHelp(module.pasteOnClick ? "Paste \(item.title)" : "Copy \(item.title)")
            .accessibilityLabel("\(module.pasteOnClick ? "Paste" : "Copy") \(item.title)")
            NotchIconButton(symbol: item.isPinned ? "pin.fill" : "pin",
                            help: item.isPinned ? "Unpin" : "Pin",
                            tint: item.isPinned ? Theme.blue : .white) { module.togglePin(item) }
                .accessibilityLabel(item.isPinned ? "Unpin item" : "Pin item")
            NotchIconButton(symbol: "trash", help: "Delete") { module.delete(item) }
                .accessibilityLabel("Delete item")
        }
        .padding(.trailing, 4)
        .background(highlighted ? Theme.blue.opacity(0.28) : Theme.row, in: RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous))
        .onHover { inside in
            if inside { current = item.id }
        }
    }
}

private struct ClipboardLockedView: View {
    @ObservedObject var module: ClipboardModule

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.fill").font(.system(size: 26)).foregroundStyle(Theme.accent)
            Text("Clipboard history is locked").font(.system(size: 13, weight: .semibold))
            Text("\(module.items.count) items hidden. Copying still works and keeps being recorded.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            if let error = module.lockError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10)).foregroundStyle(.orange)
                    .multilineTextAlignment(.center).lineLimit(3)
            }
            Button("Unlock") { module.unlock() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Larger look at the hovered item: full text, the image itself, or the file list, plus where it came from.
private struct ClipboardPreviewPane: View {
    let item: ClipboardModule.Item

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                switch item.content {
                case .text(let text):
                    ScrollView {
                        Text(String(text.prefix(4000)))
                            .font(.system(size: 11, design: Self.looksLikeCode(text) ? .monospaced : .default))
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .textSelection(.enabled)
                    }
                case .image(let data):
                    if let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .files(let urls):
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(urls.prefix(50), id: \.self) { url in
                                HStack(spacing: 6) {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                        .resizable().frame(width: 16, height: 16)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(url.lastPathComponent).lineLimit(1)
                                        Text(url.deletingLastPathComponent().path).lineLimit(1).truncationMode(.middle)
                                            .font(.system(size: 9)).foregroundStyle(Theme.tertiary)
                                    }
                                }
                                .font(.system(size: 11))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            HStack(spacing: 5) {
                if let id = item.sourceApp, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 13, height: 13)
                    Text(InputAppList.name(for: id)).lineLimit(1)
                    Text("·")
                }
                Text(item.copiedAt, style: .relative) + Text(" ago")
                Spacer(minLength: 2)
                Text(detail).monospacedDigit()
            }
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.tertiary)
            .environment(\.locale, BNFormat.locale)
        }
        .padding(8)
        .background(Theme.row, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var detail: String {
        switch item.content {
        case .text(let t):
            let lines = t.split(separator: "\n", omittingEmptySubsequences: false).count
            return lines > 1 ? "\(t.count) chars · \(lines) lines" : "\(t.count) chars"
        case .image(let data):
            // Header-only read: no full decode on every hover.
            if let source = CGImageSourceCreateWithData(data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
                return "\(w)×\(h)"
            }
            return BNFormat.bytes(Int64(data.count))
        case .files(let urls): return urls.count == 1 ? "1 file" : "\(urls.count) files"
        }
    }

    private static func looksLikeCode(_ text: String) -> Bool {
        let markers = ["{", "}", ";", "=>", "func ", "let ", "def ", "</"]
        return text.contains("\n") && markers.filter { text.contains($0) }.count >= 2
    }
}

private struct ClipboardHistoryWidget: View {
    @ObservedObject var module: ClipboardModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !titled { NotchLabel(text: module.title) }
            if module.isLocked {
                Button { module.unlock() } label: {
                    Label("Locked · Unlock", systemImage: "lock.fill")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.secondary)
                .notchHelp("Unlock clipboard history with Touch ID or your password")
                if let error = module.lockError {
                    Text(error).font(.system(size: 9)).foregroundStyle(.orange).lineLimit(2).notchHelp(error)
                }
            } else {
                if module.items.isEmpty {
                    Text(module.paused ? "Recording paused" : "No copied items").foregroundStyle(Theme.secondary)
                }
                ForEach(module.items.prefix(3)) { item in
                    Button { module.copy(item, allowPaste: true) } label: {
                        ClipboardHistoryLabel(item: item)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .notchHelp("Copy \(item.title)")
                }
            }
        }
        .font(.system(size: 11))
    }
}

private struct ClipboardHistoryLabel: View {
    let item: ClipboardModule.Item

    var body: some View {
        Label {
            Text(item.title)
        } icon: {
            if let data = item.preview, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 19, height: 15)
            } else {
                Image(systemName: item.symbol)
                    .frame(width: 19)
            }
        }
    }
}

private struct ClipboardHistorySettings: View {
    @ObservedObject var module: ClipboardModule
    @State private var confirmClear = false
    @State private var confirmDiskDelete = false
    /// A lower limit that would delete items right away waits here for confirmation.
    @State private var pendingLimit: Int?

    private var limitChoices: [Int] {
        Array(Set([25, 50, 100, 200, 300, 500, module.limit])).sorted()
    }

    private var limitBinding: Binding<Int> {
        Binding(get: { module.limit }, set: { newValue in
            if module.itemsDropped(byLimit: newValue) > 0 {
                pendingLimit = newValue
            } else {
                module.limit = newValue
                module.trimHistory()
            }
        })
    }

    var body: some View {
        Form {
            Section("History") {
                Picker("Keep up to", selection: limitBinding) {
                    ForEach(limitChoices, id: \.self) { Text("\($0) items").tag($0) }
                }
                .confirmationDialog("Lower the history limit?",
                                    isPresented: Binding(get: { pendingLimit != nil }, set: { if !$0 { pendingLimit = nil } })) {
                    Button("Delete Oldest Items", role: .destructive) {
                        if let value = pendingLimit {
                            module.limit = value
                            module.trimHistory()
                        }
                        pendingLimit = nil
                    }
                    Button("Cancel", role: .cancel) { pendingLimit = nil }
                } message: {
                    if let value = pendingLimit {
                        let n = module.itemsDropped(byLimit: value)
                        Text("\(n) oldest unpinned \(n == 1 ? "item" : "items") will be deleted now.")
                    }
                }
                Text("Pinned items are kept when history is trimmed. Texts over 2 MB are not recorded.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Pause recording", isOn: $module.paused)
                Toggle("Automatically remove tracking parameters from copied links", isOn: $module.autoClean)
                Stepper(module.autoClearMinutes == 0 ? "Auto-clear clipboard: Off" : "Auto-clear clipboard: \(module.autoClearMinutes) min",
                        value: $module.autoClearMinutes, in: 0...120)
                Text("Auto-clear empties the system clipboard. Saved history stays available.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Paste when selecting a history item", isOn: $module.pasteOnClick)
                if !Permissions.isGranted(.accessibility) {
                    Button("Grant Accessibility for pasting") { Permissions.request(.accessibility) }
                }
                Toggle("Show a preview of the hovered item", isOn: $module.showPreview)
                Button("Clear unpinned history…") { confirmClear = true }
                    .confirmationDialog("Remove all unpinned items?", isPresented: $confirmClear) {
                        Button("Clear History", role: .destructive) { module.clearHistory(keepPinned: true) }
                    } message: {
                        Text("Pinned items stay. This can’t be undone.")
                    }
            }
            Section("Privacy") {
                Toggle("Lock history with Touch ID or your password",
                       isOn: Binding(get: { module.lockEnabled }, set: { module.setLockEnabled($0) }))
                if module.isLocked {
                    Text("History is locked. Turning the lock off asks for Touch ID or your password.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = module.lockError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                if module.lockEnabled {
                    Picker("Lock again", selection: $module.lockAfterMinutes) {
                        Text("Only on sleep or screen lock").tag(0)
                        Text("After 1 minute").tag(1)
                        Text("After 5 minutes").tag(5)
                        Text("After 15 minutes").tag(15)
                        Text("After 1 hour").tag(60)
                    }
                }
                Text("This is a UI lock only: it hides history inside Better Notch (notch, Dashboard, Command Bar) and locks again on sleep or screen lock. It does not encrypt anything — the system clipboard stays readable by other apps, and history saved on disk is a plain file protected only by your macOS account.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("When the Mac sleeps or locks", selection: $module.sleepClear) {
                    ForEach(ClipboardSleepClear.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            Section("Storage") {
                Toggle("Save history on disk", isOn: $module.persistHistory)
                    .onChange(of: module.persistHistory) { module.persistenceChanged() }
                Text(module.persistHistory
                     ? "History is written to ~/Library/Application Support/BetterNotch/clipboard (folder readable only by you) and survives restarts. Deleting or clearing items removes their files."
                     : "History lives in memory only and is gone when Better Notch quits. Files saved earlier are kept untouched until you delete them.")
                    .font(.caption).foregroundStyle(.secondary)
                if let count = module.diskItemCount, count > 0 {
                    LabeledContent("Saved on disk", value: count == 1 ? "1 item" : "\(count) items")
                    if !module.persistHistory {
                        Button("Delete saved history files…", role: .destructive) { confirmDiskDelete = true }
                            .confirmationDialog("Delete \(count) saved items from disk?", isPresented: $confirmDiskDelete) {
                                Button("Delete Files", role: .destructive) { module.deleteDiskHistory() }
                            }
                    }
                }
            }
            .onAppear { module.refreshDiskCount() }
            InputAppListEditor(title: "Never record copies from", storageKey: prefKey("clipboard", "ignoredApps"),
                               defaultValue: ClipboardModule.defaultIgnoredApps)
            Section("Shortcuts") {
                LabeledContent("Open Clipboard History") {
                    ShortcutRecorder(key: ClipboardModule.openKey, defaultShortcut: ClipboardModule.defaultOpen) { _ in
                        module.bindShortcuts()
                    }
                }
                LabeledContent("Paste as Plain Text") {
                    ShortcutRecorder(key: ClipboardModule.plainKey, defaultShortcut: ClipboardModule.defaultPlain) { _ in
                        module.bindShortcuts()
                    }
                }
                if module.openShortcutConflict || module.plainShortcutConflict {
                    Label("\(module.openShortcutConflict && module.plainShortcutConflict ? "Both shortcuts are" : "A shortcut is") already used by another app or feature. Record a different one.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Text("Pasting as plain text replaces the current clipboard with its text representation and needs Accessibility.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
