import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Options

enum MediaImageFormat: String, CaseIterable, Identifiable, Sendable {
    case png = "PNG", jpeg = "JPEG", heic = "HEIC", tiff = "TIFF"
    var id: String { rawValue }
    var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        case .tiff: .tiff
        }
    }
    var ext: String { self == .jpeg ? "jpg" : rawValue.lowercased() }
    var isLossy: Bool { self == .jpeg || self == .heic }
}

enum MediaResizeMode: String, CaseIterable, Identifiable, Sendable {
    case none = "Keep size", longSide = "Longest side (px)", percent = "Percent"
    var id: String { rawValue }
}

enum MediaWatermarkPosition: String, CaseIterable, Identifiable, Sendable {
    case bottomRight = "Bottom right", bottomLeft = "Bottom left", topRight = "Top right", topLeft = "Top left"
    case center = "Center", tiled = "Tiled"
    var id: String { rawValue }
}

struct MediaImageJob: Sendable {
    var format = MediaImageFormat.png
    var quality = 0.85
    var resize = MediaResizeMode.none
    var longSide = 1920
    var percent = 50
    var stripMetadata = false
    var watermarkText = ""
    var watermarkImage: URL?
    var position = MediaWatermarkPosition.bottomRight
    var opacity = 0.6
    var watermarkScale = 0.05          // text height as a fraction of the shorter side
    var outputFolder: URL?             // nil = "Converted" next to each original
    var suffix = ""
}

enum MediaImageError: LocalizedError {
    case unreadable, unsupported(String), writeFailed, pdfUnreadable([String])
    var errorDescription: String? {
        switch self {
        case .unreadable: "Could not read the image."
        case .unsupported(let f): "This Mac cannot write \(f)."
        case .writeFailed: "Could not write the output file."
        case .pdfUnreadable(let names):
            names.isEmpty ? "No pages to add." : "No PDF created. Unreadable: \(names.prefix(5).joined(separator: ", "))\(names.count > 5 ? " and \(names.count - 5) more" : "")."
        }
    }
}

// MARK: - Engine (runs off the main thread)

enum MediaImageEngine {
    static func process(_ url: URL, job: MediaImageJob) throws -> URL {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw MediaImageError.unreadable }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0, h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        guard w > 0, h > 0 else { throw MediaImageError.unreadable }

        var maxPixel = max(w, h)
        switch job.resize {
        case .none: break
        case .longSide: maxPixel = max(16, min(job.longSide, 20000))
        case .percent: maxPixel = max(16, Int(Double(max(w, h)) * Double(max(1, job.percent)) / 100))
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // bakes in EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw MediaImageError.unreadable }

        let hasWatermark = !job.watermarkText.trimmingCharacters(in: .whitespaces).isEmpty || job.watermarkImage != nil
        if hasWatermark || (job.format == .jpeg && image.alphaInfo != .none && image.alphaInfo != .noneSkipLast && image.alphaInfo != .noneSkipFirst) {
            image = composite(image, job: job, flattenWhite: job.format == .jpeg) ?? image
        }

        let folder = job.outputFolder ?? url.deletingLastPathComponent().appendingPathComponent("Converted", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard !job.suffix.contains("/") else { throw MediaImageError.writeFailed }
        let name = url.deletingPathExtension().lastPathComponent + job.suffix
        let out = CaptureStore.unique(folder.appendingPathComponent(name).appendingPathExtension(job.format.ext))

        let work = try MediaVideoModel.makeWorkDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let temp = work.appendingPathComponent("image").appendingPathExtension(job.format.ext)
        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, job.format.utType.identifier as CFString, 1, nil) else {
            throw MediaImageError.unsupported(job.format.rawValue)
        }
        var meta: [CFString: Any] = [:]
        if !job.stripMetadata {
            meta = props
            meta[kCGImagePropertyOrientation] = 1
            for key in [kCGImagePropertyTIFFDictionary, kCGImagePropertyExifDictionary] {
                if var d = meta[key] as? [CFString: Any] { d[kCGImagePropertyTIFFOrientation] = 1; d[kCGImagePropertyExifPixelXDimension] = nil; d[kCGImagePropertyExifPixelYDimension] = nil; meta[key] = d }
            }
            meta[kCGImagePropertyPixelWidth] = nil; meta[kCGImagePropertyPixelHeight] = nil
            meta[kCGImagePropertyDepth] = nil; meta[kCGImagePropertyColorModel] = nil; meta[kCGImagePropertyProfileName] = nil
        }
        if job.format.isLossy { meta[kCGImageDestinationLossyCompressionQuality] = job.quality }
        CGImageDestinationAddImage(dest, image, meta as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw MediaImageError.writeFailed
        }
        try Task.checkCancellation()
        return try MediaVideoModel.moveWithoutOverwriting(temp, to: out)
    }

    private static func composite(_ image: CGImage, job: MediaImageJob, flattenWhite: Bool) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let full = CGRect(x: 0, y: 0, width: w, height: h)
        if flattenWhite { ctx.setFillColor(NSColor.white.cgColor); ctx.fill(full) }
        ctx.draw(image, in: full)

        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = gc
        let shorter = CGFloat(min(w, h))
        let margin = shorter * 0.03

        // Resolve watermark as an NSImage so text and logo share placement code.
        var mark: NSImage?
        let text = job.watermarkText.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty {
            let font = NSFont.systemFont(ofSize: max(10, shorter * job.watermarkScale), weight: .semibold)
            let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
            shadow.shadowBlurRadius = font.pointSize * 0.08; shadow.shadowOffset = NSSize(width: 0, height: -font.pointSize * 0.04)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white, .shadow: shadow]
            let size = (text as NSString).size(withAttributes: attrs)
            let padded = NSSize(width: size.width + font.pointSize * 0.4, height: size.height + font.pointSize * 0.4)
            mark = NSImage(size: padded, flipped: false) { _ in
                (text as NSString).draw(at: NSPoint(x: font.pointSize * 0.2, y: font.pointSize * 0.2), withAttributes: attrs)
                return true
            }
        } else if let logo = job.watermarkImage, let img = NSImage(contentsOf: logo) {
            let targetH = shorter * max(0.04, job.watermarkScale * 2)
            let ratio = img.size.width / max(1, img.size.height)
            mark = img
            mark?.size = NSSize(width: targetH * ratio, height: targetH)
        }
        if let mark {
            let s = mark.size
            func draw(at p: NSPoint) { mark.draw(in: NSRect(origin: p, size: s), from: .zero, operation: .sourceOver, fraction: job.opacity) }
            switch job.position {
            case .bottomRight: draw(at: NSPoint(x: CGFloat(w) - s.width - margin, y: margin))
            case .bottomLeft: draw(at: NSPoint(x: margin, y: margin))
            case .topRight: draw(at: NSPoint(x: CGFloat(w) - s.width - margin, y: CGFloat(h) - s.height - margin))
            case .topLeft: draw(at: NSPoint(x: margin, y: CGFloat(h) - s.height - margin))
            case .center: draw(at: NSPoint(x: (CGFloat(w) - s.width) / 2, y: (CGFloat(h) - s.height) / 2))
            case .tiled:
                ctx.saveGState()
                ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
                ctx.rotate(by: .pi / 8)
                let stepX = s.width * 1.9, stepY = s.height * 3.2
                let reach = hypot(CGFloat(w), CGFloat(h)) / 2
                var row = 0
                var y = -reach
                while y < reach {
                    var x = -reach + (row % 2 == 0 ? 0 : stepX / 2)
                    while x < reach { draw(at: NSPoint(x: x, y: y)); x += stepX }
                    y += stepY; row += 1
                }
                ctx.restoreGState()
            }
        }
        NSGraphicsContext.current = previous
        return ctx.makeImage()
    }

    /// Combines images (in order) into one PDF, one page per image.
    static func makePDF(from urls: [URL], to folder: URL) throws -> URL {
        let doc = PDFDocument()
        var failed: [String] = []
        for u in urls {
            try Task.checkCancellation()
            guard let img = NSImage(contentsOf: u), let page = PDFPage(image: img) else { failed.append(u.lastPathComponent); continue }
            doc.insert(page, at: doc.pageCount)
        }
        guard failed.isEmpty, doc.pageCount > 0 else { throw MediaImageError.pdfUnreadable(failed) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let out = CaptureStore.newURL(prefix: "Images", ext: "pdf", in: folder)
        let work = try MediaVideoModel.makeWorkDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let temp = work.appendingPathComponent("images.pdf")
        guard doc.write(to: temp) else { throw MediaImageError.writeFailed }
        try Task.checkCancellation()
        return try MediaVideoModel.moveWithoutOverwriting(temp, to: out)
    }
}

// MARK: - Model

struct MediaResultRow: Identifiable {
    let id = UUID()
    let name: String
    let detail: String
    let url: URL?
    let ok: Bool
}

@MainActor
final class MediaImageModel: ObservableObject {
    static let shared = MediaImageModel()

    @Published var files: [URL] = []
    @Published var job = MediaImageJob()
    @Published var results: [MediaResultRow] = []
    @Published var running = false
    @Published var progress = 0.0
    private var task: Task<Void, Never>?

    func cancel() { task?.cancel(); task = nil; running = false }

    func add(_ urls: [URL]) {
        for u in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                let inner = (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                add(inner.filter { !$0.hasDirectoryPath })
            } else if let t = UTType(filenameExtension: u.pathExtension.lowercased()), t.conforms(to: .image), !files.contains(u) {
                files.append(u)
            }
        }
    }

    func chooseFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.allowedContentTypes = [.image]
        if p.runModal() == .OK { add(p.urls) }
    }

    func chooseOutput() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true
        if p.runModal() == .OK { job.outputFolder = p.url }
    }

    func chooseLogo() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        if p.runModal() == .OK { job.watermarkImage = p.url }
    }

    func run() {
        guard !running, !files.isEmpty else { return }
        running = true; progress = 0; results = []
        let jobCopy = job, list = files
        task = Task {
            var rows: [MediaResultRow] = []
            for (i, f) in list.enumerated() {
                if Task.isCancelled { return }
                let worker = Task.detached(priority: .userInitiated) { () -> MediaResultRow in
                    autoreleasepool {
                        do {
                            let out = try MediaImageEngine.process(f, job: jobCopy)
                            let before = (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                            let after = (try? out.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                            let bf = ByteCountFormatter.string(fromByteCount: Int64(before), countStyle: .file)
                            let af = ByteCountFormatter.string(fromByteCount: Int64(after), countStyle: .file)
                            return MediaResultRow(name: out.lastPathComponent, detail: "\(bf) → \(af)", url: out, ok: true)
                        } catch {
                            return MediaResultRow(name: f.lastPathComponent, detail: error.localizedDescription, url: nil, ok: false)
                        }
                    }
                }
                let row = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                rows.append(row)
                results = rows
                progress = Double(i + 1) / Double(list.count)
            }
            running = false
            task = nil
        }
    }

    func makePDF() {
        guard !running, !files.isEmpty else { return }
        running = true
        let list = files
        let folder = job.outputFolder ?? (list.first?.deletingLastPathComponent().appendingPathComponent("Converted", isDirectory: true) ?? CaptureStore.screenshotFolder)
        task = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> MediaResultRow in
                do {
                    let out = try MediaImageEngine.makePDF(from: list, to: folder)
                    return MediaResultRow(name: out.lastPathComponent, detail: "\(list.count) pages", url: out, ok: true)
                } catch {
                    return MediaResultRow(name: "PDF", detail: error.localizedDescription, url: nil, ok: false)
                }
            }
            let row = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if Task.isCancelled { return }
            results = [row]
            running = false
            task = nil
        }
    }
}

// MARK: - View

struct MediaImageToolsView: View {
    @ObservedObject var model = MediaImageModel.shared
    @State private var targeted = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(model.files.count) image\(model.files.count == 1 ? "" : "s")").font(.headline)
                    Spacer()
                    Button("Add…") { model.chooseFiles() }
                    Button("Clear") { model.files = []; model.results = [] }.disabled(model.files.isEmpty)
                }
                ZStack {
                    List {
                        ForEach(model.files, id: \.self) { f in
                            HStack {
                                Image(systemName: "photo")
                                Text(f.lastPathComponent).lineLimit(1)
                                Spacer()
                                Button { model.files.removeAll { $0 == f } } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                            }
                        }
                        if !model.results.isEmpty {
                            Section("Results") {
                                ForEach(model.results) { r in
                                    HStack {
                                        Image(systemName: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                            .foregroundStyle(r.ok ? .green : .orange)
                                        VStack(alignment: .leading) { Text(r.name).lineLimit(1); Text(r.detail).font(.caption).foregroundStyle(.secondary) }
                                        Spacer()
                                        if let u = r.url { Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([u]) } .controlSize(.small) }
                                    }
                                }
                            }
                        }
                    }
                    if model.files.isEmpty {
                        Text("Drop images or folders here").foregroundStyle(.secondary).allowsHitTesting(false)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(targeted ? Theme.accent : .clear, lineWidth: 2))
                .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                    for p in providers {
                        _ = p.loadObject(ofClass: URL.self) { url, _ in
                            if let url { Task { @MainActor in model.add([url]) } }
                        }
                    }
                    return true
                }
                if model.running { ProgressView(value: model.progress) }
            }
            .frame(minWidth: 280)

            Form {
                Section("Output") {
                    Picker("Format", selection: $model.job.format) { ForEach(MediaImageFormat.allCases) { Text($0.rawValue).tag($0) } }
                    if model.job.format.isLossy {
                        LabeledContent("Quality") { Slider(value: $model.job.quality, in: 0.1...1) }
                    }
                    Picker("Resize", selection: $model.job.resize) { ForEach(MediaResizeMode.allCases) { Text($0.rawValue).tag($0) } }
                    if model.job.resize == .longSide { Stepper("Longest side: \(model.job.longSide) px", value: $model.job.longSide, in: 64...16000, step: 64) }
                    if model.job.resize == .percent { Stepper("Scale: \(model.job.percent)%", value: $model.job.percent, in: 5...400, step: 5) }
                    Toggle("Strip metadata (EXIF, location)", isOn: $model.job.stripMetadata)
                    TextField("File name suffix", text: $model.job.suffix, prompt: Text("e.g. -small"))
                    LabeledContent("Save to") {
                        HStack {
                            Text(model.job.outputFolder?.lastPathComponent ?? "“Converted” next to originals").foregroundStyle(.secondary).lineLimit(1)
                            Button("Choose…") { model.chooseOutput() }
                            if model.job.outputFolder != nil { Button("Reset") { model.job.outputFolder = nil } }
                        }
                    }
                }
                Section("Watermark") {
                    TextField("Text", text: $model.job.watermarkText, prompt: Text("© Your name"))
                    LabeledContent("Logo image") {
                        HStack {
                            Text(model.job.watermarkImage?.lastPathComponent ?? "None").foregroundStyle(.secondary).lineLimit(1)
                            Button("Choose…") { model.chooseLogo() }
                            if model.job.watermarkImage != nil { Button("Remove") { model.job.watermarkImage = nil } }
                        }
                    }
                    Picker("Position", selection: $model.job.position) { ForEach(MediaWatermarkPosition.allCases) { Text($0.rawValue).tag($0) } }
                    LabeledContent("Opacity") { Slider(value: $model.job.opacity, in: 0.1...1) }
                    LabeledContent("Size") { Slider(value: $model.job.watermarkScale, in: 0.02...0.15) }
                }
                Section {
                    HStack {
                        Button("Convert \(model.files.count)") { model.run() }
                            .buttonStyle(.borderedProminent).disabled(model.files.isEmpty || model.running)
                        Button("Combine into PDF") { model.makePDF() }.disabled(model.files.isEmpty || model.running)
                    }
                    Text("Originals are never changed; results go to a new file.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 340)
        }
        .padding(10)
    }
}
