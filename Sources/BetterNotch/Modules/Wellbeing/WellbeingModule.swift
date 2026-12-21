import AppKit
import SwiftUI

@MainActor
final class WellbeingModule: NotchModule, ObservableObject {
    let id = "wellbeing", title = "Wellbeing", symbol = "heart.fill", category = ModuleCategory.productivity
    let summary = "Break, water and 20-20-20 eye-rest reminders with daily rings."
    let hasNotchTab = true
    @AppStorage(prefKey("wellbeing", "water")) private var water = 0
    @AppStorage(prefKey("wellbeing", "breaks")) private var breaks = 0
    @AppStorage(prefKey("wellbeing", "mindful")) private var mindful = 0
    @AppStorage(prefKey("wellbeing", "breakGoal")) private var breakGoal = 8
    @AppStorage(prefKey("wellbeing", "waterGoal")) private var waterGoal = 8
    @AppStorage(prefKey("wellbeing", "mindfulGoal")) private var mindfulGoal = 10
    @AppStorage(prefKey("wellbeing", "interval")) private var interval = 50
    @AppStorage(prefKey("wellbeing", "eyeRest")) private var eyeRest = false
    @Published private var breath = false
    private var timer: Timer?
    private var locked = false
    private var activeMinutes = 0
    private var snoozedUntil = Date.distantPast
    func start() {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(lock), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(unlock), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
    }
    func stop() { timer?.invalidate(); timer = nil; DistributedNotificationCenter.default().removeObserver(self); NotchOverlay.shared.dismiss(id: "wellbeing") }
    @objc private func lock() { locked = true }
    @objc private func unlock() { locked = false }
    private func tick() { guard !locked, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) <= 120 else { return }; activeMinutes += 1; if activeMinutes >= interval, Date() >= snoozedUntil { activeMinutes = 0; showBreak() }; if eyeRest && activeMinutes > 0 && activeMinutes % 20 == 0 { showEyes() } }
    private func showBreak() { NotchOverlay.shared.present(id: "wellbeing", size: CGSize(width: 350,height: 125), AnyView(VStack(spacing: 10) { Text("Time for a break").font(.headline); HStack { Button("Start 5-min break") { self.breaks += 1; self.activeMinutes = -5; NotchOverlay.shared.dismiss(id: "wellbeing") }; Button("Skip") { NotchOverlay.shared.dismiss(id: "wellbeing") }; Button("Snooze 10 min") { self.snoozedUntil = Date().addingTimeInterval(600); NotchOverlay.shared.dismiss(id: "wellbeing") } }.controlSize(.small) }.padding().notchStyle())) }
    private func showEyes() { NotchOverlay.shared.present(id: "wellbeing", size: CGSize(width: 280,height: 90), AnyView(VStack { Text("Look 20 feet away").font(.headline); Text("20-second eye rest · close to skip").font(.caption).foregroundStyle(Theme.secondary) }.padding().notchStyle())) }
    func notchView() -> AnyView { AnyView(VStack(spacing: 12) { HStack { WellbeingRing(value: breaks, goal: breakGoal, color: .green, label: "Breaks"); WellbeingRing(value: water, goal: waterGoal, color: .cyan, label: "Water"); WellbeingRing(value: mindful, goal: mindfulGoal, color: .purple, label: "Mindful") }; HStack { Text("Water"); Button("−") { self.water = max(0,self.water-1) }; Text("\(water)"); Button("+") { self.water += 1 }; Spacer(); Button(breath ? "Stop breathing" : "Box breathing") { self.breath.toggle(); if !self.breath { self.mindful += 1 } }; if breath { TimelineView(.animation(minimumInterval: 0.1)) { _ in Text(["Breathe in", "Hold", "Breathe out", "Hold"][Int(Date().timeIntervalSince1970 / 4) % 4]).font(.caption).foregroundStyle(Theme.accent) } } }.font(.system(size: 12)) }.padding(12).notchStyle()) }
    func widgetView() -> AnyView? { AnyView(HStack { WellbeingRing(value: breaks, goal: breakGoal, color: .green, label: "Break"); WellbeingRing(value: water, goal: waterGoal, color: .cyan, label: "Water"); WellbeingRing(value: mindful, goal: mindfulGoal, color: .purple, label: "Mind") }.notchStyle()) }
    func settingsView() -> AnyView? { AnyView(Form { Stepper("Break reminder: every \(interval) active min", value: $interval, in: 20...180, step: 10); Stepper("Break goal", value: $breakGoal, in: 1...20); Stepper("Water glasses goal", value: $waterGoal, in: 1...20); Stepper("Mindful minutes goal", value: $mindfulGoal, in: 1...60); Toggle("20-20-20 eye-rest reminders", isOn: $eyeRest) }.formStyle(.grouped)) }
}
private struct WellbeingRing: View { let value: Int; let goal: Int; let color: Color; let label: String; var body: some View { VStack(spacing: 3) { ZStack { Circle().stroke(color.opacity(0.2),lineWidth: 4); Circle().trim(from: 0,to:min(Double(value)/Double(max(goal,1)),1)).stroke(color,lineWidth:4).rotationEffect(.degrees(-90)); Text("\(value)").font(.system(size: 11,weight:.semibold)) }.frame(width: 35,height: 35); Text(label).font(.system(size: 10)).foregroundStyle(Theme.secondary) } } }
