import Combine
import SwiftUI

@MainActor
final class AIAgentsModule: NotchModule, ObservableObject {
    let id = "aiagents"
    let title = "AI Coding"
    let symbol = "sparkles"
    let category = ModuleCategory.dev
    let summary = "Follow Claude Code, Codex, OpenCode, Copilot CLI and Cursor from local logs."
    let hasNotchTab = true
    var preferredHeight: CGFloat {
        if UserDefaults.standard.bool(forKey: prefKey("aiagents", "showUsage")) {
            return 24 + 6 + 16 + 6 + CGFloat(AITool.allCases.count) * 24 + (snapshot.codexLimits.isEmpty ? 0 : 22) + 8
        }
        let active = snapshot.sessions.filter { $0.working }.count
        let recent = snapshot.sessions.count - active
        if active + recent == 0 { return 100 }
        let labels: CGFloat = (active > 0 ? 18 : 0) + (recent > 0 ? 18 : 0)
        let rows = snapshot.sessions.reduce(CGFloat(0)) { $0 + ($1.snippet.isEmpty ? 32 : 46) }
        return min(24 + 6 + labels + rows + 6, 260)
    }
    private var heightWatch: AnyCancellable?

    @Published private(set) var snapshot = AISnapshot()
    @Published private(set) var loaded = false
    @AppStorage(prefKey("aiagents", "codexHomes")) private var codexHomes = ""
    @AppStorage(prefKey("aiagents", "cursorStreams")) private var cursorStreams = ""

    private let engine = AIAgentsEngine()
    private var timer: Timer?
    private var busy = false
    private var scanProgress: Progress?
    private var running = false
    private var generation = 0
    private var visible = 0
    private var workStart: [String: Date] = [:]
    private var lastWorking: [String: AIActiveSession] = [:]
    private var activityProject: String?
    private let activityID = "aiagents.live"

    var tabIsEmpty: Bool { loaded && snapshot.sessions.isEmpty && snapshot.days.isEmpty }
    private var tabWatch: AnyCancellable?

    func start() {
        tabWatch = NotchTabEmptyWatch.make(moduleID: "aiagents", isEmpty: { [weak self] in self?.tabIsEmpty ?? false }, publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        heightWatch = NotchHeightWatch.make(moduleID: id, height: { [weak self] in self?.preferredHeight ?? 100 },
                                            publishers: [objectWillChange.map { _ in () }.eraseToAnyPublisher()])
        guard !running else { return }
        running = true
        tick()
    }

    func stop() {
        tabWatch = nil
        heightWatch = nil
        running = false
        generation += 1
        scanProgress?.cancel()
        timer?.invalidate(); timer = nil
        LiveActivityCenter.shared.remove(activityID)
        LiveActivityCenter.shared.remove(activityID + ".done")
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

    func appear() { visible += 1; tick() }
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
        }
        .formStyle(.grouped)
        .onChange(of: codexHomes) { module.sourceSettingsChanged() }
        .onChange(of: cursorStreams) { module.sourceSettingsChanged() }
    }
}

private struct AIAgentsWidget: View {
    @ObservedObject var module: AIAgentsModule
    @Environment(\.dashboardTitlesWidget) private var titled
    var body: some View {
        let active = module.snapshot.sessions.filter { $0.working }.count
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }
}

private struct AIAgentsView: View {
    @ObservedObject var module: AIAgentsModule
    @State private var showCodexLimits = false
    @AppStorage(prefKey("aiagents", "showUsage")) private var showUsage = false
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
                NotchIconButton(symbol: showUsage ? "list.bullet" : "chart.bar.fill", size: 22,
                                help: showUsage ? "Show sessions" : "Show today's usage") {
                    showUsage.toggle()
                    NotificationCenter.default.post(name: .notchTabContentChanged, object: "aiagents")
                }
                NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh") { module.tick() }
            }
            if showUsage { usage(snap) } else { sessionList(active: active, recent: recent) }
        }
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }

    @ViewBuilder private func sessionList(active: [AIActiveSession], recent: [AIActiveSession]) -> some View {
        if active.isEmpty && recent.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 16)).foregroundStyle(Theme.tertiary)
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
                        .notchHelp("Estimate from public list prices per model family. Not a bill.")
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
                            .notchHelp(hasReportedUsage ? "Reported tokens today" : "No local token counts reported today")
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
                    .notchHelp(firstLimit)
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
                .notchHelp(s.tool.rawValue)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(s.project).font(.system(size: 11.5, weight: .bold)).lineLimit(1).notchHelp(s.project)
                    AIChip(text: running ? "Running" : "Idle", tint: running ? Theme.green : Theme.secondary)
                    if !s.model.isEmpty { AIChip(text: s.model, tint: Theme.blue) }
                    AIChip(text: s.tool.rawValue)
                    if let profile = s.profile { AIChip(text: profile) }
                }
                if !s.snippet.isEmpty {
                    Text(s.snippet).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Theme.secondary)
                        .lineLimit(1).truncationMode(.tail).notchHelp(s.snippet)
                }
            }
            Spacer(minLength: 4)
            Text(s.modified, style: .relative).font(.system(size: 9.5)).foregroundStyle(Theme.tertiary)
                .lineLimit(1).fixedSize().notchHelp("Last activity")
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
                        .notchHelp("\(AIFormat.tokens(vals[i])) tokens")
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
