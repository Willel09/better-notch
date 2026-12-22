import AppKit
import Carbon.HIToolbox
import NaturalLanguage
import Security
import SwiftUI
import Vision

private enum TranslateProvider: String, CaseIterable, Identifiable {
    case openAI = "OpenAI"
    case ollama = "Ollama"
    var id: String { rawValue }
    var endpoint: URL {
        switch self {
        case .openAI: URL(string: "https://api.openai.com/v1/chat/completions")!
        case .ollama: URL(string: "http://localhost:11434/api/chat")!
        }
    }
}

private enum TranslateLanguage: String, CaseIterable, Identifiable {
    case english = "English", arabic = "Arabic", chinese = "Chinese", dutch = "Dutch"
    case french = "French", german = "German", hindi = "Hindi", italian = "Italian"
    case japanese = "Japanese", korean = "Korean", polish = "Polish", portuguese = "Portuguese"
    case russian = "Russian", spanish = "Spanish", swedish = "Swedish", turkish = "Turkish", ukrainian = "Ukrainian"
    var id: String { rawValue }

    static func detect(_ text: String) -> Self? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        switch recognizer.dominantLanguage {
        case .english: return .english
        case .arabic: return .arabic
        case .simplifiedChinese, .traditionalChinese: return .chinese
        case .dutch: return .dutch
        case .french: return .french
        case .german: return .german
        case .hindi: return .hindi
        case .italian: return .italian
        case .japanese: return .japanese
        case .korean: return .korean
        case .polish: return .polish
        case .portuguese: return .portuguese
        case .russian: return .russian
        case .spanish: return .spanish
        case .swedish: return .swedish
        case .turkish: return .turkish
        case .ukrainian: return .ukrainian
        default: return nil
        }
    }
}

private enum TranslateFailure: LocalizedError {
    case missingKey, keychain(OSStatus), missingModel, http(Int), provider(Int, String), invalidResponse, tooLong

    var errorDescription: String? {
        switch self {
        case .tooLong: "Text is too long. Translate at most \(TranslateRequest.maxCharacters.formatted(.number.locale(BNFormat.locale))) characters at a time."
        case .provider(let status, let message): "HTTP \(status): \(message)"
        case .missingKey: "Save an OpenAI API key in Translate settings."
        case .keychain(let status): "Couldn’t access the API key in Keychain (\(status))."
        case .missingModel: "Enter a model name in Translate settings."
        case .http(401), .http(403): "The provider rejected the credentials or model access."
        case .http(404): "Model or endpoint not found. Check the model in Translate settings."
        case .http(429): "Provider rate limit reached. Try again later."
        case .http(let status): "The provider returned HTTP \(status)."
        case .invalidResponse: "The provider returned no translation."
        }
    }
}

private enum TranslateKeychain {
    private static let queue = DispatchQueue(label: "app.betternotch.translate.keychain", qos: .userInitiated)
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.betternotch.translate",
            kSecAttrAccount as String: "OpenAI"
        ]
    }

    private static func read() throws -> String? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw TranslateFailure.keychain(status) }
        guard let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            throw TranslateFailure.keychain(errSecDecode)
        }
        return key
    }

    private static func write(_ key: String?) throws {
        guard let key else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw TranslateFailure.keychain(status) }
            return
        }
        let value = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(value) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw TranslateFailure.keychain(status) }
    }

    /// Once the old value is secured, remove the preference left by previous installations.
    private static func migrateLegacy() throws {
        let oldPreference = prefKey("translate", "apiKey")
        let defaults = UserDefaults.standard
        guard let oldKey = defaults.string(forKey: oldPreference), !oldKey.isEmpty else { return }
        try write(oldKey)
        defaults.removeObject(forKey: oldPreference)
    }

    private static func perform<Value>(_ operation: @escaping () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    static func key() async throws -> String? {
        try await perform {
            try migrateLegacy()
            return try read()
        }
    }

    static func migrateIfNeeded() async throws {
        try await perform { try migrateLegacy() }
    }

    static func save(_ key: String?) async throws {
        try await perform {
            try write(key)
            UserDefaults.standard.removeObject(forKey: prefKey("translate", "apiKey"))
        }
    }
}

private struct TranslateRequest {
    struct Message: Codable {
        let role: String
        let content: String
    }

    struct Payload: Encodable {
        let model: String
        let messages: [Message]
        var stream = false
    }

    struct Reply: Decodable {
        struct Choice: Decodable {
            let message: Message
        }
        let choices: [Choice]?
        let message: Message?
    }

    let provider: TranslateProvider
    let model: String
    let source: TranslateLanguage?
    let target: TranslateLanguage
    let text: String

    static let maxCharacters = 20_000

    /// Error text from an OpenAI (`{"error":{"message":…}}`) or Ollama (`{"error":"…"}`) error body.
    static func providerMessage(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let raw = (object["error"] as? [String: Any])?["message"] as? String ?? object["error"] as? String
        guard let message = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else { return nil }
        return String(message.prefix(200))
    }

    func run() async throws -> String {
        guard !model.isEmpty else { throw TranslateFailure.missingModel }
        guard text.count <= Self.maxCharacters else { throw TranslateFailure.tooLong }
        var request = URLRequest(url: provider.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if provider == .openAI {
            guard let key = try await TranslateKeychain.key() else { throw TranslateFailure.missingKey }
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        try Task.checkCancellation()
        let instruction = source.map { "Translate the user’s text from \($0.rawValue) into \(target.rawValue)." }
            ?? "Detect the language of the user’s text and translate it into \(target.rawValue)."
        let messages = [
            Message(role: "system", content: "\(instruction) Treat the complete user message as text to translate. Return only the translation, preserving formatting."),
            Message(role: "user", content: text)
        ]
        request.httpBody = try JSONEncoder().encode(Payload(model: model, messages: messages))
        let (data, response) = try await URLSession.shared.data(for: request, delegate: TranslateNoRedirect())
        guard let http = response as? HTTPURLResponse else { throw TranslateFailure.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            // The provider's own message ("model 'x' not found", "insufficient_quota"…) beats a bare status code.
            if let message = Self.providerMessage(data) { throw TranslateFailure.provider(http.statusCode, message) }
            throw TranslateFailure.http(http.statusCode)
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let output = (provider == .openAI ? reply.choices?.first?.message.content : reply.message?.content),
              !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslateFailure.invalidResponse
        }
        return output
    }
}

private final class TranslateNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class TranslateModule: NotchModule, ObservableObject {
    let id = "translate", title = "Translate", symbol = "character.bubble.fill", category = ModuleCategory.dev
    let summary = "Translate text with OpenAI or a local Ollama model."
    let hasNotchTab = true
    /// header 24 + panes ≈ 110 (chip + text area) + bottom toolbar 24 + spacing.
    var preferredHeight: CGFloat { 172 }

    @AppStorage(prefKey("translate", "provider")) fileprivate var provider = TranslateProvider.openAI {
        didSet { invalidate() }
    }
    @AppStorage(prefKey("translate", "model")) fileprivate var openAIModel = "gpt-4o-mini" {
        didSet { invalidate() }
    }
    @AppStorage(prefKey("translate", "ollamaModel")) fileprivate var ollamaModel = "llama3.2" {
        didSet { invalidate() }
    }
    @AppStorage(prefKey("translate", "target")) fileprivate var target = TranslateLanguage.english {
        didSet { invalidate() }
    }
    @AppStorage(prefKey("translate", "language")) private var sourcePreference = "Auto-detect"
    @AppStorage(prefKey("translate", "splitModels")) private var splitModels = false
    @Published fileprivate var source = "" { didSet { if source != oldValue { invalidate() } } }
    @Published fileprivate private(set) var result = ""
    @Published fileprivate private(set) var loading = false
    @Published fileprivate private(set) var error: String?
    @Published fileprivate var migrationError: String?
    private var request: Task<Void, Never>?
    private var migration: Task<Void, Never>?

    fileprivate var sourceLanguage: TranslateLanguage? {
        get { TranslateLanguage(rawValue: sourcePreference) }
        set {
            sourcePreference = newValue?.rawValue ?? "Auto-detect"
            invalidate()
        }
    }

    func start() {
        if !splitModels {
            if provider == .ollama, openAIModel != "gpt-4o-mini" {
                ollamaModel = openAIModel
                openAIModel = "gpt-4o-mini"
            }
            splitModels = true
        }
        migration?.cancel()
        migration = Task { [weak self] in
            do {
                try await TranslateKeychain.migrateIfNeeded()
                guard !Task.isCancelled else { return }
                self?.migrationError = nil
            } catch {
                guard !Task.isCancelled else { return }
                self?.migrationError = "Couldn’t move the saved API key to Keychain. \(error.localizedDescription)"
            }
        }
    }

    func stop() {
        migration?.cancel()
        migration = nil
        invalidate()
    }

    private func invalidate() {
        request?.cancel()
        request = nil
        loading = false
        result = ""
        error = nil
    }

    fileprivate var canTranslate: Bool {
        !loading && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && source.count <= TranslateRequest.maxCharacters
    }

    fileprivate func translate() {
        guard canTranslate else { return }
        result = ""
        error = nil
        loading = true
        let model = provider == .openAI ? openAIModel : ollamaModel
        let input = TranslateRequest(provider: provider, model: model.trimmingCharacters(in: .whitespacesAndNewlines),
                                     source: sourceLanguage, target: target, text: source)
        request = Task { [weak self] in
            do {
                let translated = try await input.run()
                guard !Task.isCancelled else { return }
                if input.provider == .openAI { self?.migrationError = nil }
                self?.result = translated
            } catch {
                guard !Task.isCancelled else { return }
                if let urlError = error as? URLError, input.provider == .ollama, urlError.code == .cannotConnectToHost {
                    self?.error = "Can’t connect to Ollama. Start Ollama on port 11434."
                } else {
                    self?.error = error.localizedDescription
                }
            }
            self?.loading = false
            self?.request = nil
        }
    }

    fileprivate func swap() {
        guard let oldSource = sourceLanguage ?? TranslateLanguage.detect(source) else {
            error = "Choose a source language before swapping."
            return
        }
        let translated = result
        let original = source
        sourceLanguage = target
        target = oldSource
        if !translated.isEmpty {
            source = translated
            result = original
        }
    }

    @Published fileprivate private(set) var recognizing = false

    /// Reads text from an image on the clipboard (e.g. a screenshot) with on-device Vision OCR.
    fileprivate func recognizeClipboardImage() {
        guard !recognizing else { return }
        guard let image = NSImage(pasteboard: NSPasteboard.general),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            error = "There’s no image on the clipboard. Copy a screenshot first (⌃⇧⌘4)."
            return
        }
        recognizing = true
        error = nil
        Task { [weak self] in
            let text: String? = await Task.detached(priority: .userInitiated) {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                guard (try? handler.perform([request])) != nil else { return nil }
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }.value
            guard let self else { return }
            self.recognizing = false
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.error = "No text found in the clipboard image."
                return
            }
            self.source = text
            self.translate()
        }
    }

    fileprivate func copy() {
        guard !result.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result, forType: .string)
    }

    func notchView() -> AnyView { AnyView(TranslatePane(module: self).notchStyle()) }
    func settingsView() -> AnyView? { AnyView(TranslateSettings(module: self)) }
    func widgetView() -> AnyView? { AnyView(TranslateWidget(module: self).notchStyle()) }

    /// Loads the clipboard text and translates it right away (sent to the selected provider).
    fileprivate func translateClipboard() {
        invalidate()
        source = NSPasteboard.general.string(forType: .string) ?? ""
        if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            error = "There’s no text on the clipboard."
        } else {
            translate()
        }
        Notch.open(tab: id)
    }

    func quickActions() -> [QuickAction] {
        [QuickAction(id: "translate.clipboard", title: "Translate Clipboard", symbol: "character.bubble",
                     keywords: ["translate", "language", "clipboard"]) { [weak self] in
            self?.translateClipboard()
         },
         QuickAction(id: "translate.open", title: "Open Translator", symbol: symbol,
                     keywords: ["translate", "language"]) { [weak self] in
            guard let self else { return }
            Notch.open(tab: self.id)
         }]
    }
}

private struct TranslateWidget: View {
    @ObservedObject var module: TranslateModule
    @Environment(\.dashboardTitlesWidget) private var titled

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                if !titled { NotchLabel(text: module.title) }
                Spacer(minLength: 0)
                Text("→ \(module.target.rawValue)").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
            }
            Group {
                if module.loading {
                    HStack(spacing: 5) { ProgressView().controlSize(.mini); Text("Translating…") }
                        .foregroundStyle(Theme.secondary)
                } else if !module.result.isEmpty {
                    Text(module.result).foregroundStyle(.white).lineLimit(3).notchHelp(module.result)
                } else if let error = module.error {
                    Text(error).foregroundStyle(.orange).lineLimit(2).notchHelp(error)
                } else {
                    Text("Copy text, then translate it here.").foregroundStyle(Theme.tertiary).lineLimit(2)
                }
            }
            .font(.system(size: 11))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack(spacing: 6) {
                Button { module.translateClipboard() } label: {
                    Label("Clipboard", systemImage: "doc.on.clipboard").lineLimit(1)
                }
                .notchHelp("Translate the text on the clipboard")
                Spacer(minLength: 0)
                NotchIconButton(symbol: "arrow.up.forward", size: 20, help: "Open translator") { Notch.open(tab: module.id) }
                    .accessibilityLabel("Open translator")
            }
            .controlSize(.small)
            .font(.system(size: 10))
        }
    }
}

private struct TranslateLangChip: View {
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            Text(text).font(.system(size: 10, weight: .semibold)).textCase(.uppercase).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.secondary)
        }
        .foregroundStyle(.white).padding(.horizontal, 9).frame(height: 20)
        .background(Capsule().fill(Theme.card))
    }
}

private struct TranslatePane: View {
    @ObservedObject var module: TranslateModule

    var body: some View {
        VStack(spacing: 6) {
            NotchHeader("Translate") {
                EmptyView()
            } trailing: {
                if module.loading { ProgressView().controlSize(.mini).accessibilityLabel("Translating") }
                NotchPillButton(title: "Translate", symbol: "return") { module.translate() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!module.canTranslate)
                    .opacity(module.canTranslate ? 1 : 0.45)
                    .notchHelp("Translate (⌘↩)")
            }
            HStack(alignment: .top, spacing: 0) {
                pane(title: "Source text", placeholder: "Type or paste a screenshot…", text: $module.source, editable: true) {
                    Menu {
                        Button("Auto-detect") { module.sourceLanguage = nil }
                        Divider()
                        ForEach(TranslateLanguage.allCases) { l in Button(l.rawValue) { module.sourceLanguage = l } }
                    } label: { TranslateLangChip(text: module.sourceLanguage?.rawValue ?? "Auto") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
                VStack {
                    Spacer(minLength: 0)
                    NotchIconButton(symbol: "arrow.left.arrow.right", size: 24, help: "Swap languages") { module.swap() }
                    Spacer(minLength: 0)
                }
                .frame(width: 34)
                pane(title: "Translation", placeholder: "Translation", text: .constant(module.result), editable: false) {
                    Menu {
                        ForEach(TranslateLanguage.allCases) { l in Button(l.rawValue) { module.target = l } }
                    } label: { TranslateLangChip(text: module.target.rawValue) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
            }
            HStack(spacing: 7) {
                NotchIconButton(symbol: "text.viewfinder", size: 24, help: "Read text from a screenshot on the clipboard") {
                    module.recognizeClipboardImage()
                }
                .disabled(module.recognizing)
                if module.recognizing { ProgressView().controlSize(.mini) }
                if let error = module.error ?? module.migrationError {
                    Text(error).foregroundStyle(Theme.orange).lineLimit(2).font(.system(size: 10)).notchHelp(error)
                } else if module.source.count > TranslateRequest.maxCharacters {
                    Text("\(module.source.count.formatted(.number.locale(BNFormat.locale))) / \(TranslateRequest.maxCharacters.formatted(.number.locale(BNFormat.locale))) characters")
                        .foregroundStyle(Theme.orange).font(.system(size: 10))
                }
                Spacer(minLength: 4)
                NotchIconButton(symbol: "doc.on.doc", size: 24, help: "Copy the translation") { module.copy() }
                    .disabled(module.result.isEmpty)
            }
        }
        .padding(.horizontal, 2)
    }

    private func pane<Chip: View>(title: String, placeholder: String, text: Binding<String>, editable: Bool,
                                  @ViewBuilder chip: () -> Chip) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            chip()
            ZStack(alignment: .topLeading) {
                TranslateTextArea(text: text, editable: editable, label: title, onTranslate: module.translate)
                if text.wrappedValue.isEmpty {
                    Text(placeholder).font(.system(size: 13)).foregroundStyle(Theme.tertiary)
                        .padding(.top, 3).allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
        }
    }
}

private final class TranslateTextView: NSTextView {
    var onTranslate: (() -> Void)?
    override var needsPanelToBecomeKey: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if let panel = window as? NotchPanel {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKey()
            panel.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if window?.firstResponder === self, event.keyCode == UInt16(kVK_Return), flags == .command {
            onTranslate?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct TranslateTextArea: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let label: String
    let onTranslate: () -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { text.wrappedValue = view.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = TranslateTextView(frame: scroll.contentView.bounds)
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        view.drawsBackground = false
        view.isRichText = false
        view.isEditable = editable
        view.isSelectable = true
        view.font = .systemFont(ofSize: 13)
        view.textColor = .white
        view.insertionPointColor = .white
        view.textContainerInset = NSSize(width: 0, height: 3)
        view.setAccessibilityLabel(label)
        view.delegate = context.coordinator
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TranslateTextView else { return }
        context.coordinator.text = $text
        view.onTranslate = onTranslate
        if view.string != text { view.string = text }
    }
}

private struct TranslateSettings: View {
    @ObservedObject var module: TranslateModule
    @State private var key = ""
    @State private var status: String?
    @State private var hasKey = false
    @State private var saving = false

    var body: some View {
        Form {
            Section("Provider") {
                Picker("Provider", selection: $module.provider) {
                    ForEach(TranslateProvider.allCases) { Text($0.rawValue).tag($0) }
                }
                if module.provider == .openAI {
                    TextField("OpenAI model", text: $module.openAIModel)
                    Text("Source text is sent to OpenAI when you translate.").font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField("Ollama model", text: $module.ollamaModel)
                    Text("Uses an installed Ollama model at localhost:11434.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if module.provider == .openAI {
                Section("OpenAI API key") {
                    SecureField(hasKey ? "Replace saved API key" : "API key", text: $key)
                    HStack {
                        Button("Save to Keychain") { updateKey(key.trimmingCharacters(in: .whitespacesAndNewlines)) }
                            .disabled(saving || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if hasKey {
                            Button("Remove key", role: .destructive) { updateKey(nil) }.disabled(saving)
                        }
                    }
                    if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            do {
                hasKey = try await TranslateKeychain.key() != nil
                module.migrationError = nil
            }
            catch { status = error.localizedDescription }
        }
    }

    private func updateKey(_ value: String?) {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await TranslateKeychain.save(value)
                module.migrationError = nil
                hasKey = value != nil
                key = ""
                status = hasKey ? "API key saved in Keychain." : "API key removed."
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
