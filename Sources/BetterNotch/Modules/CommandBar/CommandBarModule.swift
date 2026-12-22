import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

@MainActor
final class CommandBarModule: NSObject, NotchModule, ObservableObject, NSWindowDelegate {
    let id = "commandbar"
    let title = "Command Bar"
    let symbol = "command"
    let category = ModuleCategory.utilities
    let summary = "Search apps, files, windows, menu commands, snippets, emoji, actions and the clipboard from one field. Calculator built in."
    let hasNotchTab = false

    @AppStorage(prefKey("commandbar", "apps")) fileprivate var searchApps = true
    @AppStorage(prefKey("commandbar", "actions")) fileprivate var searchActions = true
    @AppStorage(prefKey("commandbar", "clipboard")) fileprivate var searchClipboard = true
    @AppStorage(prefKey("commandbar", "calculator")) fileprivate var useCalculator = true
    @AppStorage(prefKey("commandbar", "links")) fileprivate var openLinks = true
    @AppStorage(prefKey("commandbar", "web")) fileprivate var searchWeb = true
    @AppStorage(prefKey("commandbar", "files")) fileprivate var searchFiles = true
    @AppStorage(prefKey("commandbar", "windows")) fileprivate var searchWindows = true
    @AppStorage(prefKey("commandbar", "menus")) fileprivate var searchMenus = true
    @AppStorage(prefKey("commandbar", "snippets")) fileprivate var searchSnippets = true
    @AppStorage(prefKey("commandbar", "emoji")) fileprivate var searchEmoji = true
    @AppStorage(prefKey("commandbar", "recents")) private var savedRecents: Data?

    fileprivate static let shortcutKey = prefKey("commandbar", "shortcut")
    fileprivate static let defaultShortcut = Shortcut(keyCode: UInt32(kVK_Space), modifiers: NSEvent.ModifierFlags.option.rawValue)
    private static let width: CGFloat = 640
    private static let height: CGFloat = 402

    fileprivate struct Result: Identifiable {
        let id: String
        let title: String
        let source: String
        let symbol: String
        var terms: [String] = []
        var clipboardItem: ClipboardModule.Item? = nil
        var remembers = true
        /// Emoji results show their glyph instead of an SF Symbol.
        var glyph: String? = nil
        /// Secondary action on ⌘↩ (reveal in Finder, copy instead of paste…).
        var alternateLabel: String? = nil
        var alternate: (() -> Void)? = nil
        /// Score adjustment so broad sources (menus, files) rank below exact apps and actions.
        var bias = 0
        /// Toggle actions: current state, read only for rows on screen.
        var isOn: (() -> Bool)? = nil
        let perform: () -> Void
    }

    @Published fileprivate var query = "" {
        didSet {
            guard query != oldValue else { return }
            refresh(resetSelection: true)
            updateFileSearch()
        }
    }
    @Published fileprivate private(set) var results: [Result] = []
    @Published fileprivate var selection = 0
    /// True when the saved shortcut could not be registered (another app owns it).
    @Published fileprivate private(set) var shortcutConflict = false
    /// True while the installed-app scan runs, so the empty state can say so.
    @Published fileprivate private(set) var indexing = false

    private var running = false
    private var shortcut: HotKey?
    private var panel: CommandBarPanel?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var indexTask: Task<Void, Never>?
    private var clipboardObserver: AnyCancellable?
    private var clipboardLockObserver: AnyCancellable?
    private var apps: [CommandBarApp] = []
    private var lastAppScan: Date?
    private var recents: [String] = []
    private let fileSearch = CommandBarFileSearch()
    private var fileHits: [CommandBarFileSearch.Hit] = []
    private var windowEntries: [CommandBarWindowEntry] = []
    private var menuEntries: [CommandBarMenuEntry] = []
    private var menuAppName = ""
    private var windowTask: Task<Void, Never>?
    private var menuTask: Task<Void, Never>?
    private var emojiTask: Task<Void, Never>?
    private static var emojiIndex: [CommandBarEmoji]?

    func start() {
        guard !running else { return }
        running = true
        if let savedRecents { recents = (try? JSONDecoder().decode([String].self, from: savedRecents)) ?? [] }
        bindShortcut()
        refreshApps()
    }

    func stop() {
        running = false
        shortcut = nil
        shortcutConflict = false
        indexTask?.cancel()
        indexTask = nil
        indexing = false
        emojiTask?.cancel()
        emojiTask = nil
        apps = []
        lastAppScan = nil
        dismiss()
    }

    fileprivate func bindShortcut() {
        shortcut = nil
        shortcutConflict = false
        guard running, let choice = Shortcut.load(Self.shortcutKey, default: Self.defaultShortcut) else { return }
        shortcut = HotKey(keyCode: choice.keyCode, modifiers: choice.flags) { [weak self] in
            guard let self, self.running else { return }
            self.toggle()
        }
        shortcutConflict = shortcut == nil
    }

    fileprivate func toggle() {
        guard running else { return }
        if panel == nil { show() } else { dismiss() }
    }

    private func refreshApps() {
        guard searchApps, indexTask == nil, lastAppScan.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        indexing = apps.isEmpty
        indexTask = Task { [weak self] in
            let scan = Task.detached(priority: .utility) { CommandBarApp.findInstalled() }
            let apps = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.indexTask = nil
            self.indexing = false
            self.apps = apps
            self.lastAppScan = Date()
            self.refresh()
        }
    }

    private func show() {
        // The panel never activates Better Notch, so this stays the app the user is working in.
        let target = NSWorkspace.shared.frontmostApplication
        loadDynamicSources(target: target)
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let frame = CGRect(x: visible.midX - Self.width / 2, y: visible.midY - Self.height / 2,
                           width: Self.width, height: Self.height)
        let panel = CommandBarPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
        panel.delegate = self
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        self.panel = panel

        query = ""
        refresh(resetSelection: true)
        refreshApps()
        if let clipboard = ModuleRegistry.shared.module("clipboard") as? ClipboardModule {
            clipboardObserver = clipboard.$items.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refresh()
            }
            // @Published emits before the value changes, so act on the emitted value: purge clipboard rows
            // synchronously the moment history locks, then rebuild once the new state is visible.
            clipboardLockObserver = clipboard.$isLocked.dropFirst().sink { [weak self] locked in
                guard let self else { return }
                if locked { self.purgeClipboardResults() }
                DispatchQueue.main.async { [weak self] in self?.refresh() }
            }
        }

        let host = NSHostingView(rootView: CommandBarView(module: self))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame, display: false)
        installMonitors()
        panel.makeKeyAndOrderFront(nil)
    }

    private func loadDynamicSources(target: NSRunningApplication?) {
        fileSearch.onResults = { [weak self] hits in
            guard let self, self.panel != nil else { return }
            self.fileHits = hits
            self.refresh()
        }
        if searchWindows && Permissions.isGranted(.accessibility) {
            windowTask = Task { [weak self] in
                let entries = await CommandBarWindows.load()
                guard !Task.isCancelled, let self, self.panel != nil else { return }
                self.windowEntries = entries
                self.refresh()
            }
        }
        if searchMenus, Permissions.isGranted(.accessibility), let target,
           target.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            let pid = target.processIdentifier
            menuAppName = target.localizedName ?? "App"
            menuTask = Task { [weak self] in
                let entries = await Task.detached(priority: .userInitiated) { CommandBarMenus.collect(pid: pid) }.value
                guard !Task.isCancelled, let self, self.panel != nil else { return }
                self.menuEntries = entries
                self.refresh()
            }
        }
        if searchEmoji && Self.emojiIndex == nil && emojiTask == nil {
            emojiTask = Task { [weak self] in
                let index = await Task.detached(priority: .utility) { CommandBarEmojiIndex.build() }.value
                Self.emojiIndex = index
                guard !Task.isCancelled else { return }
                self?.emojiTask = nil
                self?.refresh()
            }
        }
    }

    private func updateFileSearch() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard panel != nil, searchFiles, !text.hasPrefix(":"), !text.hasPrefix(">"),
              CommandBarMath.answer(for: text) == nil, Self.webURL(text) == nil else {
            fileSearch.search("")
            fileHits = []
            return
        }
        fileSearch.search(text)
    }

    private func installMonitors() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown)) { [weak self] event in
            let keyCode = event.type == .keyDown ? Int(event.keyCode) : nil
            let window = event.window
            let handled = MainActor.assumeIsolated {
                guard let self, let panel = self.panel else { return false }
                guard let keyCode else {
                    if window !== panel { self.dismiss() }
                    return false
                }
                guard panel.isKeyWindow, (panel.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
                let control = event.modifierFlags.intersection([.command, .option, .control, .shift]) == .control
                switch keyCode {
                case kVK_Escape:
                    // First Escape clears a typed query, the second closes.
                    if self.query.isEmpty { self.dismiss() } else { self.query = "" }
                case kVK_UpArrow: self.moveSelection(by: -1)
                case kVK_DownArrow: self.moveSelection(by: 1)
                case kVK_ANSI_P where control: self.moveSelection(by: -1)
                case kVK_ANSI_N where control: self.moveSelection(by: 1)
                case kVK_PageUp: self.moveSelection(by: -8)
                case kVK_PageDown: self.moveSelection(by: 8)
                case kVK_Return, kVK_ANSI_KeypadEnter:
                    guard self.results.indices.contains(self.selection) else { break }
                    let result = self.results[self.selection]
                    if event.modifierFlags.contains(.command), result.alternate != nil {
                        self.run(result, alternate: true)
                    } else {
                        self.run(result)
                    }
                default: return false
                }
                return true
            }
            return handled ? nil : event
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === panel { dismiss() }
    }

    private func dismiss() {
        let closing = panel
        panel = nil
        closing?.delegate = nil
        closing?.close()
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
        clipboardObserver = nil
        clipboardLockObserver = nil
        windowTask?.cancel(); windowTask = nil
        menuTask?.cancel(); menuTask = nil
        fileSearch.stop()
        fileHits = []
        windowEntries = []
        menuEntries = []
        query = ""
        results = []
    }

    private func moveSelection(by step: Int) {
        guard !results.isEmpty else { return }
        selection = max(0, min(results.count - 1, selection + step))
    }

    private var clipboardLocked: Bool {
        (ModuleRegistry.shared.module("clipboard") as? ClipboardModule)?.isLocked ?? true
    }

    private func purgeClipboardResults() {
        let previous = results.indices.contains(selection) ? results[selection].id : nil
        results.removeAll { $0.clipboardItem != nil }
        selection = results.firstIndex { $0.id == previous } ?? 0
    }

    fileprivate func run(_ result: Result, alternate: Bool = false) {
        // A row built before the history locked must not act on it.
        if result.clipboardItem != nil && clipboardLocked {
            purgeClipboardResults()
            return
        }
        if result.remembers {
            recents.removeAll { $0 == result.id }
            recents.insert(result.id, at: 0)
            recents = Array(recents.prefix(20))
            savedRecents = try? JSONEncoder().encode(recents)
        }
        dismiss()
        if alternate, let other = result.alternate { other() } else { result.perform() }
    }

    fileprivate func sourcesChanged() {
        if running { refreshApps() }
        refresh(resetSelection: true)
    }

    private func refresh(resetSelection: Bool = false) {
        guard panel != nil else { return }
        let previous = results.indices.contains(selection) ? results[selection].id : nil
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(":") && searchEmoji {
            results = emojiResults(String(text.dropFirst()), limit: 60)
            selection = resetSelection ? 0 : min(selection, max(0, results.count - 1))
            return
        }
        if text.hasPrefix(">") && searchMenus {
            let words = Self.normalized(String(text.dropFirst())).split(whereSeparator: \.isWhitespace).map(String.init)
            results = menuCandidates().compactMap { r in Self.score(r, words: words).map { (r, $0) } }
                .sorted { $0.1 > $1.1 }.prefix(60).map(\.0)
            selection = resetSelection ? 0 : min(selection, max(0, results.count - 1))
            return
        }
        let recentScores = Dictionary(recents.enumerated().map { ($0.element, 20 - $0.offset) },
                                      uniquingKeysWith: max)
        let words = Self.normalized(text).split(whereSeparator: \.isWhitespace).map(String.init)
        let matches = candidates().compactMap { result -> (Result, Int)? in
            guard let score = Self.score(result, words: words) else { return nil }
            return (result, score + result.bias + (recentScores[result.id] ?? 0))
        }
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            let order = lhs.0.title.localizedStandardCompare(rhs.0.title)
            return order == .orderedSame ? lhs.0.id < rhs.0.id : order == .orderedAscending
        }

        var updated: [Result] = []
        if useCalculator, let answer = CommandBarMath.answer(for: text) {
            updated.append(Result(id: "answer", title: answer, source: "Copy Result", symbol: "equal",
                                  remembers: false) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(answer, forType: .string)
            })
        }
        let url = openLinks ? Self.webURL(text) : nil
        if let url {
            updated.append(Result(id: "url", title: text, source: "Open URL", symbol: "link", remembers: false) {
                NSWorkspace.shared.open(url)
            })
        }
        updated.append(contentsOf: matches.prefix(50).map(\.0))
        if searchEmoji, words.count >= 1, text.count >= 3 {
            // A few emoji at the end for plain queries; ":" shows the full emoji search.
            updated.append(contentsOf: emojiResults(text, limit: 3).filter { e in !updated.contains { $0.id == e.id } })
        }
        if url == nil, searchWeb, !text.isEmpty, let search = Self.searchURL(text) {
            updated.append(Result(id: "web", title: "Search the web for “\(text)”", source: "Web", symbol: "globe",
                                  remembers: false) {
                NSWorkspace.shared.open(search)
            })
        }
        results = updated
        selection = resetSelection ? 0 : (updated.firstIndex { $0.id == previous } ?? 0)
    }

    private func candidates() -> [Result] {
        var candidates: [Result] = []
        if searchApps {
            candidates += apps.map { app in
                Result(id: "app:\(app.url.path)", title: app.name, source: "Application", symbol: "app",
                       terms: [app.url.deletingPathExtension().lastPathComponent]) {
                    NSWorkspace.shared.open(app.url)
                }
            }
        }
        let registry = ModuleRegistry.shared
        if searchActions {
            var actionIDs = Set<String>()
            candidates += registry.allQuickActions
                .filter { $0.id != "commandbar.open" && actionIDs.insert($0.id).inserted }
                .map { action in
                    Result(id: "action:\(action.id)", title: action.title, source: "Quick Action",
                           symbol: action.symbol, terms: action.keywords, isOn: action.isOn, perform: action.perform)
                }
        }
        if searchClipboard, registry.isEnabled("clipboard"), let clipboard = registry.module("clipboard") as? ClipboardModule,
           !clipboard.isLocked {
            candidates += clipboard.items.map { item in
                Result(id: "clipboard:\(item.id)", title: item.title, source: "Copy from Clipboard", symbol: item.symbol,
                       clipboardItem: item) { [weak clipboard] in
                    guard let clipboard, !clipboard.isLocked else { return }
                    clipboard.copy(item)
                }
            }
        }
        if searchFiles {
            candidates += fileHits.map { hit in
                Result(id: "file:\(hit.url.path)", title: hit.name, source: hit.folder, symbol: "doc",
                       terms: [hit.folder], alternateLabel: "Reveal in Finder",
                       alternate: { NSWorkspace.shared.activateFileViewerSelecting([hit.url]) },
                       bias: -8) {
                    NSWorkspace.shared.open(hit.url)
                }
            }
        }
        if searchWindows {
            candidates += windowEntries.map { entry in
                Result(id: "window:\(entry.pid):\(entry.window.id.index)", title: entry.window.title,
                       source: "Window · \(entry.appName)", symbol: entry.window.minimized ? "minus.square" : "macwindow",
                       terms: [entry.appName], remembers: false, bias: -2) {
                    CommandBarWindows.focus(entry)
                }
            }
        }
        if searchMenus { candidates += menuCandidates().map { var r = $0; r.bias = -10; return r } }
        if searchSnippets, registry.isEnabled("snippets"), let snippets = registry.module("snippets") as? SnippetsModule {
            candidates += snippets.snippets.map { item in
                let preview = item.text.replacingOccurrences(of: "\n", with: " ")
                return Result(id: "snippet:\(item.id)", title: "\(item.trigger)  \(preview.prefix(60))", source: "Snippet",
                              symbol: "text.badge.plus", terms: [item.trigger, String(item.text.prefix(200))],
                              alternateLabel: "Copy",
                              alternate: {
                                  let rendered = SnippetTemplate.render(item.text, clipboard: NSPasteboard.general.string(forType: .string) ?? "")
                                  NSPasteboard.general.clearContents()
                                  NSPasteboard.general.setString(rendered.text, forType: .string)
                              }) { [weak snippets] in
                    snippets?.insert(item)
                }
            }
        }
        return candidates
    }

    private func menuCandidates() -> [Result] {
        let app = menuAppName
        var seen = Set<String>()
        return menuEntries.compactMap { entry -> Result? in
            let path = (entry.path + [entry.title]).joined(separator: " › ")
            guard seen.insert(path).inserted else { return nil }
            let source = entry.shortcut.isEmpty ? app : "\(app)  \(entry.shortcut)"
            return Result(id: "menu:\(path)", title: path, source: source, symbol: "filemenu.and.selection",
                          terms: entry.path, remembers: false) {
                CommandBarMenus.press(entry.ref)
            }
        }
    }

    private func emojiResults(_ text: String, limit: Int) -> [Result] {
        guard let index = Self.emojiIndex else { return [] }
        return CommandBarEmojiIndex.search(text, in: index, limit: limit).map { emoji in
            Result(id: "emoji:\(emoji.glyph)", title: emoji.name.capitalized, source: "Emoji", symbol: "face.smiling",
                   remembers: false, glyph: emoji.glyph, alternateLabel: "Copy",
                   alternate: {
                       NSPasteboard.general.clearContents()
                       NSPasteboard.general.setString(emoji.glyph, forType: .string)
                   }) {
                if Permissions.isGranted(.accessibility) {
                    // Pastes into the app in front, then restores the previous clipboard.
                    SnippetPaster.type(emoji.glyph, cursorTail: 0, deleting: 0)
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(emoji.glyph, forType: .string)
                }
            }
        }
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .current)
    }

    private static func score(_ result: Result, words: [String]) -> Int? {
        guard !words.isEmpty else { return 0 }
        let title = normalized(result.title)
        let terms = result.terms.map(normalized)
        var total = title == words.joined(separator: " ") ? 100 : 0
        for word in words {
            let titleScore = fuzzy(word, in: title) ?? 0
            let termScore = terms.compactMap { fuzzy(word, in: $0) }.max().map { $0 / 2 } ?? 0
            let score = max(titleScore, termScore)
            if score > 0 { total += score }
            else if result.clipboardItem?.matches(word) == true { total += 12 }
            else { return nil }
        }
        return total
    }

    private static func fuzzy(_ word: String, in candidate: String) -> Int? {
        if candidate == word { return 90 }
        if candidate.hasPrefix(word) { return 75 }
        if candidate.contains(word) { return 55 }
        var remaining = word[...]
        var gap = 0
        for character in candidate {
            if character == remaining.first {
                remaining = remaining.dropFirst()
                if remaining.isEmpty { return max(1, 35 - gap) }
            } else {
                gap += 1
            }
        }
        return nil
    }

    private static func webURL(_ text: String) -> URL? {
        guard !text.isEmpty, text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        let explicit = text.contains("://")
        guard let url = URL(string: explicit ? text : "https://\(text)"),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        if !explicit {
            guard host.split(separator: ".").count >= 2,
                  host.split(separator: ".").last?.first?.isLetter == true else { return nil }
        }
        return url
    }

    private static func searchURL(_ query: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "duckduckgo.com"
        parts.path = "/"
        parts.queryItems = [URLQueryItem(name: "q", value: query)]
        return parts.url
    }

    func settingsView() -> AnyView? { AnyView(CommandBarSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        // Lets the menu bar panel open the bar; inside the bar itself the row is left out (see candidates()).
        [QuickAction(id: "commandbar.open", title: "Open Command Bar", symbol: symbol,
                     keywords: ["search", "launcher", "spotlight"]) { [weak self] in
            // Defer one turn so a menu or panel that triggered this has closed and focus is back.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.running, self.panel == nil else { return }
                    self.show()
                }
            }
        }]
    }
}

private final class CommandBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct CommandBarApp: Sendable {
    let name: String
    let url: URL

    static func findInstalled() -> [Self] {
        let manager = FileManager.default
        let directories = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                           URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                           manager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
        var apps: [Self] = []
        var seen = Set<URL>()
        for directory in directories {
            guard let files = manager.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .localizedNameKey],
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let file as URL in files {
                if Task.isCancelled { return [] }
                guard file.pathExtension.lowercased() == "app",
                      let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .localizedNameKey]),
                      values.isDirectory == true else { continue }
                files.skipDescendants()
                guard seen.insert(file.resolvingSymlinksInPath()).inserted else { continue }
                let name = values.localizedName.map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
                apps.append(Self(name: name ?? file.deletingPathExtension().lastPathComponent, url: file))
            }
        }
        return apps
    }
}

private struct CommandBarView: View {
    @ObservedObject var module: CommandBarModule
    @FocusState private var searchFocused: Bool
    @State private var hovered: String?

    private var emptyTitle: String {
        if !module.query.isEmpty { return "No results" }
        return module.indexing ? "Indexing apps…" : "Type to search"
    }

    private var emptyDetail: String {
        module.query.isEmpty
            ? "Apps, files, windows, menu commands, snippets, clipboard and actions. Try “2*21” or “5 km to mi”."
            : "Nothing matches “\(module.query)”. Check the enabled sources in Command Bar settings."
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.blue)
                TextField("Search apps, files, windows, menus…", text: $module.query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityLabel("Command Bar search")
                Text("esc").font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .padding(5)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityHidden(true)
            }
            .font(.system(size: 20))
            .padding(.horizontal, 18)
            .frame(height: 60)
            Divider()

            if module.results.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: module.query.isEmpty ? "command" : "magnifyingglass")
                        .font(.system(size: 22)).foregroundStyle(Theme.tertiary)
                    Text(emptyTitle).font(.system(size: 13, weight: .semibold))
                    Text(emptyDetail).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(module.results.enumerated()), id: \.element.id) { index, result in
                                let selected = index == module.selection
                                Button { module.run(result) } label: {
                                    HStack(spacing: 11) {
                                        if let glyph = result.glyph {
                                            Text(glyph).font(.system(size: 17)).frame(width: 19)
                                        } else {
                                            Image(systemName: result.symbol)
                                                .foregroundStyle(selected ? Theme.blue : Theme.secondary)
                                                .frame(width: 19)
                                        }
                                        Text(result.title).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 10)
                                        if let isOn = result.isOn {
                                            let on = isOn()
                                            Text(on ? "On" : "Off")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(on ? Color.black : Theme.secondary)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(Capsule().fill(on ? Theme.green : Theme.card))
                                        }
                                        Text(result.source).font(.system(size: 11)).lineLimit(1).truncationMode(.head)
                                            .foregroundStyle(Theme.secondary)
                                    }
                                    .font(.system(size: 13, weight: .medium))
                                    .padding(.horizontal, 11)
                                    .frame(height: 38)
                                    .background(selected ? Theme.blue.opacity(0.28) : (hovered == result.id ? Theme.rowHover : .clear),
                                                in: RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .notchHelp(result.title)
                                .onHover { inside in
                                    if inside { hovered = result.id } else if hovered == result.id { hovered = nil }
                                }
                                .accessibilityLabel("\(result.title), \(result.source)")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .id(result.id)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: module.results.indices.contains(module.selection) ? module.results[module.selection].id : nil) {
                        if module.results.indices.contains(module.selection) {
                            proxy.scrollTo(module.results[module.selection].id)
                        }
                    }
                }
            }

            Divider()
            HStack(spacing: 15) {
                Label("Navigate", systemImage: "arrow.up.arrow.down")
                Label("Run", systemImage: "return")
                if module.results.indices.contains(module.selection), let alt = module.results[module.selection].alternateLabel {
                    Text("⌘↩ \(alt)")
                }
                Spacer()
                Text(": emoji   > menu").foregroundStyle(Theme.tertiary)
                Text(module.title)
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.secondary)
            .padding(.horizontal, 18)
            .frame(height: 33)
        }
        .background(Color(red: 0.091, green: 0.098, blue: 0.105))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.stroke).allowsHitTesting(false))
        .notchStyle()
        .onAppear { DispatchQueue.main.async { searchFocused = true } }
    }
}

private struct CommandBarSettings: View {
    @ObservedObject var module: CommandBarModule

    var body: some View {
        Form {
            Section("Shortcut") {
                LabeledContent("Open Command Bar") {
                    ShortcutRecorder(key: CommandBarModule.shortcutKey, defaultShortcut: CommandBarModule.defaultShortcut) { _ in
                        module.bindShortcut()
                    }
                }
                if module.shortcutConflict {
                    Label("This shortcut is already used by another app or feature. Record a different one.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section("Sources") {
                Toggle("Installed apps", isOn: $module.searchApps).onChange(of: module.searchApps) { module.sourcesChanged() }
                Toggle("Module quick actions", isOn: $module.searchActions)
                Toggle("Clipboard history", isOn: $module.searchClipboard)
                Toggle("Calculator and unit conversions", isOn: $module.useCalculator)
                Toggle("Open URLs", isOn: $module.openLinks)
                Toggle("Web search", isOn: $module.searchWeb)
                Toggle("Files (Spotlight, your home folder)", isOn: $module.searchFiles)
                Toggle("Open windows", isOn: $module.searchWindows)
                Toggle("Menu commands of the app in front", isOn: $module.searchMenus)
                Toggle("Snippets", isOn: $module.searchSnippets)
                Toggle("Emoji", isOn: $module.searchEmoji)
            }
            Section("Tips") {
                Text("Start with “:” to search emoji only, or “>” to search the menus of the app you were using. ⌘↩ runs the secondary action: reveal a file in Finder, or copy a snippet or emoji instead of typing it. Use ↑↓ or ⌃P/⌃N to move; Esc clears the query, then closes. The calculator handles + − × ÷ ^ %, parentheses and km, m, cm, mm, mi, ft, in, kg, g, lb, oz, L, mL, gal, °C/°F conversions (“5 km to mi”). Start with “=” to evaluate a bare number.")
                    .font(.caption).foregroundStyle(.secondary)
                if !Permissions.isGranted(.accessibility) {
                    Button("Grant Accessibility for windows, menus and typing") { Permissions.request(.accessibility) }
                }
            }
        }
        .formStyle(.grouped)
    }
}
