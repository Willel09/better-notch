import SwiftUI

@MainActor
final class AIAgentsModule: NotchModule, ObservableObject {
    let id = "aiagents"
    let title = "AI Coding"
    let symbol = "sparkles"
    let category = ModuleCategory.dev
    let summary = "Follow Claude Code, Codex, OpenCode, Copilot CLI and Cursor from local logs."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 250

    @Published private(set) var snapshot = AISnapshot()
    @Published private(set) var loaded = false
    @AppStorage(prefKey("aiagents", "codexHomes")) private var codexHomes = ""
    @AppStorage(prefKey("aiagents", "cursorStreams")) private var cursorStreams = ""

    @Published private(set) var limits = AILimitsSnapshot()
    @Published private(set) var limitsLoaded = false
    @AppStorage(prefKey("aiagents", "limits.codex")) var limitsCodexEnabled = true
    @AppStorage(prefKey("aiagents", "limits.claude")) var limitsClaudeEnabled = true
    @AppStorage(prefKey("aiagents", "limits.claudePlan")) var claudePlanRaw = AIClaudePlan.auto.rawValue
    @AppStorage(prefKey("aiagents", "limits.customBlock")) var customBlockTokens = 100_000
    @AppStorage(prefKey("aiagents", "limits.customWeekly")) var customWeeklyTokens = 1_400_000
    @AppStorage(prefKey("aiagents", "limits.alertLow")) var alertLow = 80
    @AppStorage(prefKey("aiagents", "limits.alertHigh")) var alertHigh = 95

    private let engine = AIAgentsEngine()
    private let limitsEngine = AILimitsEngine()
    private var limitsTimer: Timer?
    private var limitsBusy = false
    private var limitsPrimed = false
    private var limitsActivityKey: String?
    private var limitLevels: [String: Int] = [:]
    private let limitsActivityID = "aiagents.limits"
    private var timer: Timer?
    private var busy = false
    private var scanProgress: Progress?
    private var running = false
    private var generation = 0
    private var limitsGeneration = 0
    private var visible = 0
    private var workStart: [String: Date] = [:]
    private var lastWorking: [String: AIActiveSession] = [:]
    private var activityProject: String?
    private let activityID = "aiagents.live"

    func start() {
        guard !running else { return }
        running = true
        tick()
        tickLimits()
    }

    func stop() {
        running = false
        generation += 1
        scanProgress?.cancel()
        timer?.invalidate(); timer = nil
        LiveActivityCenter.shared.remove(activityID)
        LiveActivityCenter.shared.remove(activityID + ".done")
        limitsTimer?.invalidate(); limitsTimer = nil
        limitsGeneration += 1
        limitsBusy = false
        limitsActivityKey = nil
        LiveActivityCenter.shared.remove(limitsActivityID)
        LiveActivityCenter.shared.remove(limitsActivityID + ".alert")
        limits = AILimitsSnapshot(); limitsLoaded = false; limitsPrimed = false; limitLevels = [:]
        activityProject = nil
        workStart = [:]; lastWorking = [:]
        snapshot = AISnapshot()
        loaded = false
    }

    func tick() {
        guard running, !busy else { return }
        timer?.invalidate()
        timer = nil
        busy = true
        let generation = generation
        let sources = AIAgentsEngine.Sources(codexHomes: paths(codexHomes), cursorStreams: paths(cursorStreams))
        let progress = Progress()
        scanProgress = progress
        engine.refresh(sources: sources, progress: progress) { [weak self] snap in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.busy = false
                    self.scanProgress = nil
                    guard self.running else { return }
                    guard generation == self.generation else { self.tick(); return }
                    if self.snapshot != snap { self.snapshot = snap }
                    self.loaded = true
                    self.updateActivity(snap)
                    self.schedule()
                }
            }
        }
    }

    private func schedule() {
        // Background discovery keeps the collapsed activity working; idle scans run less often.
        let interval: TimeInterval = visible > 0 || !snapshot.sessions.isEmpty ? 5 : 30
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer?.tolerance = interval / 10
    }

    func appear() { visible += 1; tick(); tickLimits() }
    func disappear() { visible = max(0, visible - 1) }

    private func paths(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func updateActivity(_ snap: AISnapshot) {
        let now = Date()
        let working = snap.sessions.filter { $0.working }
        let workingIDs = Set(working.map(\.id))
        for s in working {
            if workStart[s.id] == nil { workStart[s.id] = now }
            lastWorking[s.id] = s
        }
        for (sid, start) in workStart where !workingIDs.contains(sid) {
            workStart[sid] = nil
            if now.timeIntervalSince(start) >= 120, let s = lastWorking[sid] {
                LiveActivityCenter.shared.flash(finishedActivity(s), seconds: 4)
            }
            lastWorking[sid] = nil
        }
        let key = working.isEmpty ? nil : "\(working.count)|\(working.first?.project ?? "")"
        guard key != activityProject else { return }
        activityProject = key
        if !working.isEmpty {
            let count = working.count
            LiveActivityCenter.shared.set(LiveActivity(
                id: activityID, priority: 20,
                leading: AnyView(AIPulseIcon()),
                trailing: AnyView(Text("\(count)").font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(Theme.accent)),
                title: "AI Coding", subtitle: working.first?.project, symbol: "sparkles"))
        } else {
            LiveActivityCenter.shared.remove(activityID)
        }
    }

    private func finishedActivity(_ s: AIActiveSession) -> LiveActivity {
        LiveActivity(id: activityID + ".done", priority: 100,
                     leading: AnyView(Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundStyle(Theme.accent)),
                     trailing: AnyView(Text("Finished").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)))
    }

    // MARK: Usage limits

    var claudePlan: AIClaudePlan { AIClaudePlan(rawValue: claudePlanRaw) ?? .auto }

    func limitsSettingsChanged() {
        limitsGeneration += 1
        limitsTimer?.invalidate(); limitsTimer = nil
        limitsBusy = false
        if !limitsCodexEnabled && !limitsClaudeEnabled {
            limits = AILimitsSnapshot()
            applyLimitAlerts()
        }
        tickLimits()
    }

    func tickLimits() {
        guard running, !limitsBusy, limitsCodexEnabled || limitsClaudeEnabled else { return }
        limitsTimer?.invalidate(); limitsTimer = nil
        limitsBusy = true
        let gen = limitsGeneration
        let config = AILimitsEngine.Config(codexHomes: paths(codexHomes), codex: limitsCodexEnabled, claude: limitsClaudeEnabled)
        limitsEngine.scan(config) { [weak self] snap in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.running, gen == self.limitsGeneration else { return }
                    self.limitsBusy = false
                    if self.limits != snap { self.limits = snap }
                    self.limitsLoaded = true
                    self.applyLimitAlerts()
                    let interval: TimeInterval = self.visible > 0 ? 20 : 90
                    self.limitsTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated { self?.tickLimits() }
                    }
                    self.limitsTimer?.tolerance = interval / 5
                }
            }
        }
    }

    /// Codex windows are real (from the CLI); Claude windows are estimates from local token usage.
    var codexWindows: [AILimitWindow] { limitsCodexEnabled ? (limits.codex?.windows ?? []) : [] }

    var claudeWindows: [AILimitWindow] {
        guard limitsClaudeEnabled, let u = limits.claude, u.hasData else { return [] }
        let plan = claudePlan
        var autoLearning = false
        let block: Int
        let week: Int
        switch plan {
        case .auto:
            let big = u.completedTotals.filter { $0 >= 50_000 }.sorted()
            autoLearning = big.count < 10
            block = big.isEmpty ? 19_000 : max(19_000, big[min(big.count - 1, Int((Double(big.count - 1) * 0.9).rounded(.up)))])
            week = block * 14
        case .custom:
            block = customBlockTokens; week = customWeeklyTokens
        default:
            block = plan.blockTokens; week = plan.weeklyTokens
        }
        let ref = plan == .auto ? " · vs your p90" : ""
        func cache(_ n: Int) -> String { n > 0 ? " · +\(AIFormat.tokens(n)) cache" : "" }
        var out: [AILimitWindow] = []
        if block > 0 {
            var w = AILimitWindow(label: "5h", percent: Double(u.blockTokens) / Double(block) * 100, resetsAt: u.blockEnd)
            w.detail = u.blockEnd == nil
                ? "no active block\(ref)"
                : "\(AIFormat.tokens(u.blockTokens)) / \(AIFormat.tokens(block)) in+out · \(AIFormat.tokens(Int(u.burnPerMinute)))/min\(ref)"
            w.cacheDetail = u.blockEnd == nil ? nil : cache(u.blockCacheTokens)
            if autoLearning {
                w.learning = true
                w.detail = "learning · \(AIFormat.tokens(u.blockTokens)) in+out this block · \(u.completedTotals.filter { $0 >= 50_000 }.count)/10 big blocks"
            }
            out.append(w)
        }
        if week > 0 {
            var w = AILimitWindow(label: "Weekly", percent: Double(u.weekTokens) / Double(week) * 100, resetsAt: nil)
            w.detail = "\(AIFormat.tokens(u.weekTokens)) / \(AIFormat.tokens(week)) in+out · rolling 7 days\(ref)"
            w.cacheDetail = cache(u.weekCacheTokens)
            if autoLearning { w.learning = true; w.detail = "learning · \(AIFormat.tokens(u.weekTokens)) in+out this week" }
            out.append(w)
        }
        return out
    }

    private func applyLimitAlerts() {
        var entries: [(key: String, name: String, symbol: String, pct: Double)] = []
        for w in codexWindows where !w.stale { entries.append(("codex." + w.label, "Codex \(w.label)", "chevron.left.forwardslash.chevron.right", w.percent)) }
        // Claude values are estimates: never alert on them or raise the collapsed live activity.
        let low = Double(min(alertLow, alertHigh)), high = Double(max(alertLow, alertHigh))
        var worst: (name: String, symbol: String, pct: Double)?
        for e in entries {
            let level = e.pct >= high ? 2 : (e.pct >= low ? 1 : 0)
            let prior = limitLevels[e.key] ?? 0
            limitLevels[e.key] = level
            if limitsPrimed, level > prior {
                let tint = level == 2 ? Theme.red : Theme.yellow
                LiveActivityCenter.shared.flash(LiveActivity(
                    id: limitsActivityID + ".alert", priority: 100,
                    leading: AnyView(Image(systemName: "gauge.with.dots.needle.67percent").font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)),
                    trailing: AnyView(Text("\(e.name) \(Int(e.pct))%").font(.system(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(.white)),
                    title: "Usage limit", subtitle: "\(e.name) at \(Int(e.pct))%", symbol: "gauge.with.dots.needle.67percent"), seconds: 5)
            }
            if e.pct >= low, e.pct > (worst?.pct ?? -1) { worst = (e.name, e.symbol, e.pct) }
        }
        limitsPrimed = limitsPrimed || limitsLoaded
        if let worst {
            let tint = AILimitStyle.color(worst.pct)
            let key = "\(worst.name)|\(Int(worst.pct))|\(Int(low))"
            guard key != limitsActivityKey else { return }
            limitsActivityKey = key
            LiveActivityCenter.shared.set(LiveActivity(
                id: limitsActivityID, priority: 15,
                leading: AnyView(Image(systemName: worst.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)),
                trailing: AnyView(Text("\(Int(worst.pct))%").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(tint)),
                title: "Usage limits", subtitle: "Shown when a limit is at \(Int(low))% or more", symbol: "gauge.with.dots.needle.67percent"))
        } else if limitsActivityKey != nil {
            limitsActivityKey = nil
            LiveActivityCenter.shared.remove(limitsActivityID)
        }
    }

    func notchView() -> AnyView { AnyView(AIAgentsView(module: self)) }

    func widgetView() -> AnyView? { AnyView(AIAgentsWidget(module: self)) }

    func settingsView() -> AnyView? { AnyView(AIAgentsSettings(module: self)) }

    func sourceSettingsChanged() {
        generation += 1
        scanProgress?.cancel()
        tick()
    }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "aiagents.open", title: "Show AI Agents", symbol: "sparkles", keywords: ["claude", "codex", "copilot", "cursor", "tokens"]) { Notch.open(tab: "aiagents") }]
    }
}

private struct AIAgentsSettings: View {
    @ObservedObject var module: AIAgentsModule
    @AppStorage(prefKey("aiagents", "codexHomes")) private var codexHomes = ""
    @AppStorage(prefKey("aiagents", "cursorStreams")) private var cursorStreams = ""

    var body: some View {
        Form {
            Section {
                TextField("Additional Codex homes", text: $codexHomes, axis: .vertical)
                    .lineLimit(1...4)
                TextField("Saved Cursor stream-json files", text: $cursorStreams, axis: .vertical)
                    .lineLimit(1...4)
            } header: {
                Text("Local usage sources")
            } footer: {
                Text("Enter one absolute or ~/ path per line. Codex also checks ~/.codex, ~/.codex-* and CODEX_HOME. Cursor’s native transcripts show sessions; saved CLI output supplies token counts when reported.")
            }
            Section {
                Toggle("Codex / ChatGPT plan (Codex CLI only)", isOn: $module.limitsCodexEnabled)
                Toggle("Claude Code (estimate)", isOn: $module.limitsClaudeEnabled)
                Picker("Claude plan", selection: $module.claudePlanRaw) {
                    ForEach(AIClaudePlan.allCases) { Text($0.title).tag($0.rawValue) }
                }
                if module.claudePlan == .custom {
                    Stepper("5h block: \(AIFormat.tokens(module.customBlockTokens)) tokens", value: $module.customBlockTokens, in: 10_000...5_000_000, step: 10_000)
                    Stepper("Weekly: \(AIFormat.tokens(module.customWeeklyTokens)) tokens", value: $module.customWeeklyTokens, in: 100_000...100_000_000, step: 100_000)
                }
                Stepper("Warn at \(module.alertLow)%", value: $module.alertLow, in: 50...98, step: 5)
                Stepper("Critical at \(module.alertHigh)%", value: $module.alertHigh, in: 55...100, step: 1)
            } header: {
                Text("Usage limits")
            } footer: {
                Text("Codex percentages are read from rate-limit events the Codex CLI writes locally; ChatGPT web usage is not available. Claude exposes no local limit data, so its percentages are estimates from local token usage against approximate plan sizes (5h blocks start at the hour of the first message). A live activity shows when a limit passes the warning level, and you are notified at both thresholds.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: codexHomes) { module.sourceSettingsChanged(); module.limitsSettingsChanged() }
        .onChange(of: cursorStreams) { module.sourceSettingsChanged() }
        .onChange(of: module.limitsCodexEnabled) { module.limitsSettingsChanged() }
        .onChange(of: module.limitsClaudeEnabled) { module.limitsSettingsChanged() }
        .onChange(of: module.claudePlanRaw) { module.limitsSettingsChanged() }
        .onChange(of: module.customBlockTokens) { module.limitsSettingsChanged() }
        .onChange(of: module.customWeeklyTokens) { module.limitsSettingsChanged() }
        .onChange(of: module.alertLow) { module.limitsSettingsChanged() }
        .onChange(of: module.alertHigh) { module.limitsSettingsChanged() }
    }
}

private struct AIAgentsWidget: View {
    @ObservedObject var module: AIAgentsModule
    @Environment(\.dashboardTitlesWidget) private var titled
    var body: some View {
        let active = module.snapshot.sessions.filter { $0.working }.count
        let codex = module.codexWindows.first { !$0.stale } ?? module.codexWindows.first
        let claude = module.claudeWindows.first
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if !titled { Text("AI Coding").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1) }
                Spacer(minLength: 0)
                Text(!module.loaded ? "…" : (active == 0 ? "Idle" : "\(active) active")).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(active == 0 ? Theme.tertiary : Theme.accent)
            }
            Text(module.loaded && module.snapshot.days[module.snapshot.today] != nil ? AIFormat.tokens(module.snapshot.todayTokens()) : "—")
                .font(.system(size: 20, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.65)
            Text("tokens today").font(.system(size: 9)).foregroundStyle(Theme.tertiary)
            Spacer(minLength: 0)
            AIMiniLimitBar(name: "Codex", window: codex, estimate: false,
                           missingHelp: module.limitsCodexEnabled ? "No Codex CLI rate-limit logs found (run Codex once), or the data is stale." : "Codex limit tracking is off in settings.")
            AIMiniLimitBar(name: "Claude", window: claude, estimate: true,
                           missingHelp: module.limitsClaudeEnabled ? "No local Claude Code usage in the last 7 days." : "Claude limit tracking is off in settings.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }
}

private struct AIMiniLimitBar: View {
    let name: String
    let window: AILimitWindow?
    let estimate: Bool
    var missingHelp = ""
    var body: some View {
        HStack(spacing: 5) {
            Text(name).font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.secondary).frame(width: 36, alignment: .leading)
            if let window {
                NotchBar(value: window.learning ? 0 : min(window.percent, 100) / 100, tint: window.stale ? Theme.tertiary : AILimitStyle.color(window.percent), height: 3)
                Text(window.learning ? "learning…" : "\(estimate ? "~" : "")\(Int(window.percent.rounded()))%").font(.system(size: 8.5, weight: .semibold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.8).frame(minWidth: 34, alignment: .trailing).foregroundStyle(window.stale ? Theme.tertiary : .white)
            } else {
                Capsule().fill(Color.white.opacity(0.08)).frame(height: 3)
                Text("n/a").font(.system(size: 8.5)).foregroundStyle(Theme.tertiary).frame(minWidth: 34, alignment: .trailing)
                    .help(missingHelp)
            }
        }
        .help(estimate ? "Estimate from local Claude Code token usage" : "From Codex CLI rate-limit events")
    }
}

private struct AILimitsPanel: View {
    @ObservedObject var module: AIAgentsModule
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let now = ctx.date
            let showCodex = module.limitsCodexEnabled, showClaude = module.limitsClaudeEnabled
            if !showCodex && !showClaude {
                Text("Usage limit tracking is off. Enable it in AI Coding settings.")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        if showCodex {
                            provider(icon: "chevron.left.forwardslash.chevron.right", name: "Codex",
                                     plan: module.limits.codex?.plan.map { "ChatGPT \($0)" } ?? "ChatGPT plan",
                                     badge: "Codex CLI only", windows: module.codexWindows, estimate: false, now: now,
                                     empty: module.limitsLoaded ? "No rate-limit events found in ~/.codex sessions yet. Run Codex once." : "Reading logs…")
                        }
                        if showClaude {
                            provider(icon: "sparkle", name: "Claude Code", plan: module.claudePlan.title,
                                     badge: "Estimate", windows: module.claudeWindows, estimate: true, now: now,
                                     empty: module.limitsLoaded ? "No local Claude Code usage in the last 7 days." : "Reading logs…")
                        }
                    }
                }
            }
        }
    }

    private func provider(icon: String, name: String, plan: String, badge: String, windows: [AILimitWindow],
                          estimate: Bool, now: Date, empty: String) -> some View {
        NotchRow {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: icon).font(.system(size: 11)).foregroundStyle(Theme.blue)
                        .frame(width: 22, height: 22).background(RoundedRectangle(cornerRadius: 6).fill(Theme.card))
                    Text(name).font(.system(size: 11.5, weight: .bold)).lineLimit(1)
                    AIChip(text: plan, tint: Theme.blue)
                    AIChip(text: badge, tint: estimate ? Theme.orange : Theme.green)
                    Spacer(minLength: 0)
                }
                if windows.isEmpty {
                    Text(empty).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(2)
                } else {
                    ForEach(windows.indices, id: \.self) { i in
                        let w = windows[i]
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(w.label).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary).frame(width: 42, alignment: .leading)
                                NotchBar(value: w.learning ? 0 : min(w.percent, 100) / 100, tint: w.stale ? Theme.tertiary : AILimitStyle.color(w.percent), height: 4)
                                Text(w.learning ? "learning…" : "\(estimate ? "~" : "")\(Int(w.percent.rounded()))%").font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .foregroundStyle(w.stale ? Theme.tertiary : .white).lineLimit(1).minimumScaleFactor(0.7).frame(width: w.learning ? 58 : 40, alignment: .trailing)
                                Text(w.stale ? "stale" : AILimitStyle.countdown(to: w.resetsAt, now: now))
                                    .font(.system(size: 9.5)).foregroundStyle(Theme.tertiary).lineLimit(1).frame(width: 82, alignment: .trailing)
                            }
                            if let d = w.detail {
                                (Text(d) + Text(w.cacheDetail ?? "").foregroundColor(Color.white.opacity(0.22)))
                                    .font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1).padding(.leading, 48)
                            } else if w.stale, let o = w.observedAt {
                                Text("Last seen \(o.formatted(.relative(presentation: .named))) — run Codex to refresh")
                                    .font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1).padding(.leading, 48)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct AIAgentsView: View {
    @ObservedObject var module: AIAgentsModule
    @State private var showCodexLimits = false
    @State private var showUsage = false
    @State private var showLimits = false
    @State private var toolFilter: AITool?

    var body: some View {
        let snap = module.snapshot
        let sessions = snap.sessions.filter { toolFilter == nil || $0.tool == toolFilter }
        let active = sessions.filter { $0.working }
        let recent = sessions.filter { !$0.working }
        VStack(spacing: 6) {
            NotchHeader("AI Coding", subtitle: nil) {
                HStack(spacing: 4) {
                    Circle().fill(active.isEmpty ? Theme.tertiary : Theme.green).frame(width: 6, height: 6)
                    Text(module.loaded ? "\(active.count) active" : "Reading…")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary)
                }
            } trailing: {
                Menu {
                    Button("All agents") { toolFilter = nil }
                    ForEach(AITool.allCases, id: \.self) { t in Button(t.rawValue) { toolFilter = t } }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "person.2.fill").font(.system(size: 9, weight: .bold))
                        Text(toolFilter?.rawValue ?? "Agents").font(.system(size: 10, weight: .semibold)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.secondary)
                    }
                    .foregroundStyle(.white).padding(.horizontal, 8).frame(height: 20)
                    .background(Capsule().fill(Theme.card))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                NotchIconButton(symbol: showLimits ? "list.bullet" : "gauge.with.dots.needle.67percent", size: 22,
                                help: showLimits ? "Show sessions" : "Usage limits") { showLimits.toggle(); showUsage = false }
                NotchIconButton(symbol: showUsage ? "list.bullet" : "chart.bar.fill", size: 22,
                                help: showUsage ? "Show sessions" : "Show today's usage") { showUsage.toggle(); showLimits = false }
                NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh") { module.tick() }
            }
            if showLimits { AILimitsPanel(module: module) } else if showUsage { usage(snap) } else { sessionList(active: active, recent: recent) }
        }
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }

    @ViewBuilder private func sessionList(active: [AIActiveSession], recent: [AIActiveSession]) -> some View {
        if active.isEmpty && recent.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "sparkles").font(.system(size: 20)).foregroundStyle(Theme.tertiary)
                Text(module.loaded ? "No local sessions detected in the last 2 minutes." : "Reading local session logs…")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !active.isEmpty {
                        NotchLabel(text: "Active").padding(.horizontal, 8)
                        ForEach(active) { AISessionRow(session: $0, running: true) }
                    }
                    if !recent.isEmpty {
                        NotchLabel(text: "Recent").padding(.horizontal, 8).padding(.top, active.isEmpty ? 0 : 6)
                        ForEach(recent) { AISessionRow(session: $0, running: false) }
                    }
                }
            }
        }
    }

    private func usage(_ snap: AISnapshot) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    NotchLabel(text: "Today")
                    Spacer()
                    let priced = AITool.allCases.contains { tool in
                        snap.days[snap.today]?[tool]?.keys.contains { AIPricing.rates($0) != nil } ?? false
                    }
                    Text(!module.loaded ? "Reading logs…" : (priced ? String(format: "≈ $%.2f est.", snap.todayCost()) : "No cost estimate"))
                        .font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                        .help("Estimate from public list prices per model family. Not a bill.")
                }
                ForEach(AITool.allCases, id: \.self) { t in
                    let u = snap.todayUsage(t)
                    let hasReportedUsage = snap.days[snap.today]?[t] != nil
                    let hasPricing = snap.days[snap.today]?[t]?.keys.contains { AIPricing.rates($0) != nil } ?? false
                    HStack(spacing: 6) {
                        Image(systemName: t.symbol).font(.system(size: 10)).foregroundStyle(Theme.blue).frame(width: 14)
                        Text(t.rawValue).font(.system(size: 11)).lineLimit(1)
                        Spacer()
                        Text(hasReportedUsage ? AIFormat.tokens(u.total) : "—")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .help(hasReportedUsage ? "Reported tokens today" : "No local token counts reported today")
                        Text(hasPricing ? String(format: "$%.2f", snap.cost(t)) : "—")
                            .font(.system(size: 10)).foregroundStyle(Theme.tertiary).frame(width: 40, alignment: .trailing)
                    }
                }
                if let firstLimit = snap.codexLimits.first {
                    Button {
                        showCodexLimits.toggle()
                    } label: {
                        Label(snap.codexLimits.count == 1 ? firstLimit : "Codex limits · \(snap.codexLimits.count) groups",
                              systemImage: "gauge.with.dots.needle.67percent")
                            .lineLimit(1).font(.system(size: 10)).foregroundStyle(Theme.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show local Codex limits")
                    .help(firstLimit)
                    .popover(isPresented: $showCodexLimits) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(snap.codexLimits.enumerated()), id: \.offset) { _, limit in
                                    Text(limit).font(.system(size: 11))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                        }
                        .frame(width: 275, height: min(160, CGFloat(snap.codexLimits.count) * 32 + 22))
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(width: 270)
            NotchVDivider()
            VStack(alignment: .leading, spacing: 6) {
                NotchLabel(text: "Last 7 days")
                AIWeekChart(snapshot: snap)
                Spacer(minLength: 0)
            }
        }
        .frame(maxHeight: .infinity)
    }
}

private struct AIChip: View {
    let text: String
    var tint: Color = Theme.secondary
    var body: some View {
        Text(text).font(.system(size: 8.5, weight: .semibold)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .foregroundStyle(tint)
            .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.16)))
    }
}

private struct AISessionRow: View {
    let session: AIActiveSession
    let running: Bool
    @State private var hover = false
    var body: some View {
        let s = session
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: s.tool.symbol).font(.system(size: 11))
                .foregroundStyle(running ? Theme.green : Theme.tertiary)
                .frame(width: 22, height: 22).background(RoundedRectangle(cornerRadius: 6).fill(Theme.card))
                .help(s.tool.rawValue)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(s.project).font(.system(size: 11.5, weight: .bold)).lineLimit(1).help(s.project)
                    AIChip(text: running ? "Running" : "Idle", tint: running ? Theme.green : Theme.secondary)
                    if !s.model.isEmpty { AIChip(text: s.model, tint: Theme.blue) }
                    AIChip(text: s.tool.rawValue)
                    if let profile = s.profile { AIChip(text: profile) }
                }
                if !s.snippet.isEmpty {
                    Text(s.snippet).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Theme.secondary)
                        .lineLimit(1).truncationMode(.tail).help(s.snippet)
                }
            }
            Spacer(minLength: 4)
            Text(s.modified, style: .relative).font(.system(size: 9.5)).foregroundStyle(Theme.tertiary)
                .lineLimit(1).fixedSize().help("Last activity")
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10).fill(hover ? Theme.rowHover : .clear))
        .onHover { hover = $0 }
    }
}

private struct AIWeekChart: View {
    let snapshot: AISnapshot
    var body: some View {
        let cal = Calendar.current
        let today = Date()
        let days = (-6...0).compactMap { cal.date(byAdding: .day, value: $0, to: today) }
        let vals = days.map { snapshot.tokens(on: $0) }
        let mx = max(vals.max() ?? 1, 1)
        HStack(alignment: .bottom, spacing: 5) {
            ForEach(days.indices, id: \.self) { i in
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(i == days.count - 1 ? Theme.accent : Theme.accent.opacity(0.4))
                        .frame(height: max(2, 34 * CGFloat(vals[i]) / CGFloat(mx)))
                        .help("\(AIFormat.tokens(vals[i])) tokens")
                    Text(days[i].formatted(.dateTime.weekday(.narrow))).font(.system(size: 9)).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(days[i].formatted(.dateTime.month().day())): \(vals[i]) tokens")
            }
        }
        .frame(height: 48, alignment: .bottom)
    }
}

private struct AIPulseIcon: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false
    var body: some View {
        Image(systemName: "sparkle").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
            .opacity(reduceMotion ? 1 : (on ? 1 : 0.45))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { on = true }
            }
    }
}
