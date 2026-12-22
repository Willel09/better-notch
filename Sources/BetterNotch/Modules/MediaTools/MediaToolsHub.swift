import AppKit
import AVFoundation
import ImageIO
import SwiftUI

enum MediaToolsTab: String, CaseIterable, Identifiable {
    case library = "Library", images = "Images", video = "Video"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .library: "photo.on.rectangle.angled"
        case .images: "wand.and.stars"
        case .video: "film"
        }
    }
}

/// Tabs shared with the window so other code can switch them.
@MainActor
final class MediaToolsState: ObservableObject {
    static let shared = MediaToolsState()
    @Published var tab = MediaToolsTab.library
}

/// One standalone window with the capture library, batch image tools and video tools.
@MainActor
enum MediaToolsHub {
    private static var window: NSWindow?
    private static let windowDelegate = MediaToolsWindowDelegate()

    static func open(tab: MediaToolsTab = .library, images: [URL] = [], video: URL? = nil) {
        MediaToolsState.shared.tab = tab
        if !images.isEmpty { MediaImageModel.shared.add(images) }
        if let video { MediaVideoModel.shared.load(video) }
        if let w = window {
            Notch.collapse(); NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil); return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "Capture & Media Tools"
        w.delegate = windowDelegate
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 820, height: 520)
        w.contentView = NSHostingView(rootView: MediaToolsRoot())
        w.setFrameAutosaveName("BetterNotchMediaTools")
        if !w.setFrameUsingName("BetterNotchMediaTools") { w.center() }
        window = w
        Notch.collapse()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Cancels batch/video work and releases the shared player.
    static func shutdownWork() {
        MediaImageModel.shared.shutdown()
        MediaVideoModel.shared.shutdown()
    }

    static func close() {
        if let w = window { w.close() } else { shutdownWork() }
    }

    private final class MediaToolsWindowDelegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            MediaToolsHub.window = nil
            MediaToolsHub.shutdownWork()
        }
    }
}

private struct MediaToolsRoot: View {
    @ObservedObject var state = MediaToolsState.shared

    var body: some View {
        VStack(spacing: 0) {
            Picker("Media tools", selection: $state.tab) {
                ForEach(MediaToolsTab.allCases) { Label($0.rawValue, systemImage: $0.symbol).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().padding(10).frame(maxWidth: 420)
            Divider()
            switch state.tab {
            case .library: MediaLibraryView()
            case .images: MediaImageToolsView()
            case .video: MediaVideoToolsView()
            }
        }
    }
}

// MARK: - Library

private struct MediaLibraryView: View {
    @State private var items: [URL] = []
    @State private var selection: URL?
    @State private var refresh = 0
    @State private var loading = true
    @State private var pendingTrash: URL?
    @State private var error: String?
    @State private var action: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                if loading {
                    ProgressView("Loading captures…").controlSize(.small).padding(20)
                } else if items.isEmpty {
                    ContentUnavailableView("No captures yet", systemImage: "photo.on.rectangle",
                                           description: Text("Screenshots saved to disk and screen recordings appear here."))
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                    ForEach(items, id: \.self) { u in
                        Button { selection = u } label: {
                            MediaThumbnail(url: u)
                                .frame(height: 100)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selection == u ? Theme.accent : .clear, lineWidth: 2))
                                .overlay(alignment: .bottomLeading) {
                                    if CaptureStore.isVideo(u) { Image(systemName: "play.fill").foregroundStyle(.white).padding(4).background(.black.opacity(0.6), in: Circle()).padding(4) }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(u.lastPathComponent)
                        .accessibilityAddTraits(selection == u ? .isSelected : [])
                        .notchHelp(u.lastPathComponent)
                        .contextMenu { actions(for: u) }
                    }
                }
                .padding(12)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let u = selection {
                    Text(u.lastPathComponent).font(.headline).lineLimit(2).notchHelp(u.lastPathComponent)
                    Text(CaptureStore.isVideo(u) ? "Recording" : "Screenshot").foregroundStyle(.secondary).font(.caption)
                    actions(for: u)
                } else {
                    Text("Select a capture").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") { refresh += 1 }.disabled(loading)
                Menu("Open Folder") {
                    Button("Screenshots") { open(CaptureStore.screenshotFolder) }
                    if CaptureStore.recordingFolder != CaptureStore.screenshotFolder {
                        Button("Recordings") { open(CaptureStore.recordingFolder) }
                    }
                }
            }
            .padding(12).frame(width: 200, alignment: .topLeading)
            .buttonStyle(.bordered).controlSize(.small)
        }
        .task(id: refresh) {
            loading = true
            let recent = await Task.detached(priority: .utility) { CaptureStore.recent(limit: 60) }.value
            guard !Task.isCancelled else { return }
            items = recent
            if let selection, !items.contains(selection) { self.selection = nil }
            loading = false
        }
        .onDisappear { action?.cancel() }
        .confirmationDialog("Move capture to Trash?", isPresented: Binding(
            get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }
        ), presenting: pendingTrash) { url in
            Button("Move to Trash", role: .destructive) { trash(url) }
        } message: { url in
            Text(url.lastPathComponent)
        }
        .alert("Media Tools", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    @ViewBuilder private func actions(for u: URL) -> some View {
        if CaptureStore.isVideo(u) {
            Button("Trim / Compress / GIF…") { MediaToolsHub.open(tab: .video, video: u) }
            Button("Play") { open(u) }
        } else {
            Button("Annotate…") { CaptureEditorWindow.open(url: u) }
            Button("Pin to Screen") { readImage(u) { CapturePinManager.pin(image: $0, source: u) } }
            Button("Copy Image") { readImage(u) { CaptureStore.copyImageToPasteboard($0) } }
            Button("Add to Batch Tools") { MediaToolsHub.open(tab: .images, images: [u]) }
        }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        Button("Move to Trash…", role: .destructive) { pendingTrash = u }
    }

    private func open(_ url: URL) {
        if !NSWorkspace.shared.open(url) { error = "Could not open \(url.lastPathComponent). It may have been moved or may not exist yet." }
    }

    private func readImage(_ url: URL, use: @escaping (NSImage) -> Bool) {
        action?.cancel()
        action = Task {
            let image = await Task.detached { NSImage(contentsOf: url) }.value
            guard !Task.isCancelled else { return }
            if let image, use(image) { return }
            error = "Could not use the image \(url.lastPathComponent)."
        }
    }

    private func trash(_ url: URL) {
        Task {
            do {
                try await Task.detached {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }.value
                refresh += 1
            } catch {
                self.error = "Could not move \(url.lastPathComponent) to Trash: \(error.localizedDescription)"
            }
        }
    }
}

private struct MediaThumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06))
            if let image { Image(nsImage: image).resizable().scaledToFill() }
            else { Image(systemName: CaptureStore.isVideo(url) ? "film" : "photo").foregroundStyle(.secondary) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            image = nil
            let thumbnail = await MediaThumbnail.load(url)
            if !Task.isCancelled { image = thumbnail }
        }
    }

    static func load(_ url: URL) async -> NSImage? {
        await Task.detached(priority: .utility) { () -> NSImage? in
            if CaptureStore.isVideo(url) {
                let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 320, height: 320)
                guard let cg = try? await gen.image(at: .zero).image else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 320] as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
    }
}
