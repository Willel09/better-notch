import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private enum FinderToolsCommand: String, CaseIterable, Identifiable {
    case newFile, stage, move, rename, pasteImage, install
    var id: String { rawValue }
    var key: String { prefKey("utilities", "finder.shortcut.\(rawValue)") }

    var title: String {
        switch self {
        case .newFile: "New File in Finder Folder"
        case .stage: "Prepare Finder Selection to Move"
        case .move: "Move Prepared Files to Finder Folder"
        case .rename: "Rename Finder Selection"
        case .pasteImage: "Save Clipboard Image in Finder Folder"
        case .install: "Install App from Mounted Disk Image"
        }
    }

    var symbol: String {
        switch self {
        case .newFile: "doc.badge.plus"
        case .stage: "scissors"
        case .move: "folder.badge.plus"
        case .rename: "pencil"
        case .pasteImage: "photo"
        case .install: "opticaldisc"
        }
    }
}

private enum FinderToolsTemplate: String, CaseIterable {
    case empty = "Empty File"
    case markdown = "Markdown Heading"
    case json = "JSON Object"
    case html = "HTML Page"

    var contents: String {
        switch self {
        case .empty: ""
        case .markdown: "# Untitled\n"
        case .json: "{}\n"
        case .html: """
        <!doctype html>
        <html lang="en">
        <head>
            <meta charset="utf-8">
            <title>Untitled</title>
        </head>
        <body>
        </body>
        </html>

        """
        }
    }
}

@MainActor
final class FinderTools: ObservableObject {
    @AppStorage(prefKey("utilities", "finder.enabled")) var enabled = false {
        didSet {
            objectWillChange.send()
            if enabled { reloadShortcuts() }
            else { clearSession() }
        }
    }
    @Published fileprivate private(set) var preparedCount = 0
    @Published fileprivate private(set) var shortcutConflicts: Set<FinderToolsCommand> = []
    @Published fileprivate private(set) var working = false

    private var prepared: [FinderToolsFile] = []
    private var shortcuts: [HotKey] = []
    private var active = false
    private var task: Task<Void, Never>?
    private weak var dialog: NSAlert?

    func start() {
        active = true
        reloadShortcuts()
    }

    func stop() {
        active = false
        clearSession()
    }

    private func clearSession() {
        shortcuts = []
        shortcutConflicts = []
        prepared = []
        preparedCount = 0
        task?.cancel()
        if let dialog, NSApp.modalWindow === dialog.window { NSApp.abortModal() }
    }

    fileprivate func reloadShortcuts() {
        shortcuts = []
        var conflicts = Set<FinderToolsCommand>()
        guard active, enabled else { return }
        for command in FinderToolsCommand.allCases {
            guard let shortcut = Shortcut.load(command.key, default: nil) else { continue }
            guard let hotkey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.flags, handler: { [weak self] in
                self?.perform(command)
            }) else { conflicts.insert(command); continue }
            shortcuts.append(hotkey)
        }
        shortcutConflicts = conflicts
    }

    func quickActions() -> [QuickAction] {
        guard enabled else { return [] }
        return FinderToolsCommand.allCases.map { command in
            QuickAction(id: "utilities.finder.\(command.rawValue)", title: command.title, symbol: command.symbol,
                        keywords: ["finder", "file", "disk image"]) { [weak self] in self?.perform(command) }
        }
    }

    fileprivate func perform(_ command: FinderToolsCommand) {
        guard active, enabled, task == nil else { return }
        working = true
        task = Task {
            defer { task = nil; working = false }
            do {
                switch command {
                case .newFile:
                    try await createFile()
                case .stage:
                    let files = try await Self.work {
                        try FinderToolsFile.selection().map(FinderToolsFile.init)
                    }
                    guard !Task.isCancelled else { return }
                    prepared = files
                    preparedCount = files.count
                    if files.isEmpty { showNotice("Select one or more files in Finder first.") }
                    else { showNotice("Prepared \(files.count) item\(files.count == 1 ? "" : "s") to move.",
                                      details: "Open the destination folder in Finder, then run “Move Prepared Files to Finder Folder.”") }
                case .move:
                    guard !prepared.isEmpty else { throw FinderToolsIssue("Prepare a Finder selection first.") }
                    let directory = try await Self.work { try FinderToolsFile.destination() }
                    guard !Task.isCancelled else { return }
                    let files = prepared
                    let names = files.prefix(8).map { $0.url.lastPathComponent }.joined(separator: "\n")
                    let remainder = files.count > 8 ? "\n…and \(files.count - 8) more" : ""
                    guard confirm("Move \(files.count) item\(files.count == 1 ? "" : "s")?", to: directory.url,
                                  details: names + remainder, button: "Move Files") else { return }
                    let result = try await Self.work { try FinderToolsFile.move(files, into: directory) }
                    guard !Task.isCancelled else { return }
                    prepared = Array(files.dropFirst(result.moved))
                    preparedCount = prepared.count
                    showNotice("Moved \(result.moved) of \(files.count) items.",
                               details: result.issue ?? directory.url.path)
                case .rename:
                    let file = try await Self.work {
                        let urls = try FinderToolsFile.selection()
                        guard urls.count == 1, let url = urls.first else { throw FinderToolsIssue("Select one item in Finder to rename.") }
                        return try FinderToolsFile(url: url)
                    }
                    guard !Task.isCancelled else { return }
                    let name = NSTextField(string: file.url.lastPathComponent)
                    name.frame.size.width = 280
                    name.setAccessibilityLabel("New filename")
                    let parent = file.url.deletingLastPathComponent()
                    guard confirm("Rename “\(file.url.lastPathComponent)”?", to: parent, details: "",
                                  button: "Rename", accessory: name) else { return }
                    let newName = name.stringValue
                    guard newName != file.url.lastPathComponent else { return }
                    try FinderToolsFile.validateName(newName)
                    let destination = parent.appendingPathComponent(newName)
                    try await Self.work { try file.move(to: destination) }
                case .pasteImage:
                    guard let image = NSPasteboard.general.data(forType: .png) ?? NSPasteboard.general.data(forType: .tiff) else {
                        throw FinderToolsIssue("Copy an image to the clipboard first.")
                    }
                    let directory = try await Self.work { try FinderToolsFile.destination() }
                    guard !Task.isCancelled else { return }
                    let name = NSTextField(string: "Clipboard Image.png")
                    name.frame.size.width = 280
                    name.setAccessibilityLabel("PNG filename")
                    guard confirm("Save a PNG from the clipboard?", to: directory.url, details: "",
                                  button: "Save PNG", accessory: name) else { return }
                    var filename = name.stringValue
                    try FinderToolsFile.validateName(filename)
                    if (filename as NSString).pathExtension.lowercased() != "png" { filename += ".png" }
                    let destination = directory.url.appendingPathComponent(filename)
                    try await Self.work {
                        try directory.validateIdentity()
                        try FinderToolsFile.savePNG(image, to: destination)
                    }
                case .install:
                    try await install()
                }
            } catch {
                if !Task.isCancelled { showNotice("Finder Tools", details: error.localizedDescription) }
            }
        }
    }

    private func createFile() async throws {
        let directory = try await Self.work { try FinderToolsFile.destination() }
        guard !Task.isCancelled else { return }
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 62))
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 35, width: 290, height: 28))
        picker.addItems(withTitles: FinderToolsTemplate.allCases.map(\.rawValue))
        picker.setAccessibilityLabel("File template")
        let name = NSTextField(string: "Untitled")
        name.frame = NSRect(x: 0, y: 2, width: 290, height: 24)
        name.setAccessibilityLabel("Filename")
        fields.addSubview(picker)
        fields.addSubview(name)
        guard confirm("Create a new file?", to: directory.url, details: "Enter the exact filename. An extension is optional.",
                      button: "Create File", accessory: fields),
              FinderToolsTemplate.allCases.indices.contains(picker.indexOfSelectedItem) else { return }
        let filename = name.stringValue
        let text = FinderToolsTemplate.allCases[picker.indexOfSelectedItem].contents
        try FinderToolsFile.validateName(filename)
        try await Self.work {
            try directory.validateIdentity()
            let file = directory.url.appendingPathComponent(filename, isDirectory: false)
            try FinderToolsFile.requireMissing(file)
            try Data(text.utf8).write(to: file, options: .withoutOverwriting)
        }
        if !Task.isCancelled { showNotice("Created “\(filename)”.", details: directory.url.path) }
    }

    private func install() async throws {
        let apps = try await Self.work { try FinderToolsDiskImage.apps() }
        guard !Task.isCancelled else { return }
        guard !apps.isEmpty else { throw FinderToolsIssue("No apps were found at the top level of mounted disk images.") }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 290, height: 28))
        picker.setAccessibilityLabel("Application to install")
        picker.addItems(withTitles: apps.enumerated().map {
            "\($0.offset + 1). \($0.element.app.lastPathComponent) — \($0.element.mount.lastPathComponent)"
        })
        guard alert("Choose an app to install", details: "Only apps on currently mounted disk images are listed.",
                    button: "Review Install", accessory: picker),
              apps.indices.contains(picker.indexOfSelectedItem) else { return }
        let app = apps[picker.indexOfSelectedItem]
        let destination = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let eject = NSButton(checkboxWithTitle: "Eject the disk image after installing", target: nil, action: nil)
        eject.sizeToFit()
        guard confirm("Install “\(app.app.lastPathComponent)”?", to: destination, details: "From: \(app.image.path)",
                      button: "Install App", accessory: eject) else { return }
        let shouldEject = eject.state == .on
        let outcome = try await Self.work { try app.install(in: destination, eject: shouldEject) }
        if !Task.isCancelled { showNotice("App copied to Applications.", details: outcome) }
    }

    private func confirm(_ title: String, to directory: URL, details: String, button: String, accessory: NSView? = nil) -> Bool {
        let destination = "Destination: \(directory.path)"
        return alert(title, details: details.isEmpty ? destination : "\(destination)\n\n\(details)", button: button, accessory: accessory)
    }

    private func alert(_ title: String, details: String, button: String?, accessory: NSView? = nil) -> Bool {
        guard active, enabled, !Task.isCancelled else { return false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.accessoryView = accessory
        if let button {
            alert.addButton(withTitle: button).keyEquivalent = ""
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        } else {
            alert.addButton(withTitle: "OK")
        }
        NSApp.activate(ignoringOtherApps: true)
        dialog = alert
        let response = alert.runModal()
        dialog = nil
        return response == .alertFirstButtonReturn && active && enabled && !Task.isCancelled
    }

    private func showNotice(_ title: String, details: String = "") {
        _ = alert(title, details: details, button: nil)
    }

    private nonisolated static func work<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}

struct FinderToolsSettings: View {
    @ObservedObject var tools: FinderTools

    var body: some View {
        Section("Finder") {
            Toggle("Enable Finder file tools", isOn: $tools.enabled)
            if tools.enabled {
                Text("Choose shortcuts or run these commands from the Command Bar. Finder automation access is requested on first use.")
                    .foregroundStyle(.secondary)
                Button("Open Automation Settings") { Permissions.request(.automation) }
                ForEach(FinderToolsCommand.allCases) { command in
                    HStack {
                        Button { tools.perform(command) } label: { Label(command.title, systemImage: command.symbol) }
                            .disabled(tools.working)
                        Spacer()
                        ShortcutRecorder(key: command.key, defaultShortcut: nil) { _ in tools.reloadShortcuts() }
                    }
                    if tools.shortcutConflicts.contains(command) {
                        Text("Shortcut unavailable. Choose another combination.").foregroundStyle(.orange)
                    }
                }
                if tools.preparedCount > 0 {
                    Text("\(tools.preparedCount) prepared for moving").foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct FinderToolsIssue: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct FinderToolsFile: Equatable, Sendable {
    let url: URL
    let device: Int32
    let inode: UInt64
    let created: timespec

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.device == rhs.device && lhs.inode == rhs.inode &&
            lhs.created.tv_sec == rhs.created.tv_sec && lhs.created.tv_nsec == rhs.created.tv_nsec
    }

    init(url: URL) throws {
        self.url = url.standardizedFileURL
        var metadata = stat()
        guard lstat(self.url.path, &metadata) == 0 else {
            throw FinderToolsIssue("Could not read “\(url.lastPathComponent)”.")
        }
        device = metadata.st_dev
        inode = metadata.st_ino
        created = metadata.st_birthtimespec
    }

    static func selection() throws -> [URL] {
        try finderURLs("""
        tell application id "com.apple.finder"
            set paths to {}
            repeat with selectedItem in (get selection)
                set end of paths to URL of selectedItem
            end repeat
            set AppleScript's text item delimiters to linefeed
            return paths as text
        end tell
        """)
    }

    static func destination() throws -> Self {
        guard let folder = try finderURLs("""
        tell application id "com.apple.finder"
            if (count of Finder windows) is 0 then return URL of desktop
            return URL of (target of front Finder window)
        end tell
        """).first else {
            throw FinderToolsIssue("Open a real destination folder in Finder and try again.")
        }
        let directory = folder.resolvingSymlinksInPath()
        guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw FinderToolsIssue("Open a real destination folder in Finder and try again.")
        }
        return try Self(url: directory)
    }

    private static func finderURLs(_ script: String) throws -> [URL] {
        let result = Shell.run("/usr/bin/osascript", ["-e", script])
        guard result.status == 0 else {
            throw FinderToolsIssue("Could not read Finder. Allow Better Notch to control Finder in System Settings → Privacy & Security → Automation.")
        }
        return result.out.split(whereSeparator: \.isNewline).compactMap {
            guard let url = URL(string: String($0)), url.isFileURL, url.path.hasPrefix("/") else { return nil }
            return url.standardizedFileURL
        }
    }

    static func validateName(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != ".", name != "..", !name.contains("/"), !name.contains(":"), !name.utf8.contains(0) else {
            throw FinderToolsIssue("Enter a valid filename.")
        }
    }

    func validateIdentity() throws {
        let current = try Self(url: url)
        guard current == self else {
            throw FinderToolsIssue("“\(url.lastPathComponent)” changed after it was selected.")
        }
    }

    private func validateMove(to destination: URL) throws {
        try validateIdentity()
        try Self.requireMissing(destination)
        let realParent = destination.deletingLastPathComponent().resolvingSymlinksInPath().path
        let realSource = url.resolvingSymlinksInPath().path
        guard realParent != realSource, !realParent.hasPrefix(realSource + "/") else {
            throw FinderToolsIssue("A folder cannot be moved into itself.")
        }
    }

    static func requireMissing(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == -1, errno == ENOENT else {
            throw FinderToolsIssue("“\(url.lastPathComponent)” already exists or its destination is inaccessible.")
        }
    }

    func move(to destination: URL) throws {
        try Task.checkCancellation()
        try validateMove(to: destination)
        // A same-volume rename must fail atomically if another process creates the destination.
        if renameatx_np(AT_FDCWD, url.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == EXDEV else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        let manager = FileManager.default
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(destination.lastPathComponent)
        try manager.copyItem(at: url, to: copy)
        try Task.checkCancellation()
        try validateIdentity()
        try Self.requireMissing(destination)
        guard renameatx_np(AT_FDCWD, copy.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        do {
            try validateIdentity()
            try manager.removeItem(at: url)
        } catch {
            throw FinderToolsIssue("A copy was saved at \(destination.path), but the original was not removed: \(error.localizedDescription)")
        }
    }

    static func move(_ files: [Self], into directory: Self) throws -> (moved: Int, issue: String?) {
        try directory.validateIdentity()
        let destinations = files.map { directory.url.appendingPathComponent($0.url.lastPathComponent) }
        guard Set(destinations.map { $0.path.precomposedStringWithCanonicalMapping.lowercased() }).count == files.count else {
            throw FinderToolsIssue("The selection contains items with matching names.")
        }
        let sourcePaths = Set(files.map { $0.url.path })
        for file in files {
            var ancestor = file.url.deletingLastPathComponent()
            while ancestor.path != "/" {
                guard !sourcePaths.contains(ancestor.path) else {
                    throw FinderToolsIssue("Select a folder or the items inside it before preparing a move.")
                }
                ancestor.deleteLastPathComponent()
            }
        }
        for (file, target) in zip(files, destinations) { try file.validateMove(to: target) }
        for (index, pair) in zip(files, destinations).enumerated() {
            do {
                try directory.validateIdentity()
                try pair.0.move(to: pair.1)
            }
            catch { return (index, error.localizedDescription) }
        }
        return (files.count, nil)
    }

    static func savePNG(_ bytes: Data, to url: URL) throws {
        try requireMissing(url)
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, height <= 50_000_000 / width,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw FinderToolsIssue("The clipboard image could not be decoded or exceeds 50 megapixels.")
        }
        let png = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw FinderToolsIssue("Could not create a PNG.")
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw FinderToolsIssue("Could not encode the PNG.") }
        try Task.checkCancellation()
        try (png as Data).write(to: url, options: .withoutOverwriting)
    }
}

private struct FinderToolsDiskImage: Equatable, Sendable {
    let image: URL
    let mount: URL
    let app: URL
    let identity: FinderToolsFile

    static func apps() throws -> [Self] {
        let result = Shell.run("/usr/bin/hdiutil", ["info", "-plist"])
        guard result.status == 0,
              let list = try? PropertyListSerialization.propertyList(from: Data(result.out.utf8), format: nil) as? [String: Any],
              let images = list["images"] as? [[String: Any]] else {
            throw FinderToolsIssue("Could not read the mounted disk images.")
        }
        return images.flatMap { image -> [Self] in
            guard let path = image["image-path"] as? String, path.hasPrefix("/"),
                  let entities = image["system-entities"] as? [[String: Any]] else { return [] }
            let imageURL = URL(fileURLWithPath: path).standardizedFileURL
            guard ["dmg", "sparseimage", "sparsebundle"].contains(imageURL.pathExtension.lowercased()) else { return [] }
            return entities.flatMap { entity -> [Self] in
                guard let mount = entity["mount-point"] as? String, mount.hasPrefix("/Volumes/") else { return [] }
                let volume = URL(fileURLWithPath: mount, isDirectory: true).standardizedFileURL
                guard volume.deletingLastPathComponent().path == "/Volumes",
                      let children = try? FileManager.default.contentsOfDirectory(
                          at: volume, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
                      ) else { return [] }
                return children.compactMap { app in
                    guard app.pathExtension.lowercased() == "app",
                          let values = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                           values.isDirectory == true, values.isSymbolicLink == false,
                           let identity = try? FinderToolsFile(url: app) else { return nil }
                    return Self(image: imageURL, mount: volume, app: app, identity: identity)
                }
            }
        }.sorted { $0.app.path.localizedStandardCompare($1.app.path) == .orderedAscending }
    }

    func install(in directory: URL, eject: Bool) throws -> String {
        guard try Self.apps().contains(self) else { throw FinderToolsIssue("The selected application changed or is no longer mounted.") }
        try Task.checkCancellation()
        let destination = directory.appendingPathComponent(app.lastPathComponent)
        try FinderToolsFile.requireMissing(destination)
        // Finder performs its usual copy, including macOS quarantine handling for downloaded images.
        let command = """
        on run argv
            set sourceApp to POSIX file (item 1 of argv) as alias
            set destinationFolder to POSIX file (item 2 of argv) as alias
            tell application id "com.apple.finder"
                duplicate sourceApp to destinationFolder without replacing
            end tell
        end run
        """
        let result = Shell.run("/usr/bin/osascript", ["-e", command, app.path, directory.path])
        guard result.status == 0, FileManager.default.fileExists(atPath: destination.path) else {
            throw FinderToolsIssue("Finder could not copy the app. Check Applications access and Finder automation permissions.")
        }
        if eject, Task.isCancelled || (try? Self.apps().contains(self)) != true ||
            Shell.run("/usr/bin/hdiutil", ["detach", mount.path]).status != 0 {
            return "\(destination.path)\n\nThe disk image could not be ejected."
        }
        return destination.path
    }
}
