import AppKit
import SwiftUI
import Security

@MainActor
final class TranslateModule: NotchModule, ObservableObject {
    let id = "translate", title = "Translate", symbol = "character.bubble.fill", category = ModuleCategory.dev
    let summary = "Translate text with OpenAI or a local Ollama model."
    let hasNotchTab = true
    @Published var source = ""
    @Published private(set) var result = ""
    @Published private(set) var loading = false
    @AppStorage(prefKey("translate", "provider")) private var provider = "OpenAI"
    @AppStorage(prefKey("translate", "model")) private var model = "gpt-4o-mini"
    @AppStorage(prefKey("translate", "target")) var target = "English"
    @AppStorage(prefKey("translate", "language")) var language = "Auto-detect"
    @AppStorage(prefKey("translate", "apiKey")) private var apiKey = ""
    func notchView() -> AnyView { AnyView(TranslatePane(module: self).notchStyle()) }
    func widgetView() -> AnyView? { AnyView(VStack(alignment: .leading) { Text("Translate").font(.caption); Text("Translate selected text or paste below.").font(.system(size: 11)).foregroundStyle(Theme.secondary); Button("Open translator") { Notch.open(tab: self.id) }.controlSize(.small) }.notchStyle()) }
    func settingsView() -> AnyView? { AnyView(Form { Picker("Provider", selection: $provider) { Text("OpenAI").tag("OpenAI"); Text("Ollama").tag("Ollama") }; TextField("Model", text: $model); if provider == "OpenAI" { SecureField("OpenAI API key", text: $apiKey) }; TextField("Target language", text: $target) }.formStyle(.grouped)) }
    func quickActions() -> [QuickAction] { [QuickAction(id:"translate.clipboard",title:"Translate clipboard",symbol:"doc.on.clipboard",keywords:["translate"],perform:{ [weak self] in self?.source = NSPasteboard.general.string(forType:.string) ?? ""; Notch.open(tab:"translate") })] }
    func translate() { guard !source.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }; loading = true; let text = source, target = target, language = language, provider = provider, model = model, key = apiKey
        let work = Task.detached { () -> String in
            let url = URL(string: provider == "OpenAI" ? "https://api.openai.com/v1/chat/completions" : "http://localhost:11434/api/chat")!
            var req = URLRequest(url:url); req.httpMethod="POST"; req.timeoutInterval=90; req.setValue("application/json",forHTTPHeaderField:"Content-Type")
            if provider == "OpenAI" { req.setValue("Bearer \(key)",forHTTPHeaderField:"Authorization"); req.httpBody = try? JSONSerialization.data(withJSONObject:["model":model,"messages":[["role":"system","content":"Translate from \(language) to \(target). Return only the translation."],["role":"user","content":text]]]) }
            else { req.httpBody = try? JSONSerialization.data(withJSONObject:["model":model,"stream":false,"messages":[["role":"system","content":"Translate from \(language) to \(target). Return only the translation."],["role":"user","content":text]]]) }
            do { let (data,_) = try await URLSession.shared.data(for:req); let json = try JSONSerialization.jsonObject(with:data) as? [String:Any] ?? [:]; if provider == "OpenAI" { return (((json["choices"] as? [[String:Any]])?.first?["message"] as? [String:Any])?["content"] as? String) ?? "Translation failed." }; return ((json["message"] as? [String:Any])?["content"] as? String) ?? "Translation failed." } catch { return "Request failed: \(error.localizedDescription)" }
        }; Task { @MainActor [weak self] in self?.result = await work.value; self?.loading = false }
    }
}
private struct TranslatePane: View {
    @ObservedObject var module: TranslateModule
    var body: some View { VStack(spacing:8) { HStack { Picker("Source",selection:$module.language) { Text("Auto-detect").tag("Auto-detect"); ForEach(["English","Spanish","French","German","Japanese","Chinese","Swedish"],id:\.self) { Text($0).tag($0) } }.labelsHidden(); Button { let x=module.language; module.language=module.target; module.target=x } label:{Image(systemName:"arrow.left.arrow.right")}; Picker("Target",selection:$module.target) { ForEach(["English","Spanish","French","German","Japanese","Chinese","Swedish"],id:\.self) { Text($0).tag($0) } }.labelsHidden() }; HStack(alignment:.top) { TextEditor(text:$module.source).frame(height:70).onTapGesture { NSApp.activate(ignoringOtherApps:true) }; TextEditor(text:Binding(get:{module.result},set:{_ in})).frame(height:70).onTapGesture { NSApp.activate(ignoringOtherApps:true) } }; HStack { Button(module.loading ? "Translating…" : "Translate  ⌘↩") { module.translate() }.disabled(module.loading); Spacer(); Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(module.result,forType:.string) }.disabled(module.result.isEmpty) } }.padding(12).background(Color.black).onAppear { NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in if event.keyCode == 36 && event.modifierFlags.contains(.command) { module.translate(); return nil }; return event } } }
}

