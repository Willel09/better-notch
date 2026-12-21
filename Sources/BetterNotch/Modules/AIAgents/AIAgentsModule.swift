import SwiftUI

@MainActor
final class AIAgentsModule: NotchModule, ObservableObject {
    let id = "aiagents"
    let title = "AI Agents"
    let symbol = "sparkles"
    let category = ModuleCategory.dev
    let summary = "Follow Claude Code, Codex and OpenCode sessions: tokens, cost estimate and live work."
    let hasNotchTab = true
    let preferredHeight: CGFloat = 190

    @Published private(set) var snapshot = AISnapshot()

    private let engine = AIAgentsEngine()
    private var timer: Timer?
    private var busy = false
    private var workStart: [String: Date] = [:]
    private var lastWorking: [String: AIActiveSession] = [:]
    private let activityID = "aiagents.live"

    func start() {
        guard timer == nil else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        LiveActivityCenter.shared.remove(activityID)
        workStart = [:]; lastWorking = [:]
    }

    func tick() {
        guard !busy else { return }
        busy = true
        engine.refresh { [weak self] snap in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.busy = false
                    guard self.timer != nil else { return }
                    self.snapshot = snap
                    self.updateActivity(snap)
                }
            }
        }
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
        if let s = working.first {
            let name = s.project
            LiveActivityCenter.shared.set(LiveActivity(
                id: activityID, priority: 20,
                leading: AnyView(Image(systemName: "sparkles").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent).symbolEffect(.pulse)),
                trailing: AnyView(Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1).foregroundStyle(.white))))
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

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "aiagents.open", title: "Show AI Agents", symbol: "sparkles", keywords: ["claude", "codex", "tokens"]) { Notch.open(tab: "aiagents") }]
    }
}

private struct AIAgentsWidget: View {
    @ObservedObject var module: AIAgentsModule
    var body: some View {
        let active = module.snapshot.sessions.count
        VStack(alignment: .leading, spacing: 4) {
            Label("AI Agents", systemImage: "sparkles").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
            Spacer(minLength: 0)
            Text(AIFormat.tokens(module.snapshot.todayTokens())).font(.system(size: 26, weight: .semibold, design: .rounded))
            Text("tokens today").font(.system(size: 10)).foregroundStyle(Theme.tertiary)
            Text(active == 0 ? "idle" : "\(active) active").font(.system(size: 11, weight: .medium))
                .foregroundStyle(active == 0 ? Theme.tertiary : Theme.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notchStyle()
    }
}

private struct AIAgentsView: View {
    @ObservedObject var module: AIAgentsModule

    var body: some View {
        let snap = module.snapshot
        HStack(alignment: .top, spacing: 10) {
            NotchCard {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        NotchLabel(text: "Today")
                        Spacer()
                        Text(String(format: "≈ $%.2f est.", snap.todayCost())).font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                            .help("Estimate from public list prices per model family. Not a bill.")
                    }
                    ForEach(AITool.allCases, id: \.self) { t in
                        let u = snap.todayUsage(t)
                        HStack(spacing: 6) {
                            Image(systemName: t.symbol).font(.system(size: 10)).foregroundStyle(Theme.accent).frame(width: 14)
                            Text(t.rawValue).font(.system(size: 11))
                            Spacer()
                            Text(AIFormat.tokens(u.total)).font(.system(size: 11, weight: .semibold, design: .rounded))
                            Text(String(format: "$%.2f", snap.cost(t))).font(.system(size: 10)).foregroundStyle(Theme.tertiary).frame(width: 40, alignment: .trailing)
                        }
                    }
                    if let lim = snap.codexLimit {
                        Text("Codex: \(lim)").font(.system(size: 10)).foregroundStyle(Theme.tertiary)
                    }
                    Spacer(minLength: 0)
                    NotchLabel(text: "Last 7 days")
                    AIWeekChart(snapshot: snap)
                }
            }
            .frame(width: 250)
            NotchCard {
                VStack(alignment: .leading, spacing: 6) {
                    NotchLabel(text: "Active sessions")
                    if snap.sessions.isEmpty {
                        Spacer()
                        Text("No agent active in the last 2 minutes.").font(.system(size: 11)).foregroundStyle(Theme.tertiary)
                        Spacer()
                    } else {
                        ForEach(snap.sessions.prefix(4)) { s in
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Circle().fill(s.working ? Theme.accent : Theme.tertiary).frame(width: 6, height: 6)
                                    Text(s.project).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                    Spacer()
                                    Text(s.model).font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1)
                                }
                                if !s.snippet.isEmpty {
                                    Text(s.snippet).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .notchStyle()
    }
}

private struct AIWeekChart: View {
    let snapshot: AISnapshot
    var body: some View {
        let cal = Calendar.current
        let days = (0..<7).map { cal.date(byAdding: .day, value: -(6 - $0), to: Date())! }
        let vals = days.map { snapshot.tokens(on: $0) }
        let mx = max(vals.max() ?? 1, 1)
        HStack(alignment: .bottom, spacing: 5) {
            ForEach(0..<7, id: \.self) { i in
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(i == 6 ? Theme.accent : Theme.accent.opacity(0.4))
                        .frame(height: max(2, 34 * CGFloat(vals[i]) / CGFloat(mx)))
                        .help("\(AIFormat.tokens(vals[i])) tokens")
                    Text(days[i].formatted(.dateTime.weekday(.narrow))).font(.system(size: 8)).foregroundStyle(Theme.tertiary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 48, alignment: .bottom)
    }
}
