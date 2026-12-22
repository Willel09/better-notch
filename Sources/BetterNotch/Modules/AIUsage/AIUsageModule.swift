import Combine
import SwiftUI

@MainActor
final class AIUsageModule: NotchModule, ObservableObject {
    let id = "aiusage"
    let title = "AI Usage"
    let symbol = "gauge.with.dots.needle.67percent"
    let category = ModuleCategory.dev
    let summary = "Track Claude, ChatGPT/Codex and other AI subscriptions: live limits where your Mac exposes them."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        guard !accounts.isEmpty else { return 100 }
        var h: CGFloat = 24 + 6 + 6
        for a in accounts {
            let r = reading(for: a)
            h += 34 + 5
            if r.windows.isEmpty { h += 18 }
            else { for w in r.windows.prefix(2) { h += 18 + (w.detail != nil ? 11 : 0) } }
        }
        return min(h, 260)
    }
    private var heightWatch: AnyCancellable?

    @Published private(set) var accounts: [AIUsageAccount] = AIUsageStore.load()
    @Published private(set) var snapshot = AILimitsSnapshot()
    @Published private(set) var loaded = false
    @Published var detectMessage: String?
    @Published private(set) var detecting = false
    @AppStorage(prefKey("aiusage", "alertLow")) var alertLow = UserDefaults.standard.object(forKey: "module.aiagents.limits.alertLow") as? Int ?? 80
    @AppStorage(prefKey("aiusage", "alertHigh")) var alertHigh = UserDefaults.standard.object(forKey: "module.aiagents.limits.alertHigh") as? Int ?? 95

    /// Core hides the tab while this is true.
    var tabIsEmpty: Bool { accounts.isEmpty }

    private let engine = AILimitsEngine()
    private var timer: Timer?
    private var busy = false
    private var running = false
    private var generation = 0
    private var visible = 0
    private var primed = false
    private var levels: [String: Int] = [:]
    private var activityKey: String?
    private let activityID = "aiusage.limits"

    // MARK: Lifecycle

    func start() {
        guard !running else { return }
        running = true
        heightWatch = NotchHeightWatch.make(moduleID: id, height: { [weak self] in self?.preferredHeight ?? 100 },
                                            publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        if accounts.isEmpty { detectSubscriptions() }  // local files only: safe to run automatically
        tick()
    }

    func stop() {
        running = false
        heightWatch = nil
        generation += 1
        busy = false
        timer?.invalidate(); timer = nil
        LiveActivityCenter.shared.remove(activityID)
        LiveActivityCenter.shared.remove(activityID + ".alert")
        activityKey = nil; primed = false; levels = [:]
        snapshot = AILimitsSnapshot(); loaded = false
    }

    func appear() { visible += 1; tick() }
    func disappear() { visible = max(0, visible - 1) }
    func refresh() { generation += 1; busy = false; timer?.invalidate(); timer = nil; tick() }

    private var codexHomes: [String] {
        (UserDefaults.standard.string(forKey: "module.aiagents.codexHomes") ?? "")
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func tick() {
        guard running, !busy else { return }
        timer?.invalidate(); timer = nil
        let wantsClaude = accounts.contains { $0.provider == .claude }
        let wantsCodex = accounts.contains { $0.provider == .chatgpt }
        guard wantsClaude || wantsCodex else {
            snapshot = AILimitsSnapshot(); loaded = true; applyAlerts(); return
        }
        busy = true
        let gen = generation
        let config = AILimitsEngine.Config(codexHomes: codexHomes, codex: wantsCodex, claude: wantsClaude)
        engine.scan(config) { [weak self] snap in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.running, gen == self.generation else { return }
                    self.busy = false
                    if self.snapshot != snap { self.snapshot = snap }
                    self.loaded = true
                    self.applyAlerts()
                    let interval: TimeInterval = self.visible > 0 ? 20 : 90
                    self.timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated { self?.tick() }
                    }
                    self.timer?.tolerance = interval / 5
                }
            }
        }
    }

    // MARK: Accounts

    func add(_ account: AIUsageAccount) { mutate { $0.append(account) } }
    func update(_ account: AIUsageAccount) { mutate { list in if let i = list.firstIndex(where: { $0.id == account.id }) { list[i] = account } } }
    func remove(_ id: UUID) { mutate { $0.removeAll { $0.id == id } } }

    private func mutate(_ change: (inout [AIUsageAccount]) -> Void) {
        let wasEmpty = accounts.isEmpty
        var list = accounts
        change(&list)
        accounts = list
        AIUsageStore.save(list)
        if wasEmpty != list.isEmpty {
            NotificationCenter.default.post(name: .notchTabContentChanged, object: id)
        }
        levels = [:]; primed = false
        if running { refresh() }
    }

    func defaultAccount(_ provider: AIUsageProvider) -> AIUsageAccount {
        AIUsageAccount(provider: provider, label: provider.title, plan: provider.plans.first(where: { $0 == "Pro" }) ?? provider.plans.first ?? "")
    }

    /// Opt-in. Reads only plan fields (see AILimitsEngine.detectPlans) in the background.
    func detectSubscriptions() {
        guard !detecting else { return }
        detecting = true
        detectMessage = nil
        let homes = codexHomes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = AILimitsEngine.detectPlans(codexHomes: homes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.detecting = false
                    guard !found.isEmpty else {
                        self.detectMessage = "No signed-in Claude Code or Codex CLI found on this Mac. Add accounts manually."
                        return
                    }
                    self.mutate { list in
                        for f in found {
                            if let i = list.firstIndex(where: { $0.provider == f.provider }) {
                                if list[i].autoDetected { list[i].plan = f.plan }
                            } else {
                                list.append(AIUsageAccount(provider: f.provider, label: f.provider.title, plan: f.plan, autoDetected: true))
                            }
                        }
                    }
                    self.detectMessage = "Detected: " + found.map { "\($0.provider.title) \($0.plan)" }.joined(separator: ", ")
                }
            }
        }
    }

    // MARK: Readings

    /// Local data (one signed-in CLI per provider) belongs to the first account of that provider.
    private func isPrimary(_ a: AIUsageAccount) -> Bool { accounts.first { $0.provider == a.provider }?.id == a.id }

    func reading(for a: AIUsageAccount, now: Date = Date()) -> AIUsageReading {
        switch a.provider {
        case .claude:
            guard isPrimary(a) else { return AIUsageReading(note: "Only the first Claude account reads local data.") }
            if let live = snapshot.claudeLive, live.windows.contains(where: { !$0.stale }) {
                return AIUsageReading(kind: .live, windows: live.windows.filter { !$0.stale })
            }
            let est = claudeEstimate(a)
            if !est.isEmpty { return AIUsageReading(kind: .estimate, windows: est) }
            return AIUsageReading(note: loaded ? "No recent Claude Code usage found locally." : "Reading logs…")
        case .chatgpt:
            guard isPrimary(a) else { return AIUsageReading(note: "Only the first ChatGPT account reads local data.") }
            if let c = snapshot.codex, !c.windows.isEmpty { return AIUsageReading(kind: .live, windows: c.windows) }
            return AIUsageReading(note: loaded ? "Codex CLI only: run Codex once to read limits." : "Reading logs…")
        default:
            var r = AIUsageReading(note: "Usage isn't readable locally.")
            if let d = a.resetDay { r.monthlyReset = Calendar.current.nextDate(after: now, matching: DateComponents(day: d), matchingPolicy: .nextTime) }
            return r
        }
    }

    private func claudeEstimate(_ a: AIUsageAccount) -> [AILimitWindow] {
        guard let u = snapshot.claude, u.hasData else { return [] }
        var block = 0, week = 0
        var learning = false
        var ref = ""
        if let b = a.limit5h, b > 0 {
            block = b; week = a.limitWeekly ?? b * 14
        } else if let preset = ["Pro": AIClaudePlan.pro, "Max 5x": .max5, "Max": .max5, "Max 20x": .max20][a.plan] {
            block = preset.blockTokens; week = preset.weeklyTokens
        } else {
            let big = u.completedTotals.filter { $0 >= 50_000 }.sorted()
            learning = big.count < 10
            block = big.isEmpty ? 19_000 : max(19_000, big[min(big.count - 1, Int((Double(big.count - 1) * 0.9).rounded(.up)))])
            week = block * 14
            ref = " · vs your p90"
        }
        func cache(_ n: Int) -> String { n > 0 ? " · +\(AIFormat.tokens(n)) cache" : "" }
        var w5 = AILimitWindow(label: "5h", percent: Double(u.blockTokens) / Double(max(block, 1)) * 100, resetsAt: u.blockEnd)
        w5.detail = u.blockEnd == nil ? "no active block\(ref)"
            : "\(AIFormat.tokens(u.blockTokens)) / \(AIFormat.tokens(block)) in+out · \(AIFormat.tokens(Int(u.burnPerMinute)))/min\(ref)"
        w5.cacheDetail = u.blockEnd == nil ? nil : cache(u.blockCacheTokens)
        var ww = AILimitWindow(label: "Weekly", percent: Double(u.weekTokens) / Double(max(week, 1)) * 100)
        ww.detail = "\(AIFormat.tokens(u.weekTokens)) / \(AIFormat.tokens(week)) in+out · rolling 7 days\(ref)"
        ww.cacheDetail = cache(u.weekCacheTokens)
        if learning {
            w5.learning = true; w5.detail = "learning · \(AIFormat.tokens(u.blockTokens)) in+out this block"
            ww.learning = true; ww.detail = "learning · \(AIFormat.tokens(u.weekTokens)) in+out this week"
        }
        return [w5, ww]
    }

    // MARK: Alerts (live data only)

    private func applyAlerts() {
        let low = Double(min(alertLow, alertHigh)), high = Double(max(alertLow, alertHigh))
        var worst: (name: String, symbol: String, pct: Double)?
        var seen = Set<String>()
        for a in accounts {
            let r = reading(for: a)
            guard r.kind == .live else { continue }
            for w in r.windows where !w.stale && !w.learning {
                let key = "\(a.id.uuidString).\(w.label)"
                seen.insert(key)
                let level = w.percent >= high ? 2 : (w.percent >= low ? 1 : 0)
                let prior = levels[key] ?? 0
                levels[key] = level
                let name = "\(a.label) \(w.label)"
                if primed, level > prior {
                    let tint = level == 2 ? Theme.red : Theme.yellow
                    LiveActivityCenter.shared.flash(LiveActivity(
                        id: activityID + ".alert", priority: 100,
                        leading: AnyView(Image(systemName: a.provider.symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)),
                        trailing: AnyView(Text("\(Int(w.percent))%").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(tint)),
                        title: "Usage limit", subtitle: "\(name) at \(Int(w.percent))%", symbol: symbol), seconds: 5)
                }
                if w.percent >= low, w.percent > (worst?.pct ?? -1) { worst = (name, a.provider.symbol, w.percent) }
            }
        }
        for k in levels.keys where !seen.contains(k) { levels[k] = nil }
        primed = primed || loaded
        if let worst {
            let key = "\(worst.name)|\(Int(worst.pct))|\(Int(low))"
            guard key != activityKey else { return }
            activityKey = key
            let tint = AILimitStyle.color(worst.pct)
            LiveActivityCenter.shared.set(LiveActivity(
                id: activityID, priority: 15,
                leading: AnyView(Image(systemName: worst.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)),
                trailing: AnyView(Text("\(Int(worst.pct))%").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(tint)),
                title: "Usage limits", subtitle: worst.name, symbol: symbol))
        } else if activityKey != nil {
            activityKey = nil
            LiveActivityCenter.shared.remove(activityID)
        }
    }

    // MARK: Module surface

    func notchView() -> AnyView { AnyView(AIUsageView(module: self)) }
    func widgetView() -> AnyView? { AnyView(AIUsageWidget(module: self)) }
    func settingsView() -> AnyView? { AnyView(AIUsageSettings(module: self)) }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "aiusage.open", title: "Show AI Usage", symbol: symbol, keywords: ["claude", "codex", "chatgpt", "limit", "quota", "subscription"]) { Notch.open(tab: "aiusage") }]
    }
}

// MARK: - Settings

private struct AIUsageSettings: View {
    @ObservedObject var module: AIUsageModule

    var body: some View {
        Form {
            Section {
                Button(module.detecting ? "Detecting…" : "Detect my subscriptions") { module.detectSubscriptions() }
                    .disabled(module.detecting)
                if let m = module.detectMessage { Text(m).font(.caption).foregroundStyle(.secondary) }
            } header: {
                Text("Detection")
            } footer: {
                Text("Runs only when you click. It reads just the plan fields of ~/.claude.json (oauthAccount) and the plan claim of the Codex id_token in ~/.codex/auth.json. No tokens are stored, logged or sent anywhere, and nothing touches the Keychain or the network.")
            }
            Section {
                ForEach(module.accounts) { a in
                    DisclosureGroup {
                        AIUsageAccountForm(module: module, account: a, isNew: false)
                    } label: {
                        Label("\(a.label) · \(a.plan)", systemImage: a.provider.symbol)
                    }
                }
                Menu("Add account") {
                    ForEach(AIUsageProvider.allCases) { p in Button(p.title) { module.add(module.defaultAccount(p)) } }
                }
            } header: {
                Text("Accounts")
            } footer: {
                Text("Claude: real 5h and weekly limits are read from the usage cache Claude Code keeps in ~/.claude.json (marked live); otherwise an estimate from local token usage. ChatGPT: real limits from Codex CLI logs only; ChatGPT web usage isn't available locally. Cursor, Gemini and Copilot expose no local usage, so only the renewal date is tracked.")
            }
            Section {
                Stepper("Warn at \(module.alertLow)%", value: $module.alertLow, in: 50...98, step: 5)
                Stepper("Critical at \(module.alertHigh)%", value: $module.alertHigh, in: 55...100)
            } header: {
                Text("Alerts")
            } footer: {
                Text("Alerts and the collapsed live activity use live data only, never estimates.")
            }
        }
        .formStyle(.grouped)
    }
}

struct AIUsageAccountForm: View {
    @ObservedObject var module: AIUsageModule
    @State var account: AIUsageAccount
    let isNew: Bool
    var onDone: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isNew {
                Picker("Provider", selection: Binding(get: { account.provider }, set: {
                    account.provider = $0
                    if account.label.isEmpty || AIUsageProvider.allCases.map(\.title).contains(account.label) { account.label = $0.title }
                    account.plan = $0.plans.first(where: { $0 == "Pro" }) ?? $0.plans.first ?? ""
                })) { ForEach(AIUsageProvider.allCases) { Text($0.title).tag($0) } }
            }
            TextField("Label", text: $account.label)
            if account.provider.plans.isEmpty {
                TextField("Plan", text: $account.plan)
            } else {
                Picker("Plan", selection: $account.plan) {
                    ForEach(account.provider.plans, id: \.self) { Text($0).tag($0) }
                    if !account.provider.plans.contains(account.plan) { Text(account.plan).tag(account.plan) }
                }
            }
            if !account.provider.hasLocalUsage {
                Toggle("Monthly renewal day", isOn: Binding(get: { account.resetDay != nil }, set: { account.resetDay = $0 ? 1 : nil }))
                if let d = account.resetDay {
                    Stepper("Day \(d)", value: Binding(get: { d }, set: { account.resetDay = $0 }), in: 1...31)
                }
            }
            if account.provider == .claude {
                Stepper(account.limit5h == nil ? "Estimate limit: automatic" : "5h limit: \(AIFormat.tokens(account.limit5h ?? 0)) tokens",
                        onIncrement: { account.limit5h = (account.limit5h ?? 0) + 10_000 },
                        onDecrement: { let n = (account.limit5h ?? 0) - 10_000; account.limit5h = n > 0 ? n : nil })
            }
            HStack {
                if !isNew {
                    Button("Remove", role: .destructive) { module.remove(account.id); onDone?() }
                }
                Spacer()
                Button(isNew ? "Add" : "Save") {
                    if isNew { module.add(account) } else { module.update(account) }
                    onDone?()
                }
                .disabled(account.label.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}
