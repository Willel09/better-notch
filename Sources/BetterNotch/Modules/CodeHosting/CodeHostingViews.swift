import AppKit
import SwiftUI

// MARK: - Widget

struct PRWidget: View {
    @ObservedObject var module: CodeHostingModule
    var body: some View {
        let n = module.reviewCount
        let jira = module.count(.jira)
        VStack(alignment: .leading, spacing: 4) {
            Label("Reviews", systemImage: "arrow.triangle.pull").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
            Spacer(minLength: 0)
            if module.loading && module.lastRefresh == nil {
                Text("Checking…").font(.system(size: 11)).foregroundStyle(Theme.secondary)
            } else if module.lastRefresh == nil || (!module.problems.isEmpty && module.items.isEmpty) {
                Text(module.problems.isEmpty ? "Not checked" : "Check settings")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    .help(module.problems.values.sorted().joined(separator: "\n"))
            } else {
                Text("\(n)").font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(n > 0 ? Theme.accent : .white).lineLimit(1).minimumScaleFactor(0.6)
                Text("to review").font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                    .help(module.enabledProviders.filter { $0 != .jira }.map { "\($0.title): \(module.count($0))" }.joined(separator: "\n"))
                if module.config.enabled.contains(.jira) { Text("\(jira) Jira issues").font(.system(size: 10)).lineLimit(1) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }
}

struct CHBadge: View {
    let provider: CHProvider
    var small = false
    var body: some View {
        Text(provider.badge)
            .font(.system(size: small ? 7 : 8, weight: .heavy, design: .rounded))
            .foregroundStyle(.black.opacity(0.8))
            .frame(width: small ? 15 : 18, height: small ? 11 : 13)
            .background(RoundedRectangle(cornerRadius: 3).fill(provider.tint))
            .help(provider.title)
    }
}

// MARK: - Tab

struct PRListView: View {
    @ObservedObject var module: CodeHostingModule
    @State private var selectedIssue: String?

    var body: some View {
        GeometryReader { g in
            let sidebar = g.size.width >= 600
            VStack(spacing: 6) {
                if let key = selectedIssue {
                    JiraDetailView(module: module, key: key) { selectedIssue = nil }
                } else {
                    header(sidebar: sidebar)
                    HStack(alignment: .top, spacing: 10) {
                        if sidebar { CHSidebar(module: module).frame(width: 150) }
                        list
                    }
                    .frame(maxHeight: .infinity)
                }
            }
        }
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
        .onChange(of: module.lastRefresh) {
            if let selectedIssue, !module.config.enabled.contains(.jira) ||
                !module.items.contains(where: { $0.issueKey == selectedIssue }) { self.selectedIssue = nil }
        }
        .onChange(of: module.config.jiraBase) { selectedIssue = nil }
        .onChange(of: module.config.jiraEmail) { selectedIssue = nil }
        .onChange(of: module.savedTokens.contains(.jira)) { selectedIssue = nil }
    }

    @ViewBuilder private var list: some View {
        if module.visibleItems.isEmpty {
            CHEmptyState(module: module)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 4) {
                    ForEach(module.visibleItems) { item in
                        if item.provider == .jira {
                            JiraRow(module: module, item: item) { selectedIssue = item.issueKey }
                        } else {
                            PRRow(item: item)
                        }
                    }
                    ForEach(module.problems.keys.sorted { $0.rawValue < $1.rawValue }) { p in
                        HStack(spacing: 6) {
                            CHBadge(provider: p)
                            Text(module.problems[p] ?? "").font(.system(size: 10)).foregroundStyle(.orange).lineLimit(2)
                                .help(module.problems[p] ?? "")
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                    }
                }
                .padding(.bottom, 2)
            }
        }
    }

    private func header(sidebar: Bool) -> some View {
        HStack(spacing: 6) {
            if sidebar {
                Text("PRs / MRs").font(.system(size: 13, weight: .bold)).lineLimit(1).fixedSize()
                Text("\(module.reviewCount) to review").font(.system(size: 10)).foregroundStyle(Theme.tertiary).lineLimit(1)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        CHFilterChip(title: "All", count: module.items.count, selected: module.filter == nil) { module.filter = nil }
                        ForEach(module.enabledProviders) { p in
                            CHFilterChip(title: p.title, count: module.items.filter { $0.provider == p }.count, selected: module.filter == p, warn: module.problems[p] != nil) {
                                module.filter = module.filter == p ? nil : p
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            if let d = module.lastRefresh {
                Text(d, style: .relative).font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1).fixedSize()
                    .help("Last refreshed")
            }
            if module.loading { ProgressView().controlSize(.mini) }
            NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh") { module.refresh() }
                .disabled(module.loading)
            NotchIconButton(symbol: "macwindow", size: 22, help: "Toggle Code Hosting window") { ModuleWindow.toggle(module) }
        }
        .frame(height: 24)
    }
}

/// Wide layout: provider sections on the left, like the reference's section list.
private struct CHSidebar: View {
    @ObservedObject var module: CodeHostingModule
    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 3) {
                CHSidebarRow(symbol: "square.stack.3d.up", title: "All", subtitle: "\(module.items.count) items",
                             selected: module.filter == nil, warn: false) { module.filter = nil }
                ForEach(module.enabledProviders) { p in
                    let n = module.items.filter { $0.provider == p }.count
                    CHSidebarRow(symbol: p == .jira ? "checklist" : "arrow.triangle.pull", title: p.title,
                                 subtitle: p == .jira ? "\(n) issues" : "\(module.count(p)) to review",
                                 selected: module.filter == p, warn: module.problems[p] != nil, tint: p.tint) {
                        module.filter = module.filter == p ? nil : p
                    }
                }
            }
        }
    }
}

private struct CHSidebarRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    let selected: Bool
    let warn: Bool
    var tint: Color = Theme.accent
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: warn ? "exclamationmark.triangle.fill" : symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(warn ? Color.orange : (selected ? tint : Theme.secondary))
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    Text(subtitle).font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selected ? Theme.cardHover : (hover ? Theme.card : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct CHEmptyState: View {
    @ObservedObject var module: CodeHostingModule
    var body: some View {
        let loading = module.loading && module.lastRefresh == nil
        let problem = module.filter.flatMap { module.problems[$0] }
        let failed = module.filter == nil ? !module.problems.isEmpty : problem != nil
        let disabled = module.enabledProviders.isEmpty
        let message = problem ?? (module.filter == nil && !module.status.isEmpty ? module.status : "No matching items.")
        VStack(spacing: 6) {
            if loading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: failed ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                    .font(.system(size: 20)).foregroundStyle(failed ? Color.orange : Theme.accent)
            }
            Text(loading ? "Checking…" : (disabled ? "No providers enabled" : (failed ? "Couldn’t load reviews" : "No items to show")))
                .font(.system(size: 12, weight: .semibold))
            Text(loading ? "Fetching reviews and issues." : message)
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center).lineLimit(3).frame(maxWidth: 320)
                .help(message)
            if !loading && !disabled {
                Button("Refresh") { module.refresh() }.buttonStyle(.bordered).controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CHFilterChip: View {
    let title: String
    let count: Int
    let selected: Bool
    var warn = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if warn { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 8)).foregroundStyle(.orange) }
                Text(title).font(.system(size: 10, weight: .semibold)).lineLimit(1)
                Text("\(count)").font(.system(size: 9, weight: .bold)).monospacedDigit()
                    .foregroundStyle(selected ? .black.opacity(0.7) : Theme.secondary)
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(selected ? .black : .white)
            .background(Capsule().fill(selected ? Theme.accent : (hover ? Theme.cardHover : Theme.card)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private func chAge(_ d: Date) -> String {
    let s = Date().timeIntervalSince(d)
    if s < 3600 { return "\(max(1, Int(s / 60)))m" }
    if s < 86400 { return "\(Int(s / 3600))h" }
    return "\(Int(s / 86400))d"
}

struct PRRow: View {
    let item: PRItem
    @State private var hover = false
    var body: some View {
        Button { NSWorkspace.shared.open(item.url) } label: {
            HStack(spacing: 8) {
                Image(systemName: ciSymbol).font(.system(size: 13)).foregroundStyle(ciColor).frame(width: 16)
                    .help("CI: \(item.ci.isEmpty ? "none" : item.ci.lowercased())")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if item.draft {
                            Text("DRAFT").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.secondary)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.1)))
                        }
                        Text(item.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    }
                    HStack(spacing: 5) {
                        Text("\(item.repo)\(item.ref)").lineLimit(1).truncationMode(.middle)
                        Text(item.provider.title)
                            .font(.system(size: 8, weight: .semibold))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(item.provider.tint.opacity(0.18)))
                            .foregroundStyle(item.provider.tint)
                            .fixedSize()
                        Text("\(item.mine ? "you" : item.author) · \(chAge(item.created))")
                            .foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                    }
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary)
                }
                Spacer(minLength: 4)
                if let r = reviewLabel {
                    Text(r.0).font(.system(size: 9, weight: .semibold)).lineLimit(1).fixedSize()
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(r.1.opacity(0.2))).foregroundStyle(r.1)
                }
                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(hover ? Color.white : Theme.tertiary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(hover ? Theme.cardHover : Theme.card))
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Theme.cardHover : Theme.card))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("\(item.title)\n\(item.repo)\(item.ref)")
        .accessibilityLabel("\(item.title), \(item.repo)\(item.ref), \(item.provider.title)")
        .contextMenu {
            Button("Open in browser") { NSWorkspace.shared.open(item.url) }
            Button("Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(item.url.absoluteString, forType: .string) }
        }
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
        case "MERGEABLE": return ("Ready", .green)
        case "CHANGES_REQUESTED": return ("Changes", .red)
        case "REVIEW_REQUIRED": return ("Needs review", .orange)
        default: return nil
        }
    }
}

// MARK: - Jira

private func jiraColor(_ category: String) -> Color {
    switch category {
    case "done": return .green
    case "indeterminate": return Color(red: 0.35, green: 0.65, blue: 1)
    default: return Color(white: 0.7)
    }
}

private func jiraTypeSymbol(_ t: String) -> String {
    switch t.lowercased() {
    case "bug": return "ladybug.fill"
    case "story": return "bookmark.fill"
    case "epic": return "bolt.fill"
    case "sub-task", "subtask": return "list.bullet.indent"
    default: return "checkmark.square.fill"
    }
}

private struct JiraRow: View {
    @ObservedObject var module: CodeHostingModule
    let item: PRItem
    let openDetail: () -> Void
    @State private var hover = false
    @State private var transitions: [JiraTransition] = []
    @State private var busy = false
    @State private var error: String?
    @State private var showTransitions = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: jiraTypeSymbol(item.issueType)).font(.system(size: 12)).foregroundStyle(jiraColor(item.statusCategory)).frame(width: 16).help(item.issueType)
            Button(action: openDetail) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text("\(item.ref) · \(item.priority.isEmpty ? "" : item.priority + " · ")\(item.author) · \(chAge(item.created))")
                        .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .buttonStyle(.plain)
            .help("\(item.title)\n\(item.ref) · \(item.author)")
            Spacer(minLength: 4)
            Button {
                showTransitions.toggle()
            } label: {
                HStack(spacing: 3) {
                    if busy { ProgressView().controlSize(.mini) }
                    Text(item.status).font(.system(size: 9, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 90)
                    Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(jiraColor(item.statusCategory))
                .background(Capsule().fill(jiraColor(item.statusCategory).opacity(0.2)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Change status for \(item.ref), currently \(item.status)")
            .help("Change status: \(item.status)")
            .popover(isPresented: $showTransitions) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if busy { ProgressView().controlSize(.small).accessibilityLabel("Working on \(item.ref)") }
                        if let error { Text(error).font(.system(size: 11)).foregroundStyle(.orange) }
                        if !busy && error == nil && transitions.isEmpty { Text("No transitions available.") }
                        ForEach(transitions) { t in
                            Button(t.name == t.to ? t.name : "\(t.name) → \(t.to)") { perform(t) }
                                .disabled(busy)
                        }
                    }
                    .padding(10)
                }
                .frame(width: 230, height: 130)
                .task { await load() }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Theme.cardHover : Theme.card))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .contextMenu {
            Button("Show details") { openDetail() }
            Button("Open in Jira") { NSWorkspace.shared.open(item.url) }
            Button("Copy key") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(item.ref, forType: .string) }
        }
    }

    private func load() async {
        guard let key = item.issueKey, !busy else { return }
        busy = true
        defer { busy = false }
        transitions = []; error = nil
        let result = await module.transitions(for: key)
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let t): transitions = t
        case .failure(let e): error = e.localizedDescription
        }
    }

    private func perform(_ t: JiraTransition) {
        guard let key = item.issueKey, !busy else { return }
        busy = true
        Task {
            error = await module.move(key, to: t)
            busy = false
            transitions = []
            if error == nil { showTransitions = false }
        }
    }
}

private struct JiraDetailView: View {
    @ObservedObject var module: CodeHostingModule
    let key: String
    let close: () -> Void
    @State private var detail: JiraDetail?
    @State private var error: String?
    @State private var transitions: [JiraTransition] = []
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                NotchIconButton(symbol: "chevron.left", size: 22, help: "Back") { close() }
                CHBadge(provider: .jira)
                Text(key).font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.secondary)
                if let d = detail {
                    Text(d.issueType).font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                }
                Spacer()
                if busy { ProgressView().controlSize(.mini) }
                Menu {
                    ForEach(transitions) { t in Button(t.name == t.to ? t.name : "\(t.name) → \(t.to)") { move(t) } }
                } label: {
                    Text(detail?.status ?? "Status").font(.system(size: 10, weight: .semibold)).lineLimit(1)
                        .frame(maxWidth: 130)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(busy || transitions.isEmpty)
                .help(detail?.status ?? "Status")
                NotchIconButton(symbol: "safari", size: 22, help: "Open in Jira") { if let u = detail?.url { NSWorkspace.shared.open(u) } }
                    .disabled(detail == nil)
            }
            if let error {
                HStack {
                    Text(error).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2).help(error)
                    Button("Retry") { Task { await load() } }.controlSize(.small).disabled(busy)
                }
            }
            if let d = detail {
                Text(d.summary).font(.system(size: 13, weight: .semibold)).lineLimit(2).help(d.summary)
                Text("Assignee \(d.assignee) · Reporter \(d.reporter)\(d.priority.isEmpty ? "" : " · \(d.priority)")")
                    .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                    .help("Assignee: \(d.assignee) · Reporter: \(d.reporter) · Priority: \(d.priority)")
                ScrollView {
                    Text(d.description.isEmpty ? "No description." : d.description)
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.card))
            } else if error != nil {
                Spacer()
            } else {
                Spacer()
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .task(id: key) { await load() }
    }

    private func load() async {
        busy = true
        defer { busy = false }
        error = nil
        let result = await module.detail(key)
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let d): detail = d
        case .failure(let e): error = e.localizedDescription; return
        }
        let changes = await module.transitions(for: key)
        guard !Task.isCancelled else { return }
        switch changes {
        case .success(let t): transitions = t
        case .failure(let e): transitions = []; error = e.localizedDescription
        }
    }

    private func move(_ t: JiraTransition) {
        busy = true
        Task {
            if let e = await module.move(key, to: t) {
                error = e
                busy = false
            } else {
                await load()
            }
        }
    }
}

// MARK: - Settings

struct PRSettings: View {
    @ObservedObject var module: CodeHostingModule
    @AppStorage(CHConfig.key("enabled.github")) private var ghOn = true
    @AppStorage(CHConfig.key("enabled.gitlab")) private var glOn = false
    @AppStorage(CHConfig.key("enabled.bitbucket")) private var bbOn = false
    @AppStorage(CHConfig.key("enabled.jira")) private var jiraOn = false
    @AppStorage(CHConfig.key("repoFilter")) private var repoFilter = ""
    @AppStorage(CHConfig.key("gitlabURL")) private var gitlabURL = ""
    @AppStorage(CHConfig.key("bitbucketUser")) private var bbUser = ""
    @AppStorage(CHConfig.key("bitbucketRepos")) private var bbRepos = ""
    @AppStorage(CHConfig.key("jiraSite")) private var jiraSite = ""
    @AppStorage(CHConfig.key("jiraEmail")) private var jiraEmail = ""
    @AppStorage(CHConfig.key("jiraJQL")) private var jiraJQL = ""
    @AppStorage(CHConfig.key("tall")) private var tall = false

    @State private var secrets: [CHProvider: String] = [:]
    @State private var removal: CHProvider?

    var body: some View {
        Form {
            Section("Providers") {
                Toggle("GitHub pull requests", isOn: $ghOn)
                Toggle("GitLab merge requests", isOn: $glOn)
                Toggle("Bitbucket Cloud pull requests", isOn: $bbOn)
                Toggle("Jira issues (Atlassian Cloud)", isOn: $jiraOn)
            }

            if ghOn {
                Section("GitHub") {
                    secretField(.github, "Personal access token")
                    Text("Needs the `repo` scope. Without a saved token, the app can use the signed-in GitHub CLI. Currently using: \(module.tokenSource == "gh" ? "GitHub CLI" : (module.tokenSource == "keychain" ? "Keychain" : "none")).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if glOn {
                Section("GitLab") {
                    TextField("Instance URL", text: $gitlabURL, prompt: Text("https://gitlab.com"))
                    secretField(.gitlab, "Personal access token")
                    Text("Create a token with the `read_api` scope. Lists open merge requests where you are a reviewer.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if bbOn {
                Section("Bitbucket Cloud") {
                    TextField("Username or Atlassian email", text: $bbUser)
                    secretField(.bitbucket, "App password or API token")
                    TextField("Repositories to watch (workspace/repo, comma separated)", text: $bbRepos, axis: .vertical)
                    Text("Bitbucket can only search reviews per repository, so list the ones you review. Your own pull requests are found everywhere.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if jiraOn {
                Section("Jira") {
                    TextField("Site", text: $jiraSite, prompt: Text("your-team.atlassian.net"))
                    TextField("Email", text: $jiraEmail)
                    secretField(.jira, "API token")
                    TextField("JQL", text: $jiraJQL, prompt: Text(CHConfig.defaultJQL), axis: .vertical)
                    Text("Create an API token at id.atlassian.com. Click an issue in the notch for details; use its status pill to move it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("List") {
                Toggle("Also show pull requests I opened", isOn: $module.includeMine)
                TextField("Only these repositories (prefixes, comma separated)", text: $repoFilter, prompt: Text("All repositories"))
                Picker("Refresh every", selection: $module.intervalMinutes) {
                    ForEach([2, 5, 10, 15, 30], id: \.self) { Text("\($0) minutes").tag($0) }
                }
                Toggle("Announce new review requests in the collapsed notch", isOn: $module.notifyNew)
                Toggle("Taller list", isOn: $tall)
                    .onChange(of: tall) { ModuleRegistry.shared.objectWillChange.send() }
                HStack {
                    Button("Refresh now") { module.refresh() }
                    if module.loading { ProgressView().controlSize(.small) }
                }
                ForEach(module.problems.keys.sorted { $0.rawValue < $1.rawValue }) { p in
                    Text(module.problems[p] ?? "").font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { module.readTokenStatus(); module.appear() }
        .onDisappear { secrets = [:]; module.disappear() }
        .onChange(of: module.config) { module.configurationChanged() }
        .alert(item: $removal) { provider in
            Alert(title: Text("Remove \(provider.title) token?"),
                  message: Text(provider == .github
                    ? "The saved token will be deleted from Keychain. GitHub CLI sign-in can still be used."
                    : "The saved token will be deleted from Keychain."),
                  primaryButton: .destructive(Text("Remove Token")) {
                      Task { if await module.editToken(provider, replacement: nil) { secrets[provider] = nil } }
                  }, secondaryButton: .cancel())
        }
    }

    private func secretField(_ p: CHProvider, _ label: String) -> some View {
        let b = Binding(get: { secrets[p] ?? "" }, set: { secrets[p] = $0 })
        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Saved token", value: module.savedTokens.contains(p) ? "Stored in Keychain" : "None")
            SecureField(label, text: b)
            HStack {
                Button("Save Token") {
                    let replacement = b.wrappedValue
                    Task { if await module.editToken(p, replacement: replacement) { secrets[p] = nil } }
                }
                .disabled(b.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Remove Token", role: .destructive) { removal = p }
                    .disabled(!module.savedTokens.contains(p))
                if module.editingTokens.contains(p) { ProgressView().controlSize(.small) }
            }
        }
        .disabled(module.editingTokens.contains(p))
    }
}
