import AppKit
import ImageIO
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
    case unreadable, unsupported(String), writeFailed, pdfUnreadable([String]), tooLarge, invalidLogo
    var errorDescription: String? {
        switch self {
        case .unreadable: "Could not read the image."
        case .unsupported(let f): "This Mac cannot write \(f)."
        case .writeFailed: "Could not write the output file."
        case .tooLarge: "The image exceeds the 40-megapixel output limit. Choose a smaller size."
        case .invalidLogo: "Could not read the watermark logo."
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

        let longest = max(w, h)
        var maxPixel = longest
        switch job.resize {
        case .none: break
        case .longSide: maxPixel = max(16, min(job.longSide, 20000))
        case .percent:
            let scaled = Double(longest) * Double(min(400, max(5, job.percent))) / 100
            guard scaled <= 40_000_000 else { throw MediaImageError.tooLarge }
            maxPixel = max(1, Int(scaled.rounded()))
        }
        let ratio = Double(maxPixel) / Double(longest)
        guard Double(w) * ratio * Double(h) * ratio <= 40_000_000, maxPixel <= 20_000 else { throw MediaImageError.tooLarge }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // bakes in EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw MediaImageError.unreadable }

        let hasWatermark = !job.watermarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || job.watermarkImage != nil
        let hasAlpha = image.alphaInfo != .none && image.alphaInfo != .noneSkipLast && image.alphaInfo != .noneSkipFirst
        let imageSide = max(image.width, image.height)
        if hasWatermark || (job.format == .jpeg && hasAlpha) || imageSide != maxPixel {
            image = try composite(image, job: job, flattenWhite: job.format == .jpeg, scale: Double(maxPixel) / Double(imageSide))
        }

        let folder = job.outputFolder ?? url.deletingLastPathComponent().appendingPathComponent("Converted", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard !job.suffix.contains("/") else { throw MediaImageError.writeFailed }
        let name = url.deletingPathExtension().lastPathComponent + job.suffix
        let out = folder.appendingPathComponent(name).appendingPathExtension(job.format.ext)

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

    private static func composite(_ image: CGImage, job: MediaImageJob, flattenWhite: Bool, scale: Double) throws -> CGImage {
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw MediaImageError.writeFailed }
        let full = CGRect(x: 0, y: 0, width: w, height: h)
        if flattenWhite { ctx.setFillColor(NSColor.white.cgColor); ctx.fill(full) }
        ctx.draw(image, in: full)

        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = gc
        defer { NSGraphicsContext.current = previous }
        let shorter = CGFloat(min(w, h))
        let margin = shorter * 0.03

        // Resolve watermark as an NSImage so text and logo share placement code.
        var mark: NSImage?
        let text = job.watermarkText.trimmingCharacters(in: .whitespacesAndNewlines)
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
        } else if let logo = job.watermarkImage {
            guard let source = CGImageSourceCreateWithURL(logo as CFURL, nil),
                  let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 4096
                  ] as CFDictionary) else { throw MediaImageError.invalidLogo }
            let img = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
            let targetH = shorter * max(0.04, job.watermarkScale * 2)
            let ratio = img.size.width / max(1, img.size.height)
            mark = img
            mark?.size = NSSize(width: targetH * ratio, height: targetH)
        }
        if let mark {
            let factor = min(1, (CGFloat(w) - margin * 2) / mark.size.width, (CGFloat(h) - margin * 2) / mark.size.height)
            let s = NSSize(width: mark.size.width * factor, height: mark.size.height * factor)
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
                let stepX = max(s.width * 1.9, reachStep(w, h)), stepY = max(s.height * 3.2, reachStep(w, h))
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
        guard let output = ctx.makeImage() else { throw MediaImageError.writeFailed }
        return output
    }

    private static func reachStep(_ width: Int, _ height: Int) -> CGFloat { hypot(CGFloat(width), CGFloat(height)) / 80 }

    /// Combines images (in order) into one PDF, one page per image.
    static func makePDF(from urls: [URL], to folder: URL) throws -> URL {
        guard !urls.isEmpty else { throw MediaImageError.pdfUnreadable([]) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let out = CaptureStore.newURL(prefix: "Images", ext: "pdf", in: folder)
        let work = try MediaVideoModel.makeWorkDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let temp = work.appendingPathComponent("images.pdf")
        guard let pdf = CGContext(temp as CFURL, mediaBox: nil, nil) else { throw MediaImageError.writeFailed }
        var failed: [String] = []
        do {
            for url in urls {
                try Task.checkCancellation()
                let wrotePage = autoreleasepool {
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: 6144
                          ] as CFDictionary) else { return false }
                    var box = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                    let mediaBox = withUnsafeBytes(of: &box) { Data($0) }
                    pdf.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
                    pdf.draw(image, in: box)
                    pdf.endPDFPage()
                    return true
                }
                if !wrotePage { failed.append(url.lastPathComponent) }
            }
        } catch {
            pdf.closePDF()
            throw error
        }
        pdf.closePDF()
        guard failed.isEmpty else { throw MediaImageError.pdfUnreadable(failed) }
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
    @Published var status = ""
    private var task: Task<Void, Never>?
    private var importTask: Task<Void, Never>?

    func cancel() {
        guard running else { return }
        task?.cancel()
        task = nil
        running = false
        status = "Canceled. Completed files were kept."
    }

    func shutdown() {
        cancel()
        importTask?.cancel()
        importTask = nil
    }

    func add(_ urls: [URL]) {
        guard !running else { status = "Finish or cancel the current batch before adding images."; return }
        let previous = importTask
        importTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .utility) { Self.imageFiles(in: urls) }.value
            guard !Task.isCancelled, !running else { return }
            var seen = Set(files)
            files.append(contentsOf: found.0.filter { seen.insert($0).inserted })
            status = found.1
        }
    }

    nonisolated private static func imageFiles(in urls: [URL]) -> ([URL], String) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey]
        var files: [URL] = []
        var skipped = 0
        func isImage(_ url: URL) -> Bool {
            (try? url.resourceValues(forKeys: keys).isRegularFile) == true &&
                UTType(filenameExtension: url.pathExtension.lowercased())?.conforms(to: .image) == true
        }
        for url in urls where url.isFileURL {
            let url = url.standardizedFileURL
            if (try? url.resourceValues(forKeys: keys).isDirectory) == true {
                if let contents = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys),
                                                                               options: [.skipsHiddenFiles]) {
                    files += contents.filter(isImage).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                } else {
                    skipped += 1
                }
            } else if isImage(url) {
                files.append(url)
            } else {
                skipped += 1
            }
        }
        if skipped > 0 { return (files, "Skipped \(skipped) unsupported or unreadable item(s).") }
        return (files, files.isEmpty ? "No images found. Folders are scanned one level deep." : "")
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
        running = true; progress = 0; results = []; status = ""
        let jobCopy = job, list = files
        task = Task {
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
                results.append(row)
                progress = Double(i + 1) / Double(list.count)
            }
            running = false
            task = nil
        }
    }

    func makePDF() {
        guard !running, !files.isEmpty else { return }
        running = true; progress = 0; results = []; status = ""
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
            progress = 1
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
                    Button("Add…") { model.chooseFiles() }.disabled(model.running)
                    Button("Clear List") { model.files = []; model.results = []; model.status = "" }
                        .disabled(model.files.isEmpty || model.running)
                }
                ZStack {
                    List {
                        ForEach(model.files, id: \.self) { f in
                            HStack {
                                Image(systemName: "photo")
                                Text(f.lastPathComponent).lineLimit(1).help(f.path)
                                Spacer()
                                Button { model.files.removeAll { $0 == f } } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .accessibilityLabel("Remove \(f.lastPathComponent)").help("Remove from list")
                                    .disabled(model.running)
                            }
                        }
                        if !model.results.isEmpty {
                            Section("Results") {
                                ForEach(model.results) { r in
                                    HStack {
                                        Image(systemName: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                            .foregroundStyle(r.ok ? .green : .orange)
                                        VStack(alignment: .leading) {
                                            Text(r.name).lineLimit(1).help(r.name)
                                            Text(r.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(r.detail)
                                        }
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
                .dropDestination(for: URL.self) { urls, _ in
                    guard !model.running, urls.contains(where: \.isFileURL) else { return false }
                    model.add(urls)
                    return true
                } isTargeted: { targeted = $0 }
                if model.running {
                    HStack { ProgressView(value: model.progress); Button("Cancel") { model.cancel() } }
                }
                if !model.status.isEmpty { Text(model.status).font(.caption).lineLimit(2).help(model.status) }
            }
            .frame(minWidth: 280)

            Form {
                Section("Output") {
                    Picker("Format", selection: $model.job.format) { ForEach(MediaImageFormat.allCases) { Text($0.rawValue).tag($0) } }
                    if model.job.format.isLossy {
                        Slider(value: $model.job.quality, in: 0.1...1) { Text("Quality") }
                    }
                    Picker("Resize", selection: $model.job.resize) { ForEach(MediaResizeMode.allCases) { Text($0.rawValue).tag($0) } }
                    if model.job.resize == .longSide { Stepper("Longest side: \(model.job.longSide) px", value: $model.job.longSide, in: 64...16000, step: 64) }
                    if model.job.resize == .percent { Stepper("Scale: \(model.job.percent)%", value: $model.job.percent, in: 5...400, step: 5) }
                    Toggle("Strip metadata (EXIF, location)", isOn: $model.job.stripMetadata)
                    TextField("File name suffix", text: $model.job.suffix, prompt: Text("e.g. -small"))
                    LabeledContent("Save to") {
                        HStack {
                            Text(model.job.outputFolder?.lastPathComponent ?? "“Converted” next to originals")
                                .foregroundStyle(.secondary).lineLimit(1).help(model.job.outputFolder?.path ?? "Converted folder beside each source")
                            Button("Choose…") { model.chooseOutput() }
                            if model.job.outputFolder != nil { Button("Reset") { model.job.outputFolder = nil } }
                        }
                    }
                }
                Section("Watermark") {
                    TextField("Text", text: $model.job.watermarkText, prompt: Text("© Your name"))
                    LabeledContent("Logo image") {
                        HStack {
                            Text(model.job.watermarkImage?.lastPathComponent ?? "None")
                                .foregroundStyle(.secondary).lineLimit(1).help(model.job.watermarkImage?.path ?? "No logo")
                            Button("Choose…") { model.chooseLogo() }
                            if model.job.watermarkImage != nil { Button("Remove") { model.job.watermarkImage = nil } }
                        }
                    }
                    Picker("Position", selection: $model.job.position) { ForEach(MediaWatermarkPosition.allCases) { Text($0.rawValue).tag($0) } }
                    Slider(value: $model.job.opacity, in: 0.1...1) { Text("Opacity") }
                    Slider(value: $model.job.watermarkScale, in: 0.02...0.15) { Text("Size") }
                    Text("Text takes precedence over a logo.").font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    HStack {
                        Button("Convert \(model.files.count)") { model.run() }
                            .buttonStyle(.borderedProminent).disabled(model.files.isEmpty || model.running)
                        Button("Combine into PDF") { model.makePDF() }.disabled(model.files.isEmpty || model.running)
                    }
                    Text("Originals are never changed; results go to a new file.").font(.caption).foregroundStyle(.secondary)
                    Text("Conversion uses the first frame of animated images. PDF uses original images in list order, scaled to at most 6,144 px per side.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 340)
        }
        .padding(10)
    }
}
