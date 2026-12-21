import SwiftUI
import Security

struct PRItem: Identifiable {
    let id: String
    let repo: String
    let number: Int
    let title: String
    let author: String
    let created: Date
    let url: URL
    let ci: String      // SUCCESS, FAILURE, PENDING, ERROR, EXPECTED, "" (none)
    let review: String  // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, ""
    let mine: Bool
}

private enum PRKeychain {
    static let service = "BetterNotch.GitHub"
    static let account = "token"
    static func load() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func save(_ token: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard !token.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(token.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

@MainActor
final class CodeHostingModule: NotchModule, ObservableObject {
    let id = "codehosting"
    let title = "Pull Requests"
    let symbol = "arrow.triangle.pull"
    let category = ModuleCategory.dev
    let summary = "GitHub pull requests waiting for your review, right in the notch."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 200

    @AppStorage(prefKey("codehosting", "includeMine")) var includeMine = false
    @Published private(set) var items: [PRItem] = []
    @Published private(set) var status = "Not loaded"
    @Published private(set) var loading = false
    @Published private(set) var tokenSource = ""   // "keychain", "gh" or ""

    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    var storedToken: String { PRKeychain.load() ?? "" }
    func saveToken(_ t: String) {
        PRKeychain.save(t.trimmingCharacters(in: .whitespacesAndNewlines))
        refresh()
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        let mine = includeMine
        let kc = PRKeychain.load()
        DispatchQueue.global(qos: .utility).async {
            var source = "keychain"
            var token = kc ?? ""
            if token.isEmpty {
                source = "gh"
                for gh in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"] where FileManager.default.isExecutableFile(atPath: gh) {
                    let r = Shell.run(gh, ["auth", "token"])
                    if r.status == 0, !r.out.isEmpty { token = r.out; break }
                }
            }
            guard !token.isEmpty else {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.finish([], "No token: add one in Settings or run `gh auth login`.", "") } }
                return
            }
            let result = Self.fetch(token: token, includeMine: mine)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let list): self.finish(list, list.isEmpty ? "Nothing waiting" : "", source)
                    case .failure(let e): self.finish([], e.localizedDescription, source)
                    }
                }
            }
        }
    }

    private func finish(_ list: [PRItem], _ msg: String, _ source: String) {
        items = list; status = msg; tokenSource = source; loading = false
    }

    nonisolated private static func fetch(token: String, includeMine: Bool) -> Result<[PRItem], Error> {
        let query = """
        query($q: String!) { search(query: $q, type: ISSUE, first: 30) { nodes { ... on PullRequest {
          id number title url createdAt isDraft reviewDecision author { login } repository { nameWithOwner }
          commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } } } } }
        """
        var queries = [("is:open is:pr review-requested:@me archived:false", false)]
        if includeMine { queries.append(("is:open is:pr author:@me archived:false", true)) }
        var all: [PRItem] = []
        var seen = Set<String>()
        let iso = ISO8601DateFormatter()
        for (q, mine) in queries {
            var req = URLRequest(url: URL(string: "https://api.github.com/graphql")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 20
            req.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("BetterNotch", forHTTPHeaderField: "User-Agent")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": ["q": q]])
            let sem = DispatchSemaphore(value: 0)
            var data: Data?; var err: Error?; var code = 0
            URLSession.shared.dataTask(with: req) { d, r, e in data = d; err = e; code = (r as? HTTPURLResponse)?.statusCode ?? 0; sem.signal() }.resume()
            sem.wait()
            if let err { return .failure(err) }
            guard code == 200, let data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failure(NSError(domain: "gh", code: code, userInfo: [NSLocalizedDescriptionKey: code == 401 ? "GitHub rejected the token (401)." : "GitHub error (\(code))."]))
            }
            if let errs = o["errors"] as? [[String: Any]], let m = errs.first?["message"] as? String, o["data"] == nil {
                return .failure(NSError(domain: "gh", code: 1, userInfo: [NSLocalizedDescriptionKey: m]))
            }
            let nodes = ((o["data"] as? [String: Any])?["search"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
            for n in nodes {
                guard let id = n["id"] as? String, !seen.contains(id), let urlS = n["url"] as? String, let url = URL(string: urlS) else { continue }
                seen.insert(id)
                let ci = ((((n["commits"] as? [String: Any])?["nodes"] as? [[String: Any]])?.first?["commit"] as? [String: Any])?["statusCheckRollup"] as? [String: Any])?["state"] as? String ?? ""
                all.append(PRItem(id: id, repo: (n["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? "",
                                  number: n["number"] as? Int ?? 0, title: n["title"] as? String ?? "",
                                  author: (n["author"] as? [String: Any])?["login"] as? String ?? "ghost",
                                  created: iso.date(from: n["createdAt"] as? String ?? "") ?? Date(), url: url,
                                  ci: ci, review: n["reviewDecision"] as? String ?? "", mine: mine))
            }
        }
        return .success(all.sorted { $0.created > $1.created })
    }

    func notchView() -> AnyView { AnyView(PRListView(module: self)) }

    func widgetView() -> AnyView? { AnyView(PRWidget(module: self)) }

    func settingsView() -> AnyView? { AnyView(PRSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "codehosting.refresh", title: "Refresh pull requests", symbol: "arrow.triangle.pull", keywords: ["github", "review"]) { [weak self] in self?.refresh() }]
    }
}

private struct PRWidget: View {
    @ObservedObject var module: CodeHostingModule
    var body: some View {
        let n = module.items.filter { !$0.mine }.count
        VStack(alignment: .leading, spacing: 4) {
            Label("Reviews", systemImage: "arrow.triangle.pull").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
            Spacer(minLength: 0)
            Text("\(n)").font(.system(size: 30, weight: .semibold, design: .rounded)).foregroundStyle(n > 0 ? Theme.accent : .white)
            Text(n == 1 ? "PR waiting" : "PRs waiting").font(.system(size: 10)).foregroundStyle(Theme.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notchStyle()
    }
}

private struct PRListView: View {
    @ObservedObject var module: CodeHostingModule
    var body: some View {
        VStack(spacing: 6) {
            HStack {
                NotchLabel(text: "Review requested\(module.includeMine ? " + mine" : "")")
                Spacer()
                if module.loading { ProgressView().controlSize(.mini) }
                NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh") { module.refresh() }
            }
            if module.items.isEmpty {
                Spacer()
                Text(module.status.isEmpty ? "Loading…" : module.status).font(.system(size: 11)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 4) { ForEach(module.items) { PRRow(item: $0) } }
                }
            }
        }
        .notchStyle()
    }
}

private struct PRRow: View {
    let item: PRItem
    @State private var hover = false
    var body: some View {
        Button { NSWorkspace.shared.open(item.url) } label: {
            HStack(spacing: 8) {
                Image(systemName: ciSymbol).font(.system(size: 12)).foregroundStyle(ciColor).frame(width: 16).help("CI: \(item.ci.isEmpty ? "none" : item.ci.lowercased())")
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text("\(item.repo)#\(item.number) · \(item.mine ? "you" : item.author) · \(age)").font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let r = reviewLabel {
                    Text(r.0).font(.system(size: 9, weight: .semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(r.1.opacity(0.2))).foregroundStyle(r.1)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Theme.cardHover : Theme.card))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
    var age: String {
        let s = Date().timeIntervalSince(item.created)
        if s < 3600 { return "\(max(1, Int(s / 60)))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 86400))d"
    }
    var ciSymbol: String {
        switch item.ci {
        case "SUCCESS": return "checkmark.circle.fill"
        case "FAILURE", "ERROR": return "xmark.circle.fill"
        case "PENDING", "EXPECTED": return "clock.fill"
        default: return "circle.dashed"
        }
    }
    var ciColor: Color {
        switch item.ci {
        case "SUCCESS": return .green
        case "FAILURE", "ERROR": return .red
        case "PENDING", "EXPECTED": return .orange
        default: return Theme.tertiary
        }
    }
    var reviewLabel: (String, Color)? {
        switch item.review {
        case "APPROVED": return ("Approved", .green)
        case "CHANGES_REQUESTED": return ("Changes", .red)
        case "REVIEW_REQUIRED": return ("Needs review", .orange)
        default: return nil
        }
    }
}

private struct PRSettings: View {
    @ObservedObject var module: CodeHostingModule
    @State private var token = ""
    var body: some View {
        Form {
            Section("GitHub access") {
                SecureField("Personal access token", text: $token)
                    .onAppear { token = module.storedToken }
                HStack {
                    Button("Save to Keychain") { module.saveToken(token) }
                    if !token.isEmpty { Button("Remove") { token = ""; module.saveToken("") } }
                }
                Text("Needs the `repo` scope. Without a token, `gh auth token` is used if the GitHub CLI is signed in. Currently using: \(module.tokenSource.isEmpty ? "none" : module.tokenSource).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("List") {
                Toggle("Also show my own open pull requests", isOn: Binding(get: { module.includeMine }, set: { module.includeMine = $0; module.objectWillChange.send(); module.refresh() }))
                Text(module.status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
