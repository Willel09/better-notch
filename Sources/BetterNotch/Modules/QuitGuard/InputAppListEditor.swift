import SwiftUI
import AppKit

/// Shared editor for a comma-separated list of bundle IDs stored in UserDefaults (used by Quit Guard and Mouse).
struct InputAppListEditor: View {
    let title: String
    @AppStorage private var raw: String
    @State private var running: [(id: String, name: String)] = []

    init(title: String, storageKey: String, defaultValue: String = "") {
        self.title = title
        _raw = AppStorage(wrappedValue: defaultValue, storageKey)
    }

    private var ids: [String] { InputAppList.parse(raw) }

    var body: some View {
        Section(title) {
            if ids.isEmpty {
                Text("No apps in this list.").foregroundStyle(.secondary)
            }
            ForEach(ids, id: \.self) { id in
                HStack {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "app.dashed").frame(width: 18, height: 18)
                    }
                    Text(InputAppList.name(for: id))
                    Spacer()
                    Button { remove(id) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                }
            }
            HStack {
                Menu("Add running app") {
                    ForEach(running, id: \.id) { app in
                        Button(app.name) { add(app.id) }
                    }
                }
                .onAppear(perform: refresh)
                Button("Choose app…") { choose() }
            }
        }
    }

    private func refresh() {
        running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
            .map { ($0.bundleIdentifier!, $0.localizedName ?? $0.bundleIdentifier!) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func add(_ id: String) {
        var l = ids
        if !l.contains(id) { l.append(id) }
        raw = l.joined(separator: ",")
    }

    private func remove(_ id: String) {
        raw = ids.filter { $0 != id }.joined(separator: ",")
    }

    private func choose() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.application]
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowsMultipleSelection = true
        if p.runModal() == .OK {
            for u in p.urls { if let id = Bundle(url: u)?.bundleIdentifier { add(id) } }
        }
    }
}

enum InputAppList {
    static func parse(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func name(for id: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return id
    }

    static func frontmostID() -> String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
}

/// Polls Accessibility trust so settings can switch from the permission prompt to the real UI.
@MainActor
final class InputTrustWatcher: ObservableObject {
    @Published var trusted = AXIsProcessTrusted()
    private var timer: Timer?
    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let t = AXIsProcessTrusted()
                if t != self.trusted { self.trusted = t }
            }
        }
    }
    deinit { timer?.invalidate() }
}
