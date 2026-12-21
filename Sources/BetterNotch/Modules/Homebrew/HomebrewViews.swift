import AppKit
import SwiftUI

struct BrewTabView: View {
    @ObservedObject var module: HomebrewModule
    @State private var tab: BrewTab = .installed
    @State private var query = ""
    @State private var pendingUninstall: BrewPackage?

    enum BrewTab: String, CaseIterable, Identifiable {
        case installed = "Installed"
        case outdated = "Outdated"
        case search = "Search"
        var id: String { rawValue }
    }

    var body: some View {
        if module.brewPath == nil {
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
                            module.upgradeAll()
                        } label: {
                            Label("Upgrade all", systemImage: "arrow.up.circle")
                        }
                        .controlSize(.small)
                    }
                    NotchIconButton(symbol: "arrow.clockwise", size: 26, help: "Check for updates") {
                        module.refresh()
                    }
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
                    .onChange(of: query) { _, text in module.setSearch(text) }
                }

                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 4) {
                        rows
                    }
                }

                BrewStatusBar(module: module)
            }
            .onAppear {
                if !module.hasLoaded { module.refresh() }
            }
            .alert(item: $pendingUninstall) { package in
                Alert(title: Text("Uninstall \(package.name)?"),
                      message: Text("This removes the \(package.kind.rawValue) from your Mac."),
                      primaryButton: .destructive(Text("Uninstall")) { module.uninstall(package) },
                      secondaryButton: .cancel())
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        switch tab {
        case .installed:
            if module.installed.isEmpty {
                emptyText(module.hasLoaded ? "Nothing installed through Homebrew yet." : "Loading…")
            }
            ForEach(module.installed) { package in
                BrewRow(package: package, detail: detail(version: package.installedVersion, desc: package.desc)) {
                    NotchIconButton(symbol: "trash", size: 24, help: "Uninstall", tint: .red) {
                        pendingUninstall = package
                    }
                }
            }
        case .outdated:
            if module.outdated.isEmpty {
                emptyText(module.hasLoaded ? "Everything is up to date." : "Loading…")
            }
            ForEach(module.outdated) { package in
                BrewRow(package: package,
                        detail: "\(package.installedVersion ?? "?") → \(package.latestVersion ?? "?")") {
                    Button("Upgrade") { module.upgrade(package) }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                }
            }
        case .search:
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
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
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
    }
}

private struct BrewRow<Actions: View>: View {
    let package: BrewPackage
    let detail: String
    let actions: Actions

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
                }
            }
            Spacer(minLength: 6)
            actions
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.card))
    }
}

private struct BrewStatusBar: View {
    @ObservedObject var module: HomebrewModule

    var body: some View {
        HStack(spacing: 6) {
            if module.queued > 0 {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
            }
            Text(module.status.isEmpty ? "Ready" : module.status)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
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
            NotchLabel(text: "Homebrew")
            if module.brewPath == nil {
                Text("Not installed").foregroundStyle(Theme.secondary)
            } else if !module.hasLoaded {
                Text("Checking…").foregroundStyle(Theme.secondary)
            } else if module.outdated.isEmpty {
                Text("Up to date").fontWeight(.semibold)
                Text("\(module.installed.count) packages").foregroundStyle(Theme.secondary)
            } else {
                Text("\(module.outdated.count)")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.accent)
                Text(module.outdated.count == 1 ? "update available" : "updates available")
                    .foregroundStyle(Theme.secondary)
            }
        }
        .font(.system(size: 11))
    }
}

struct BrewSettingsView: View {
    @ObservedObject var module: HomebrewModule

    var body: some View {
        Form {
            Section("Homebrew") {
                LabeledContent("Executable") {
                    Text(module.brewPath ?? "Not found")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
                LabeledContent("Installed") { Text("\(module.installed.count)") }
                LabeledContent("Outdated") { Text("\(module.outdated.count)") }
                Button("Check for updates now") { module.refresh() }
            }
            Section {
                Text("Commands run one at a time in the background. Brew’s auto-update is switched off, so the outdated list uses the package index already on this Mac. Run brew update in Terminal to refresh that index.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
