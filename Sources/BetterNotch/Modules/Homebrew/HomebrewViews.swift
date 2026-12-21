import AppKit
import SwiftUI

struct BrewTabView: View {
    @ObservedObject var module: HomebrewModule
    @State private var tab: BrewTab = .installed
    @State private var query = ""
    @State private var confirmation: BrewConfirmation?

    private enum BrewConfirmation: Identifiable {
        case upgrade(BrewPackage), upgradeAll, uninstall(BrewPackage)

        var id: String {
            switch self {
            case .upgrade(let package): "upgrade:" + package.id
            case .upgradeAll: "upgrade-all"
            case .uninstall(let package): "uninstall:" + package.id
            }
        }
    }

    private var changing: Bool { module.mutating || module.refreshInFlight }

    enum BrewTab: String, CaseIterable, Identifiable {
        case installed = "Installed"
        case outdated = "Outdated"
        case search = "Search"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
        if module.locating {
            ProgressView("Looking for Homebrew…").controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if module.brewPath == nil {
            BrewMissingView(module: module)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Picker("View", selection: $tab) {
                        ForEach(BrewTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    Spacer(minLength: 4)
                    if tab == .outdated, !module.outdated.isEmpty {
                        Button {
                            confirmation = .upgradeAll
                        } label: {
                            Label("Upgrade all", systemImage: "arrow.up.circle")
                        }
                        .controlSize(.small)
                        .disabled(changing)
                    }
                    NotchIconButton(symbol: "arrow.clockwise", size: 26, help: "Check for updates") {
                        module.refresh()
                    }
                    .disabled(changing)
                }

                if tab == .search {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Theme.tertiary)
                        TextField("Search formulae and casks", text: $query)
                            .textFieldStyle(.plain)
                        if module.searching {
                            ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
                        }
                    }
                    .font(.system(size: 11))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.card))
                }

                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 4) {
                        rows
                    }
                }

                BrewStatusBar(module: module)
            }
            .onChange(of: query) { _, text in module.setSearch(text) }
            .onChange(of: tab) { module.setSearch(tab == .search ? query : "") }
            .alert(item: $confirmation) { action in
                switch action {
                case .uninstall(let package):
                    Alert(title: Text("Uninstall \(package.name)?"),
                          message: Text("This removes the \(package.kind.rawValue) from your Mac."),
                          primaryButton: .destructive(Text("Uninstall")) { module.uninstall(package) },
                          secondaryButton: .cancel())
                case .upgrade(let package):
                    Alert(title: Text("Upgrade \(package.name)?"),
                          message: Text("Homebrew may also install or upgrade dependencies."),
                          primaryButton: .default(Text("Upgrade")) { module.upgrade(package) },
                          secondaryButton: .cancel())
                case .upgradeAll:
                    Alert(title: Text("Upgrade all Homebrew packages?"),
                          message: Text("This upgrades eligible formulae and casks using the current package index."),
                          primaryButton: .default(Text("Upgrade All")) { module.upgradeAll() },
                          secondaryButton: .cancel())
                }
            }
        }
        }
        .onAppear { module.appear(); if tab == .search { module.setSearch(query) } }
        .onDisappear { module.setSearch(""); module.disappear() }
        .notchStyle()
    }

    @ViewBuilder
    private var rows: some View {
        switch tab {
        case .installed:
            if module.installed.isEmpty {
                emptyText(module.refreshError ?? (module.hasLoaded ? "Nothing installed through Homebrew yet." : "Checking installed packages…"))
            }
            ForEach(module.installed) { package in
                BrewRow(package: package, detail: detail(version: package.installedVersion, desc: package.desc)) {
                    NotchIconButton(symbol: "trash", size: 24, help: "Uninstall \(package.name)", tint: .red) {
                        confirmation = .uninstall(package)
                    }
                    .disabled(changing)
                }
            }
        case .outdated:
            if module.outdated.isEmpty {
                emptyText(module.refreshError ?? (module.hasLoaded ? "Everything is up to date." : "Checking for outdated packages…"))
            }
            ForEach(module.outdated) { package in
                BrewRow(package: package,
                        detail: "\(package.installedVersion ?? "?") → \(package.latestVersion ?? "?")") {
                    Button("Upgrade") { confirmation = .upgrade(package) }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Upgrade \(package.name)")
                        .disabled(changing)
                }
            }
        case .search:
            if let error = module.searchError {
                emptyText(error)
            } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emptyText("Type a name to search Homebrew.")
            } else if module.results.isEmpty && !module.searching {
                emptyText("No results.")
            }
            ForEach(module.results) { package in
                BrewRow(package: package, detail: module.isInstalled(package) ? "Installed" : "Not installed") {
                    if module.isInstalled(package) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                            .help("Installed")
                    } else {
                        Button("Install") { module.install(package) }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel("Install \(package.name)")
                            .disabled(changing || !module.hasLoaded)
                    }
                }
            }
        }
    }

    private func detail(version: String?, desc: String?) -> String {
        [version, desc].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.secondary)
            .lineLimit(3)
            .help(text)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
    }
}

private struct BrewRow<Actions: View>: View {
    let package: BrewPackage
    let detail: String
    let actions: Actions
    @State private var hovered = false

    init(package: BrewPackage, detail: String, @ViewBuilder actions: () -> Actions) {
        self.package = package
        self.detail = detail
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: package.kind == .cask ? "macwindow" : "shippingbox")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(package.name)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .help(package.name)
                    Text(package.kind == .cask ? "cask" : "formula")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Theme.card))
                }
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .help(detail)
                }
            }
            Spacer(minLength: 6)
            actions
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hovered ? Theme.cardHover : Theme.card))
        .onHover { hovered = $0 }
    }
}

private struct BrewStatusBar: View {
    @ObservedObject var module: HomebrewModule

    var body: some View {
        let error = module.operationError ?? module.refreshError
        let message = module.queued > 0 ? module.status : (error ?? module.status)
        HStack(spacing: 6) {
            if module.queued > 0 {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
            }
            Text(message.isEmpty ? "Ready" : message)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(error != nil && module.queued == 0 ? Color.orange : Theme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(message)
            Spacer(minLength: 4)
            if module.queued > 1 {
                Text("\(module.queued - 1) queued")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.card))
    }
}

private struct BrewMissingView: View {
    @ObservedObject var module: HomebrewModule

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "mug")
                .font(.system(size: 22))
                .foregroundStyle(Theme.accent)
            Text("Homebrew isn’t installed")
                .font(.system(size: 12, weight: .semibold))
            Text("Install it from brew.sh. Better Notch looks for /opt/homebrew/bin/brew and /usr/local/bin/brew.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button("Open brew.sh") {
                    if let url = URL(string: "https://brew.sh") { NSWorkspace.shared.open(url) }
                }
                .controlSize(.small)
                Button("Check again") { module.refresh() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BrewWidgetView: View {
    @ObservedObject var module: HomebrewModule

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Homebrew").font(.system(size: 11, weight: .semibold)).lineLimit(1)
            if module.locating {
                Text("Checking…").foregroundStyle(Theme.secondary)
            } else if module.brewPath == nil {
                Text("Not installed").foregroundStyle(Theme.secondary)
            } else if let error = module.refreshError {
                Text("Check failed").foregroundStyle(.orange).help(error)
            } else if !module.hasLoaded {
                Text("Checking…").foregroundStyle(Theme.secondary)
            } else if module.outdated.isEmpty {
                Text("Up to date").fontWeight(.semibold)
                Text("\(module.installed.count) packages").foregroundStyle(Theme.secondary)
            } else {
                Text("\(module.outdated.count)")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.accent)
                Text(module.outdated.count == 1 ? "update" : "updates")
                    .foregroundStyle(Theme.secondary)
            }
        }
        .font(.system(size: 11))
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
        .notchStyle()
    }
}

struct BrewSettingsView: View {
    @ObservedObject var module: HomebrewModule

    var body: some View {
        Form {
            Section("Homebrew") {
                LabeledContent("Executable") {
                    Text(module.locating ? "Looking for Homebrew…" : (module.brewPath ?? "Not found"))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
                LabeledContent("Installed", value: module.hasLoaded ? "\(module.installed.count)" : "—")
                LabeledContent("Outdated", value: module.hasLoaded ? "\(module.outdated.count)" : "—")
                Button("Check for Updates Now") { module.refresh() }
                    .disabled(module.refreshInFlight || module.mutating)
                if let error = module.operationError ?? module.refreshError { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            Section {
                Text("Commands run one at a time in the background. Brew’s auto-update is switched off, so the outdated list uses the package index already on this Mac. Run brew update in Terminal to refresh that index.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { module.appear() }
        .onDisappear { module.disappear() }
    }
}
