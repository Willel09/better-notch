import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One Markdown insertion in the format palette.
private enum ScratchFormat: CaseIterable {
    case bold, italic, strike, code, list, number, heading

    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .strike: "Strike"
        case .code: "Code"
        case .list: "List"
        case .number: "Number"
        case .heading: "Heading"
        }
    }

    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .strike: "strikethrough"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .list: "list.bullet"
        case .number: "list.number"
        case .heading: "textformat.size"
        }
    }

    /// Inline marker that wraps the selection, or nil for line prefixes.
    var wrap: String? {
        switch self {
        case .bold: "**"
        case .italic: "*"
        case .strike: "~~"
        case .code: "`"
        default: nil
        }
    }

    var prefix: String {
        switch self {
        case .list: "- "
        case .number: "1. "
        case .heading: "## "
        default: ""
        }
    }
}

/// Notch tab for the Scratchpad module.
struct ScratchpadNotchView: View {
    @ObservedObject var module: ScratchpadModule
    @State private var preview = false
    @State private var formatMode = false
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if !module.loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let note = module.selectedNote {
                HStack(alignment: .top, spacing: 10) {
                    Group {
                        if formatMode { formatPalette(note) } else { noteList }
                    }
                    .frame(width: 190)
                    NotchVDivider()
                    VStack(spacing: 4) {
                        editor(note)
                        footer(note)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    // MARK: header

    private var header: some View {
        NotchHeader("Notes", subtitle: module.loaded ? "\(module.notes.count)" : nil) {
            HStack(spacing: 0) {
                modeSegment("list.bullet", "Notes list", active: !formatMode) { formatMode = false }
                modeSegment("textformat", "Format", active: formatMode) { formatMode = true }
            }
            .padding(2).background(Capsule().fill(Theme.card))
        } trailing: {
            if let note = module.selectedNote {
                NotchIconButton(symbol: preview ? "pencil" : "eye", size: 22, help: preview ? "Edit" : "Preview Markdown",
                                tint: preview ? Theme.blue : .white) { preview.toggle() }
                NotchIconButton(symbol: "doc.on.doc", size: 22, help: "Copy note text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(note.body, forType: .string)
                }
                .disabled(note.body.isEmpty)
                NotchIconButton(symbol: "square.and.arrow.up", size: 22, help: "Export as Markdown") { export(note) }
                NotchIconButton(symbol: "trash", size: 22, help: "Delete note") { closeNote(note) }
            }
            NotchIconButton(symbol: "plus", size: 22, help: "New note") { module.addNote() }
        }
    }

    private func modeSegment(_ symbol: String, _ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold))
                .foregroundStyle(active ? .black : Theme.secondary)
                .frame(width: 26, height: 16)
                .background(Capsule().fill(active ? Color.white : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .notchHelp(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: list

    private var noteList: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(module.notes) { note in noteRow(note) }
            }
        }
    }

    private func previewText(_ note: ScratchNote) -> String {
        let flat = note.body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " • ")
        return flat.isEmpty ? "Empty note" : String(flat.prefix(80))
    }

    private func noteRow(_ note: ScratchNote) -> some View {
        let selected = note.id == module.selectedNote?.id
        return HStack(alignment: .top, spacing: 7) {
            Circle().fill(selected ? Theme.blue : Theme.tertiary).frame(width: 5, height: 5).padding(.top, 5)
            VStack(alignment: .leading, spacing: 1) {
                if renamingID == note.id {
                    TextField("Name", text: $renameText)
                        .textFieldStyle(.plain).font(.system(size: 11, weight: .bold))
                        .focused($renameFocused)
                        .onSubmit { commitRename(note.id) }
                        .onExitCommand { renamingID = nil }
                        .onChange(of: renameFocused) { if !renameFocused && renamingID == note.id { commitRename(note.id) } }
                        .accessibilityLabel("Note name")
                } else {
                    Text(note.title).font(.system(size: 11, weight: .bold)).lineLimit(1)
                        .foregroundStyle(selected ? Theme.blue : .white)
                        .notchHelp("\(note.title) — double-click to rename")
                }
                Text(previewText(note)).font(.system(size: 9)).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? Theme.card : .clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { beginRename(note) }
        .onTapGesture { module.select(note.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Rename") { beginRename(note) }
    }

    private func beginRename(_ note: ScratchNote) {
        module.select(note.id)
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

    private func closeNote(_ note: ScratchNote) {
        if !note.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let alert = NSAlert()
            alert.messageText = "Delete \"\(note.title)\"?"
            alert.informativeText = "The note is deleted from disk."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete Note")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        module.closeNote(note.id)
    }

    // MARK: format palette

    private func formatPalette(_ note: ScratchNote) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 4)
        return VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(ScratchFormat.allCases, id: \.self) { format in
                    Button { apply(format, to: note) } label: {
                        VStack(spacing: 3) {
                            Image(systemName: format.symbol).font(.system(size: 13, weight: .semibold))
                            Text(format.title).font(.system(size: 8, weight: .medium)).foregroundStyle(Theme.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.row))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(preview)
                    .accessibilityLabel(format.title)
                }
            }
            Text(preview ? "Switch back to editing to format text." : "Select text, then tap a style. Markdown is inserted at the cursor.")
                .font(.system(size: 9)).foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// Inserts Markdown through the focused text view so undo and autosave keep working.
    private func apply(_ format: ScratchFormat, to note: ScratchNote) {
        let panel = NSApp.windows.first { $0 is NotchPanel }
        guard let textView = panel?.firstResponder as? NSTextView, textView.isEditable else {
            let separator = note.body.isEmpty || note.body.hasSuffix("\n") ? "" : "\n"
            let addition = format.wrap.map { "\($0)\($0)" } ?? format.prefix
            module.setBody(note.body + separator + addition, for: note.id)
            return
        }
        let text = textView.string as NSString
        let range = textView.selectedRange()
        if let marker = format.wrap {
            let selected = text.substring(with: range)
            textView.insertText("\(marker)\(selected)\(marker)", replacementRange: range)
            if range.length == 0 {
                textView.setSelectedRange(NSRange(location: range.location + marker.count, length: 0))
            }
        } else {
            let line = text.lineRange(for: NSRange(location: range.location, length: 0))
            textView.insertText(format.prefix, replacementRange: NSRange(location: line.location, length: 0))
        }
    }

    // MARK: editor

    @ViewBuilder
    private func editor(_ note: ScratchNote) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.card)
            if preview {
                ScrollView(.vertical, showsIndicators: false) {
                    if note.body.isEmpty {
                        Text("Nothing to preview").font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(rendered(note.body)).font(.system(size: 12)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            } else {
                TextEditor(text: Binding(
                    get: { note.body },
                    set: { module.setBody($0, for: note.id) }
                ))
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .padding(4)
                .accessibilityLabel("\(note.title) text")
                .simultaneousGesture(TapGesture().onEnded { activateForTyping() })
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func footer(_ note: ScratchNote) -> some View {
        let words = note.body.split(whereSeparator: { $0.isWhitespace }).count
        return HStack(spacing: 6) {
            Text("\(words) \(words == 1 ? "word" : "words")")
                .font(.system(size: 9)).foregroundStyle(Theme.tertiary)
            if let error = module.saveError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 9)).foregroundStyle(Theme.orange)
                    .lineLimit(1).truncationMode(.tail).notchHelp(error)
            }
            Spacer(minLength: 0)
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
