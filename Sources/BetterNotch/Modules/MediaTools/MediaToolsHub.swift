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
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 820, height: 520)
        w.contentView = NSHostingView(rootView: MediaToolsRoot())
        w.setFrameAutosaveName("BetterNotchMediaTools")
        if !w.setFrameUsingName("BetterNotchMediaTools") { w.center() }
        window = w
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil; shutdownWork() }
        }
        Notch.collapse()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Cancels batch/video work and releases the shared player.
    static func shutdownWork() {
        MediaImageModel.shared.cancel()
        MediaVideoModel.shared.shutdown()
    }

    static func close() {
        if let w = window { w.close() } else { shutdownWork() }
    }
}

private struct MediaToolsRoot: View {
    @ObservedObject var state = MediaToolsState.shared

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $state.tab) {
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
    @State private var items: [URL] = CaptureStore.recent(limit: 60)
    @State private var selection: URL?

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                if items.isEmpty {
                    Text("No captures yet in \(CaptureStore.screenshotFolder.path)").foregroundStyle(.secondary).padding(40)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                    ForEach(items, id: \.self) { u in
                        MediaThumbnail(url: u)
                            .frame(height: 100)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selection == u ? Theme.accent : .clear, lineWidth: 2))
                            .overlay(alignment: .bottomLeading) {
                                if CaptureStore.isVideo(u) { Image(systemName: "play.fill").padding(4).background(.black.opacity(0.6), in: Circle()).padding(4) }
                            }
                            .onTapGesture { selection = u }
                            .contextMenu { actions(for: u) }
                    }
                }
                .padding(12)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let u = selection {
                    Text(u.lastPathComponent).font(.headline).lineLimit(2)
                    Text(CaptureStore.isVideo(u) ? "Recording" : "Screenshot").foregroundStyle(.secondary).font(.caption)
                    actions(for: u)
                } else {
                    Text("Select a capture").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") { items = CaptureStore.recent(limit: 60) }
                Button("Open Folder") { NSWorkspace.shared.open(CaptureStore.screenshotFolder) }
            }
            .padding(12).frame(width: 200, alignment: .topLeading)
            .buttonStyle(.bordered).controlSize(.small)
        }
        .onAppear { items = CaptureStore.recent(limit: 60) }
    }

    @ViewBuilder private func actions(for u: URL) -> some View {
        if CaptureStore.isVideo(u) {
            Button("Trim / Compress / GIF…") { MediaToolsHub.open(tab: .video, video: u) }
            Button("Play") { NSWorkspace.shared.open(u) }
        } else {
            Button("Annotate…") { CaptureEditorWindow.open(url: u) }
            Button("Pin to Screen") { CapturePinManager.pin(url: u) }
            Button("Copy Image") { if let i = NSImage(contentsOf: u) { CaptureStore.copyImageToPasteboard(i) } }
            Button("Add to Batch Tools") { MediaToolsHub.open(tab: .images, images: [u]) }
        }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        Button("Move to Trash", role: .destructive) {
            try? FileManager.default.trashItem(at: u, resultingItemURL: nil)
            items.removeAll { $0 == u }
            if selection == u { selection = nil }
        }
    }
}

private struct MediaThumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06))
            if let image { Image(nsImage: image).resizable().scaledToFill().clipShape(RoundedRectangle(cornerRadius: 8)) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) { image = await MediaThumbnail.load(url) }
    }

    static func load(_ url: URL) async -> NSImage? {
        await Task.detached(priority: .utility) { () -> NSImage? in
            if CaptureStore.isVideo(url) {
                let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 320, height: 320)
                guard let cg = try? gen.copyCGImage(at: CMTime(seconds: 0.2, preferredTimescale: 600), actualTime: nil) else { return nil }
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
