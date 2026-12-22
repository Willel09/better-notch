import SwiftUI

private struct AIUsageChip: View {
    let text: String
    var tint: Color = Theme.secondary
    var body: some View {
        Text(text).font(.system(size: 8.5, weight: .semibold)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .foregroundStyle(tint)
            .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.16)))
    }
}

struct AIUsageView: View {
    @ObservedObject var module: AIUsageModule
    @State private var adding = false
    @State private var editing: UUID?

    var body: some View {
        VStack(spacing: 6) {
            NotchHeader("AI Usage") {
                NotchChip("\(module.accounts.count) account\(module.accounts.count == 1 ? "" : "s")")
            } trailing: {
                NotchIconButton(symbol: "plus", size: 22, help: "Add subscription") { adding = true }
                    .popover(isPresented: $adding, arrowEdge: .bottom) {
                        AIUsageAccountForm(module: module, account: module.defaultAccount(.claude), isNew: true) { adding = false }
                            .padding(12).frame(width: 290)
                    }
                NotchIconButton(symbol: "arrow.clockwise", size: 22, help: "Refresh") { module.refresh() }
            }
            if module.accounts.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: module.symbol).font(.system(size: 20)).foregroundStyle(Theme.tertiary)
                    Text("Add a subscription, or use “Detect my subscriptions” in settings.")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 5) {
                            ForEach(module.accounts) { a in row(a, now: ctx.date) }
                        }
                    }
                }
            }
        }
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }

    private func row(_ a: AIUsageAccount, now: Date) -> some View {
        let r = module.reading(for: a, now: now)
        return NotchRow {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: a.provider.symbol).font(.system(size: 11)).foregroundStyle(Theme.blue)
                        .frame(width: 22, height: 22).background(RoundedRectangle(cornerRadius: 6).fill(Theme.card))
                    Text(a.label).font(.system(size: 11.5, weight: .bold)).lineLimit(1)
                    AIUsageChip(text: a.plan, tint: Theme.blue)
                    switch r.kind {
                    case .live: AIUsageChip(text: a.provider == .chatgpt ? "live · Codex CLI" : "live", tint: Theme.green)
                    case .estimate: AIUsageChip(text: "estimate", tint: Theme.orange)
                    case .none: EmptyView()
                    }
                    Spacer(minLength: 0)
                    NotchIconButton(symbol: "slider.horizontal.3", size: 18, help: "Edit \(a.label)") { editing = a.id }
                        .popover(isPresented: Binding(get: { editing == a.id }, set: { if !$0 { editing = nil } }), arrowEdge: .bottom) {
                            AIUsageAccountForm(module: module, account: a, isNew: false) { editing = nil }
                                .padding(12).frame(width: 290)
                        }
                }
                if r.windows.isEmpty {
                    HStack {
                        Text(r.note ?? "").font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(2)
                        Spacer(minLength: 0)
                        if let d = r.monthlyReset {
                            Text("renews in \(AILimitStyle.countdown(to: d, now: now).replacingOccurrences(of: "resets in ", with: ""))")
                                .font(.system(size: 9.5)).foregroundStyle(Theme.tertiary)
                        }
                    }
                } else {
                    ForEach(Array(r.windows.prefix(2).enumerated()), id: \.offset) { _, w in bar(w, estimate: r.kind == .estimate, now: now) }
                }
            }
        }
    }

    private func bar(_ w: AILimitWindow, estimate: Bool, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(w.label).font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.secondary).frame(width: 42, alignment: .leading)
                NotchBar(value: w.learning ? 0 : min(w.percent, 100) / 100, tint: w.stale ? Theme.tertiary : AILimitStyle.color(w.percent), height: 4)
                Text(w.learning ? "learning…" : "\(estimate ? "~" : "")\(Int(w.percent.rounded()))%")
                    .font(.system(size: 11, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(w.stale ? Theme.tertiary : .white).frame(width: w.learning ? 58 : 40, alignment: .trailing)
                Text(w.stale ? "stale" : AILimitStyle.countdown(to: w.resetsAt, now: now))
                    .font(.system(size: 9.5)).foregroundStyle(Theme.tertiary).lineLimit(1).frame(width: 82, alignment: .trailing)
            }
            if let d = w.detail {
                (Text(d) + Text(w.cacheDetail ?? "").foregroundColor(Color.white.opacity(0.22)))
                    .font(.system(size: 9)).foregroundStyle(Theme.tertiary).lineLimit(1).padding(.leading, 48)
            }
        }
    }
}

struct AIUsageWidget: View {
    @ObservedObject var module: AIUsageModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !titled { Text("AI Usage").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).lineLimit(1) }
            if module.accounts.isEmpty {
                Spacer(minLength: 0)
                Text("No subscriptions yet").font(.system(size: 10)).foregroundStyle(Theme.tertiary)
            } else {
                ForEach(module.accounts.prefix(2)) { a in
                    let r = module.reading(for: a)
                    let w = r.windows.first
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: a.provider.symbol).font(.system(size: 9)).foregroundStyle(Theme.blue)
                            Text("\(a.label)").font(.system(size: 10, weight: .semibold)).lineLimit(1)
                            Spacer(minLength: 0)
                            Text(w == nil ? "n/a" : (w!.learning ? "learning…" : "\(r.kind == .estimate ? "~" : "")\(Int(w!.percent.rounded()))%"))
                                .font(.system(size: 9.5, weight: .semibold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.7)
                                .foregroundStyle(w == nil ? Theme.tertiary : .white)
                        }
                        if let w {
                            NotchBar(value: w.learning ? 0 : min(w.percent, 100) / 100, tint: w.stale ? Theme.tertiary : AILimitStyle.color(w.percent), height: 3)
                        } else {
                            Capsule().fill(Color.white.opacity(0.08)).frame(height: 3)
                        }
                    }
                    .help(r.note ?? (r.kind == .estimate ? "Estimate from local token usage" : "Live from local data"))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .notchStyle()
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }
}
