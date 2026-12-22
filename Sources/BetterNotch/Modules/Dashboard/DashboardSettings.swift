import AppKit
import SwiftUI

struct DashboardSettings: View {
    @ObservedObject var module: DashboardModule
    @ObservedObject private var registry = ModuleRegistry.shared
    @ObservedObject private var catalog = MXAppCatalog.shared
    @ObservedObject private var shortcuts = MXShortcuts.shared
    @State private var editingProfile = ""
    @State private var editingLauncher = ""
    @State private var appQuery = ""
    @State private var focusModes: [MXFocus.Mode] = []
    @AppStorage(MXQuotes.customKey) private var customQuotes = ""

    private static let symbols = ["house.fill", "briefcase.fill", "moon.fill", "sun.max.fill", "gamecontroller.fill", "book.fill",
                                  "music.note", "hammer.fill", "graduationcap.fill", "airplane", "cup.and.saucer.fill", "figure.run",
                                  "person.fill", "leaf.fill", "chevron.left.forwardslash.chevron.right", "heart.fill"]

    var body: some View {
        Form {
            layoutSection
            profileSection
            switchingSection
            launcherSection
            shortcutsSection
            quotesSection
        }
        .formStyle(.grouped)
        .onAppear {
            if editingProfile.isEmpty { editingProfile = module.activeID }
            if editingLauncher.isEmpty { editingLauncher = module.launchers.first?.id ?? "" }
            catalog.rescan()
            if shortcuts.names.isEmpty { shortcuts.reload() }
            loadFocusModes()
        }
    }

    // MARK: layout

    private var layoutSection: some View {
        Section("Layout") {
            Picker("Style", selection: $module.styleRaw) {
                Text("Flat with dividers").tag("flat")
                Text("Cards").tag("cards")
            }
            .pickerStyle(.segmented)
            Toggle("Show the temperature in the header", isOn: $module.showHeaderBar)
            Toggle("Title row above feature widgets", isOn: $module.widgetTitles)
            LabeledContent("Working hours (Day progress)") {
                HStack(spacing: 4) {
                    DatePicker("", selection: minuteBinding($module.workStart), displayedComponents: .hourAndMinute).labelsHidden()
                    Text("–")
                    DatePicker("", selection: minuteBinding($module.workEnd), displayedComponents: .hourAndMinute).labelsHidden()
                }
            }
            Toggle("Compact height", isOn: $module.compact)
            Toggle("Announce automatic profile switches in the collapsed notch", isOn: $module.announceSwitch)
            Text("Click the pencil in the notch header (or right-click a widget) to change it, make it span two slots or hide headers. Click a widget title or double-click a feature widget to open its tab. The bolt shows whether profiles switch automatically.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: profiles

    private var profileBinding: Binding<DashProfile>? {
        guard let i = module.profiles.firstIndex(where: { $0.id == editingProfile }) else { return nil }
        return Binding(get: { module.profiles.indices.contains(i) ? module.profiles[i] : DashProfile(name: "") },
                       set: { if module.profiles.indices.contains(i) { module.profiles[i] = $0 } })
    }

    @ViewBuilder private var profileSection: some View {
        Section("Profiles") {
            Picker("Edit profile", selection: $editingProfile) {
                ForEach(module.profiles) { p in Label(p.name, systemImage: p.symbol).tag(p.id) }
            }
            if let p = profileBinding {
                TextField("Name", text: p.name)
                Picker("Symbol", selection: p.symbol) {
                    ForEach(Self.symbols, id: \.self) { Image(systemName: $0).tag($0) }
                }
                Toggle("Hide widget headers", isOn: p.hideHeaders)
                Picker("Rows", selection: p.rows) {
                    Text("One row (4 slots)").tag(1)
                    Text("Two rows (8 slots)").tag(2)
                }
                ForEach(0..<(p.wrappedValue.rows * DashboardModule.slotCount), id: \.self) { i in
                    slotRow(i, p)
                }
                HStack {
                    Button("Use now") { module.select(editingProfile) }
                    Spacer()
                    Button("Duplicate") { editingProfile = module.addProfile(name: p.wrappedValue.name + " copy", copying: p.wrappedValue) }
                    Button("Delete", role: .destructive) {
                        guard DashConfirm.ask("Delete profile \u{201C}\(p.wrappedValue.name)\u{201D}?",
                                              detail: "Its schedules and Focus rules are removed too.", button: "Delete") else { return }
                        module.deleteProfile(editingProfile)
                        editingProfile = module.profiles.first?.id ?? ""
                    }
                    .disabled(module.profiles.count < 2)
                }
            }
            Button("New profile") { editingProfile = module.addProfile(name: "Profile \(module.profiles.count + 1)") }
            LabeledContent("Active now") { Text("\(module.active.name) · \(module.activeReason)").foregroundStyle(.secondary) }
        }
    }

    private func slotRow(_ i: Int, _ p: Binding<DashProfile>) -> some View {
        let slot = Binding<DashSlot>(
            get: { p.wrappedValue.slots.indices.contains(i) ? p.wrappedValue.slots[i] : DashSlot() },
            set: { v in
                var prof = p.wrappedValue
                while prof.slots.count < DashboardModule.maxSlots { prof.slots.append(DashSlot()) }
                prof.slots[i] = v
                p.wrappedValue = prof
            })
        let tag = Binding<String>(
            get: {
                let s = slot.wrappedValue
                return s.kind == .module || s.kind == .launcher ? "\(s.kind.rawValue):\(s.ref)" : s.kind.rawValue
            },
            set: { v in
                let parts = v.split(separator: ":", maxSplits: 1).map(String.init)
                var s = slot.wrappedValue
                s.kind = DashSlotKind(rawValue: parts[0]) ?? .auto
                s.ref = parts.count > 1 ? parts[1] : ""
                slot.wrappedValue = s
            })
        return HStack {
            Picker("Row \(i / DashboardModule.slotCount + 1) · slot \(i % DashboardModule.slotCount + 1)", selection: tag) {
                Text("Automatic").tag("auto")
                Text("Empty").tag("empty")
                Divider()
                ForEach(module.widgetCandidates, id: \.id) { m in Text(m.title).tag("module:\(m.id)") }
                if !slot.wrappedValue.ref.isEmpty, slot.wrappedValue.kind == .module, !module.widgetCandidates.contains(where: { $0.id == slot.wrappedValue.ref }) {
                    Text("\(slot.wrappedValue.ref) (not installed)").tag("module:\(slot.wrappedValue.ref)")
                }
                Divider()
                ForEach(module.launchers) { l in Text("Launcher · \(l.name)").tag("launcher:\(l.id)") }
                Text("Shortcuts").tag("actions")
                Text("Date & clock").tag("clock")
                Text("Day progress").tag("progress")
                Text("Today's events").tag("events")
                Text("Calculator").tag("calculator")
                Text("Quote").tag("quote")
            }
            Toggle("Wide", isOn: Binding(get: { slot.wrappedValue.wide }, set: { var s = slot.wrappedValue; s.wide = $0; slot.wrappedValue = s }))
                .toggleStyle(.checkbox)
                .help("Span two of the four slots")
        }
    }

    // MARK: switching

    @ViewBuilder private var switchingSection: some View {
        Section("Time-based switching") {
            ForEach($module.schedules) { $s in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle("", isOn: $s.enabled).labelsHidden()
                        Picker("Profile", selection: $s.profileID) {
                            ForEach(module.profiles) { Text($0.name).tag($0.id) }
                        }
                        Button(role: .destructive) { module.schedules.removeAll { $0.id == s.id } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).accessibilityLabel("Delete schedule")
                    }
                    HStack(spacing: 4) {
                        ForEach(1...7, id: \.self) { wd in
                            let on = s.weekdays.contains(wd)
                            Button(Calendar.current.veryShortWeekdaySymbols[wd - 1]) {
                                if on { s.weekdays.removeAll { $0 == wd } } else { s.weekdays.append(wd) }
                            }
                            .buttonStyle(.bordered)
                            .tint(on ? .accentColor : .gray)
                            .controlSize(.small)
                        }
                        Spacer()
                        DatePicker("", selection: minuteBinding($s.start), displayedComponents: .hourAndMinute).labelsHidden()
                        Text("–")
                        DatePicker("", selection: minuteBinding($s.end), displayedComponents: .hourAndMinute).labelsHidden()
                    }
                }
            }
            Button("Add schedule") {
                let target = module.profiles.first { $0.id != module.profiles.first?.id }?.id ?? module.profiles[0].id
                module.schedules.append(DashSchedule(profileID: target))
            }
            Text("Outside every schedule the first profile is used. Picking a profile by hand holds until the next scheduled change; pin it from the notch to keep it.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("Focus-based switching") {
            Toggle("Switch profile when a Focus turns on", isOn: $module.useFocus)
            if module.useFocus {
                if !MXFocus.readable {
                    Text("macOS only shares the active Focus with apps that have Full Disk Access.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Open Full Disk Access") { Permissions.request(.fullDiskAccess) }
                        Button("Check again") { loadFocusModes() }
                    }
                } else {
                    ForEach($module.focusRules) { $r in
                        HStack {
                            Picker("Focus", selection: $r.focusName) {
                                ForEach(focusModes, id: \.self) { Text($0.name).tag($0.name) }
                                if !focusModes.contains(where: { $0.name == r.focusName }) { Text(r.focusName).tag(r.focusName) }
                            }
                            Picker("Profile", selection: $r.profileID) {
                                ForEach(module.profiles) { Text($0.name).tag($0.id) }
                            }
                            Button(role: .destructive) { module.focusRules.removeAll { $0.id == r.id } } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("Add Focus rule") {
                        module.focusRules.append(DashFocusRule(focusName: focusModes.first?.name ?? "Work", profileID: module.activeID))
                    }
                    .disabled(focusModes.isEmpty)
                    LabeledContent("Active Focus") { Text(module.activeFocus ?? "None").foregroundStyle(.secondary) }
                }
            }
        }
    }

    private func minuteBinding(_ m: Binding<Int>) -> Binding<Date> {
        Binding(get: { DashDayProgress.clock(m.wrappedValue, on: Date()) },
                set: { d in
                    let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                    m.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0)
                })
    }

    private func loadFocusModes() {
        Task.detached(priority: .utility) {
            let modes = MXFocus.modes()
            await MainActor.run { focusModes = modes }
        }
    }

    // MARK: launcher

    private var launcherBinding: Binding<LauncherSet>? {
        guard let i = module.launchers.firstIndex(where: { $0.id == editingLauncher }) else { return nil }
        return Binding(get: { module.launchers.indices.contains(i) ? module.launchers[i] : LauncherSet(name: "") },
                       set: { if module.launchers.indices.contains(i) { module.launchers[i] = $0 } })
    }

    @ViewBuilder private var launcherSection: some View {
        Section("Launcher sets") {
            HStack {
                Picker("Edit set", selection: $editingLauncher) {
                    ForEach(module.launchers) { Text($0.name).tag($0.id) }
                }
                Button("New set") {
                    let s = LauncherSet(name: "Set \(module.launchers.count + 1)")
                    module.launchers.append(s)
                    editingLauncher = s.id
                }
            }
            if let set = launcherBinding {
                TextField("Name", text: set.name)
                Picker("Style", selection: set.style) {
                    ForEach(LauncherStyle.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Stepper("Up to \(set.wrappedValue.perRow) icons per row", value: set.perRow, in: 3...10)
                ForEach(Array(set.wrappedValue.items.enumerated()), id: \.element.id) { idx, item in
                    HStack(spacing: 8) {
                        Image(nsImage: MXIconCache.icon(for: item.path, custom: item.customIcon)).resizable().frame(width: 18, height: 18)
                        TextField("", text: Binding(get: { item.title ?? item.displayName },
                                                    set: { v in set.wrappedValue.items[idx].title = v }))
                            .labelsHidden()
                        if !item.exists { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help("Missing on disk") }
                        Button { move(set, idx, -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless).disabled(idx == 0)
                            .accessibilityLabel("Move \(item.displayName) up")
                        Button { move(set, idx, 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless)
                            .accessibilityLabel("Move \(item.displayName) down")
                            .disabled(idx == set.wrappedValue.items.count - 1)
                        Button(role: .destructive) { set.wrappedValue.items.remove(at: idx) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("Remove \(item.displayName)")
                    }
                }
                HStack {
                    Button("Add files or folders…") { addFiles() }
                    Spacer()
                    Button("Delete set", role: .destructive) {
                        guard DashConfirm.ask("Delete launcher set \u{201C}\(set.wrappedValue.name)\u{201D}?",
                                              detail: "Slots using it will ask you to pick another. Your files are not touched.", button: "Delete") else { return }
                        let gone = editingLauncher
                        module.launchers.removeAll { $0.id == gone }
                        editingLauncher = module.launchers.first?.id ?? ""
                    }
                    .disabled(module.launchers.count < 2)
                }
                TextField("Search apps to add", text: $appQuery)
                let q = appQuery.trimmingCharacters(in: .whitespaces)
                if !q.isEmpty {
                    let matches = catalog.apps.filter { $0.name.localizedCaseInsensitiveContains(q) }.prefix(12)
                    ForEach(Array(matches)) { app in
                        let added = set.wrappedValue.items.contains { $0.path == app.path }
                        HStack {
                            Image(nsImage: MXIconCache.icon(for: app.path)).resizable().frame(width: 18, height: 18)
                            Text(app.name)
                            Spacer()
                            Button(added ? "Added" : "Add") { module.addToLauncher(editingLauncher, paths: [app.path]) }.disabled(added)
                        }
                    }
                    if matches.isEmpty { Text(catalog.scanning ? "Scanning apps…" : "No app matches.").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        Section("Extra app folders") {
            ForEach(catalog.extraFolders, id: \.self) { f in
                HStack {
                    Text(f).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(role: .destructive) { catalog.extraFolders.removeAll { $0 == f } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            Button("Add folder to scan…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                if panel.runModal() == .OK, let u = panel.url, !catalog.extraFolders.contains(u.path) { catalog.extraFolders.append(u.path) }
            }
            Text("\(catalog.apps.count) apps found. You can also drop apps, folders or documents straight onto a launcher card in the notch.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func move(_ set: Binding<LauncherSet>, _ idx: Int, _ delta: Int) {
        let to = idx + delta
        guard set.wrappedValue.items.indices.contains(to) else { return }
        set.wrappedValue.items.swapAt(idx, to)
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        module.addToLauncher(editingLauncher, paths: panel.urls.map(\.path))
    }

    // MARK: shortcuts & quotes

    @ViewBuilder private var shortcutsSection: some View {
        Section("Shortcuts card") {
            if !shortcuts.available {
                Text("The `shortcuts` tool was not found on this Mac.").foregroundStyle(.secondary)
            } else {
                Picker("Style", selection: $module.actionsStyleRaw) {
                    ForEach(LauncherStyle.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                if shortcuts.loading { ProgressView().controlSize(.small) }
                ForEach(shortcuts.names, id: \.self) { name in
                    Toggle(name, isOn: Binding(get: { module.actionNames.contains(name) }, set: { on in
                        if on { module.actionNames.append(name) } else { module.actionNames.removeAll { $0 == name } }
                    }))
                }
                if shortcuts.names.isEmpty && !shortcuts.loading {
                    Text("No shortcuts found. Create some in the Shortcuts app.").font(.caption).foregroundStyle(.secondary)
                }
                // Chosen shortcuts that no longer exist could otherwise never be unticked.
                ForEach(module.actionNames.filter { !shortcuts.names.contains($0) }, id: \.self) { name in
                    HStack {
                        Label("\(name) (not found)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Spacer()
                        Button("Remove") { module.actionNames.removeAll { $0 == name } }
                    }
                }
                if let err = shortcuts.lastError { Text(err).font(.caption).foregroundStyle(.red) }
                Button("Reload shortcuts") { shortcuts.reload() }
            }
        }
    }

    private var quotesSection: some View {
        Section("Quotes card") {
            Toggle("Include built-in quotes", isOn: $module.quotesBuiltIn)
            TextEditor(text: $customQuotes)
                .font(.body)
                .frame(minHeight: 60)
            Text("Your own quotes, one per line. Add \u{201C} — Author\u{201D} at the end to credit someone.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
