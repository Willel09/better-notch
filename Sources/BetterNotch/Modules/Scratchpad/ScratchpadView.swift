import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Notch tab for the Scratchpad module.
struct ScratchpadNotchView: View {
    @ObservedObject var module: ScratchpadModule
    @State private var preview = false
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @State private var hoveredTab: UUID?
    @FocusState private var renameFocused: Bool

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
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(module.notes) { note in
                            tab(note).id(note.id)
                        }
                    }
                }
                .onChange(of: module.selectedID) {
                    if let id = module.selectedID { proxy.scrollTo(id) }
                }
            }
            NotchIconButton(symbol: "plus", size: 22, help: "New note") {
                module.addNote()
            }
            .accessibilityLabel("New note")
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
                    .focused($renameFocused)
                    .onSubmit { commitRename(note.id) }
                    .onExitCommand { renamingID = nil }
                    .onChange(of: renameFocused) { if !renameFocused && renamingID == note.id { commitRename(note.id) } }
                    .accessibilityLabel("Note name")
            } else {
                Text(note.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 120)
                    .help("\(note.title) — double-click to rename")
                    .onTapGesture(count: 2) { beginRename(note) }
                    .onTapGesture { module.select(note.id) }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityAction(named: "Rename") { beginRename(note) }
            }
            if selected && !renaming {
                Button { closeTab(note) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .opacity(0.7)
                }
                .buttonStyle(.plain)
                .help("Close note")
                .accessibilityLabel("Close \(note.title)")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(selected ? Color.black : Color.white)
        .background(Capsule().fill(selected ? Theme.accent : (hoveredTab == note.id ? Theme.cardHover : Theme.card)))
        .contentShape(Capsule())
        .onHover { inside in
            if inside { hoveredTab = note.id } else if hoveredTab == note.id { hoveredTab = nil }
        }
    }

    private func beginRename(_ note: ScratchNote) {
        renameText = note.title
        renamingID = note.id
        activateForTyping()
        DispatchQueue.main.async { renameFocused = true }
    }

    private func commitRename(_ id: UUID) {
        guard renamingID == id else { return }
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
                .accessibilityLabel("\(note.title) text")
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
            if let error = module.saveError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(error)
            }
            Spacer(minLength: 0)
            NotchIconButton(symbol: preview ? "pencil" : "eye", size: 22, help: preview ? "Edit" : "Preview Markdown") {
                preview.toggle()
            }
            .accessibilityLabel(preview ? "Edit note" : "Preview Markdown")
            NotchIconButton(symbol: "doc.on.doc", size: 22, help: "Copy note text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(note.body, forType: .string)
            }
            .accessibilityLabel("Copy note text")
            .disabled(note.body.isEmpty)
            NotchIconButton(symbol: "square.and.arrow.up", size: 22, help: "Export as Markdown") {
                export(note)
            }
            .accessibilityLabel("Export as Markdown")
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
        let safeName = note.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safeName).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        let text = note.body
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try Data(text.utf8).write(to: url, options: .atomic)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t export the note"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    /// The notch panel is non-activating, so text fields need the app and panel made key first.
    private func activateForTyping() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0 is NotchPanel }?.makeKey()
    }
}
