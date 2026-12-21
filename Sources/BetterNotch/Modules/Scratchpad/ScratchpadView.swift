import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Notch tab for the Scratchpad module.
struct ScratchpadNotchView: View {
    @ObservedObject var module: ScratchpadModule
    @State private var preview = false
    @State private var renamingID: UUID?
    @State private var renameText = ""

    var body: some View {
        Group {
            if !module.loaded {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let note = module.selectedNote {
                VStack(spacing: 6) {
                    tabBar
                    editor(note)
                    footer(note)
                }
            }
        }
    }

    // MARK: tabs

    private var tabBar: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(module.notes) { note in
                        tab(note)
                    }
                }
            }
            NotchIconButton(symbol: "plus", size: 22, help: "New note") {
                module.addNote()
            }
        }
    }

    @ViewBuilder
    private func tab(_ note: ScratchNote) -> some View {
        let selected = note.id == module.selectedNote?.id
        let renaming = renamingID == note.id
        HStack(spacing: 4) {
            if renaming {
                TextField("Name", text: $renameText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 96)
                    .onSubmit { commitRename(note.id) }
            } else {
                Text(note.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .onTapGesture(count: 2) { beginRename(note) }
                    .onTapGesture { module.select(note.id) }
            }
            if selected && !renaming {
                Button { closeTab(note) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .opacity(0.7)
                }
                .buttonStyle(.plain)
                .help("Close note")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(selected ? Color.black : Color.white)
        .background(Capsule().fill(selected ? Theme.accent : Theme.card))
        .contentShape(Capsule())
    }

    private func beginRename(_ note: ScratchNote) {
        renameText = note.title
        renamingID = note.id
        activateForTyping()
    }

    private func commitRename(_ id: UUID) {
        module.rename(id, to: renameText)
        renamingID = nil
    }

    private func closeTab(_ note: ScratchNote) {
        if !note.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let alert = NSAlert()
            alert.messageText = "Close \"\(note.title)\"?"
            alert.informativeText = "The note is deleted from disk."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete Note")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        module.closeNote(note.id)
    }

    // MARK: editor

    @ViewBuilder
    private func editor(_ note: ScratchNote) -> some View {
        NotchCard(padding: 8) {
            if preview {
                ScrollView(.vertical, showsIndicators: false) {
                    if note.body.isEmpty {
                        Text("Nothing to preview")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(rendered(note.body))
                            .font(.system(size: 12))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                TextEditor(text: Binding(
                    get: { note.body },
                    set: { module.setBody($0, for: note.id) }
                ))
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .simultaneousGesture(TapGesture().onEnded { activateForTyping() })
            }
        }
    }

    private func footer(_ note: ScratchNote) -> some View {
        let words = note.body.split(whereSeparator: { $0.isWhitespace }).count
        return HStack(spacing: 6) {
            Text("\(words) \(words == 1 ? "word" : "words")")
                .font(.system(size: 10))
                .foregroundStyle(Theme.tertiary)
            Spacer(minLength: 0)
            NotchIconButton(symbol: preview ? "pencil" : "eye", size: 22, help: preview ? "Edit" : "Preview Markdown") {
                preview.toggle()
            }
            NotchIconButton(symbol: "square.and.arrow.up", size: 22, help: "Export as Markdown") {
                export(note)
            }
        }
    }

    private func rendered(_ markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
    }

    // MARK: export and focus

    private func export(_ note: ScratchNote) {
        activateForTyping()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(note.title).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        let text = note.body
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// The notch panel is non-activating, so text fields need the app and panel made key first.
    private func activateForTyping() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0 is NotchPanel }?.makeKey()
    }
}
