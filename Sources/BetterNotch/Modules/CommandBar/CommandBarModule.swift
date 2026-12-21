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
    let summary = "Search apps, actions and the clipboard from one field. Calculator built in."
    let hasNotchTab = false

    @AppStorage(prefKey("commandbar", "apps")) fileprivate var searchApps = true
    @AppStorage(prefKey("commandbar", "actions")) fileprivate var searchActions = true
    @AppStorage(prefKey("commandbar", "clipboard")) fileprivate var searchClipboard = true
    @AppStorage(prefKey("commandbar", "calculator")) fileprivate var useCalculator = true
    @AppStorage(prefKey("commandbar", "links")) fileprivate var openLinks = true
    @AppStorage(prefKey("commandbar", "web")) fileprivate var searchWeb = true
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
        let perform: () -> Void
    }

    @Published fileprivate var query = "" {
        didSet { if query != oldValue { refresh(resetSelection: true) } }
    }
    @Published fileprivate private(set) var results: [Result] = []
    @Published fileprivate private(set) var selection = 0

    private var running = false
    private var shortcut: HotKey?
    private var panel: CommandBarPanel?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var indexTask: Task<Void, Never>?
    private var clipboardObserver: AnyCancellable?
    private var apps: [CommandBarApp] = []
    private var lastAppScan: Date?
    private var recents: [String] = []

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
        indexTask?.cancel()
        indexTask = nil
        apps = []
        lastAppScan = nil
        dismiss()
    }

    fileprivate func bindShortcut() {
        shortcut = nil
        guard running, let choice = Shortcut.load(Self.shortcutKey, default: Self.defaultShortcut) else { return }
        shortcut = HotKey(keyCode: choice.keyCode, modifiers: choice.flags) { [weak self] in
            guard let self, self.running else { return }
            if self.panel == nil { self.show() } else { self.dismiss() }
        }
    }

    private func refreshApps() {
        guard searchApps, indexTask == nil, lastAppScan.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        indexTask = Task { [weak self] in
            let scan = Task.detached(priority: .utility) { CommandBarApp.findInstalled() }
            let apps = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.indexTask = nil
            self.apps = apps
            self.lastAppScan = Date()
            self.refresh()
        }
    }

    private func show() {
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
        }

        let host = NSHostingView(rootView: CommandBarView(module: self))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame, display: false)
        installMonitors()
        panel.makeKeyAndOrderFront(nil)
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
                switch keyCode {
                case kVK_Escape: self.dismiss()
                case kVK_UpArrow: self.moveSelection(by: -1)
                case kVK_DownArrow: self.moveSelection(by: 1)
                case kVK_Return, kVK_ANSI_KeypadEnter:
                    if self.results.indices.contains(self.selection) { self.run(self.results[self.selection]) }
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
        query = ""
        results = []
    }

    private func moveSelection(by step: Int) {
        guard !results.isEmpty else { return }
        selection = max(0, min(results.count - 1, selection + step))
    }

    fileprivate func run(_ result: Result) {
        if result.remembers {
            recents.removeAll { $0 == result.id }
            recents.insert(result.id, at: 0)
            recents = Array(recents.prefix(20))
            savedRecents = try? JSONEncoder().encode(recents)
        }
        dismiss()
        result.perform()
    }

    fileprivate func sourcesChanged() {
        if running { refreshApps() }
        refresh(resetSelection: true)
    }

    private func refresh(resetSelection: Bool = false) {
        guard panel != nil else { return }
        let previous = results.indices.contains(selection) ? results[selection].id : nil
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let recentScores = Dictionary(recents.enumerated().map { ($0.element, 20 - $0.offset) },
                                      uniquingKeysWith: max)
        let words = Self.normalized(text).split(whereSeparator: \.isWhitespace).map(String.init)
        let matches = candidates().compactMap { result -> (Result, Int)? in
            guard let score = Self.score(result, words: words) else { return nil }
            return (result, score + (recentScores[result.id] ?? 0))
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
        updated.append(contentsOf: matches.prefix(40).map(\.0))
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
            candidates += registry.allQuickActions.filter { actionIDs.insert($0.id).inserted }.map { action in
                Result(id: "action:\(action.id)", title: action.title, source: "Quick Action", symbol: action.symbol,
                       terms: action.keywords, perform: action.perform)
            }
        }
        if searchClipboard, registry.isEnabled("clipboard"), let clipboard = registry.module("clipboard") as? ClipboardModule {
            candidates += clipboard.items.map { item in
                Result(id: "clipboard:\(item.id)", title: item.title, source: "Copy from Clipboard", symbol: item.symbol,
                       clipboardItem: item) { [weak clipboard] in
                    clipboard?.copy(item)
                }
            }
        }
        return candidates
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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.accent)
                TextField("Search apps, actions, and more…", text: $module.query)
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
                ContentUnavailableView(module.query.isEmpty ? "No sources available" : "No results",
                                       systemImage: "magnifyingglass")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(module.results.enumerated()), id: \.element.id) { index, result in
                                let selected = index == module.selection
                                Button { module.run(result) } label: {
                                    HStack(spacing: 11) {
                                        Image(systemName: result.symbol)
                                            .foregroundStyle(selected ? Theme.accent : Theme.secondary)
                                            .frame(width: 19)
                                        Text(result.title).lineLimit(1)
                                        Spacer(minLength: 10)
                                        Text(result.source).font(.system(size: 11))
                                            .foregroundStyle(Theme.secondary)
                                    }
                                    .font(.system(size: 13, weight: .medium))
                                    .padding(.horizontal, 11)
                                    .frame(height: 38)
                                    .background(selected ? Theme.cardHover : .clear, in: RoundedRectangle(cornerRadius: 7))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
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
                Spacer()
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
            LabeledContent("Open Command Bar") {
                ShortcutRecorder(key: CommandBarModule.shortcutKey, defaultShortcut: CommandBarModule.defaultShortcut) { _ in
                    module.bindShortcut()
                }
            }
            Section("Sources") {
                Toggle("Installed apps", isOn: $module.searchApps).onChange(of: module.searchApps) { module.sourcesChanged() }
                Toggle("Module quick actions", isOn: $module.searchActions)
                Toggle("Clipboard history", isOn: $module.searchClipboard)
                Toggle("Calculator and unit conversions", isOn: $module.useCalculator)
                Toggle("Open URLs", isOn: $module.openLinks)
                Toggle("Web search", isOn: $module.searchWeb)
            }
        }
        .formStyle(.grouped)
    }
}
