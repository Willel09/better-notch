import SwiftUI

struct SwitcherGrid: View {
    static let columnPitch: CGFloat = 172
    static let rowPitch: CGFloat = 138

    @ObservedObject var module: SwitcherModule
    let columns: Int

    var body: some View {
        let matches = module.results
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: module.search.isEmpty ? "rectangle.on.rectangle" : "magnifyingglass")
                    .accessibilityHidden(true)
                Text(module.search.isEmpty ? "Switch Windows" : module.search)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(matches.count) \(matches.count == 1 ? "window" : "windows")")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .frame(height: 39)

            if matches.isEmpty {
                Text(module.search.isEmpty ? "No windows available" : "No matching windows")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.columnPitch - 8), spacing: 8), count: columns),
                                  alignment: .center, spacing: 8) {
                            ForEach(matches) { window in
                                let selected = module.selection == window.id
                                Button { module.choose(window) } label: {
                                    card(window, selected: selected)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(window.title.isEmpty ? window.appName : "\(window.displayTitle), \(window.appName)")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .notchHelp(window.displayTitle)
                                .id(window.id)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onChange(of: module.selection, initial: true) { _, selected in
                        if let selected { scroll.scrollTo(selected) }
                    }
                }
            }

            HStack(spacing: 14) {
                Label("Type to search", systemImage: "magnifyingglass")
                Spacer(minLength: 0)
                Text("⇥ Next")
                Text("↩ Open")
                Text("⎋ Cancel")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(height: 37)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .notchStyle()
    }

    private func card(_ window: SwitcherWindow, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.23))
                if let id = window.windowID, let image = module.thumbnails[id] {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    appIcon(window, size: 48)
                }
            }
            .frame(height: 91)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 5) {
                appIcon(window, size: 16)
                Text(window.displayTitle)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if window.minimized {
                    Image(systemName: "minus.circle").font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .notchHelp("Minimized")
                }
            }
        }
        .padding(7)
        .frame(width: Self.columnPitch - 8, height: Self.rowPitch - 8)
        .background(selected ? Theme.blue.opacity(0.28) : Theme.row, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? Theme.blue : Color.clear, lineWidth: 1.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func appIcon(_ window: SwitcherWindow, size: CGFloat) -> some View {
        Group {
            if let icon = window.icon {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: "macwindow").font(.system(size: size * 0.75))
            }
        }
        .frame(width: size, height: size)
    }
}
