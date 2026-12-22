import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

// MARK: - Model

enum CapTool: String, CaseIterable, Identifiable {
    case arrow, line, rect, ellipse, pen, highlight, text, step, blur, redact, crop
    var id: String { rawValue }
    var title: String {
        switch self {
        case .arrow: "Arrow"
        case .line: "Line"
        case .rect: "Rectangle"
        case .ellipse: "Ellipse"
        case .pen: "Pen"
        case .highlight: "Highlighter"
        case .text: "Text"
        case .step: "Step number"
        case .blur: "Pixelate (visual effect only)"
        case .redact: "Cover with solid black"
        case .crop: "Crop"
        }
    }
    var symbol: String {
        switch self {
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .rect: "rectangle"
        case .ellipse: "circle"
        case .pen: "pencil.tip"
        case .highlight: "highlighter"
        case .text: "textformat"
        case .step: "1.circle"
        case .blur: "squareshape.split.3x3"
        case .redact: "rectangle.fill"
        case .crop: "crop"
        }
    }
}

struct CapAnnotation: Identifiable {
    let id = UUID()
    var tool: CapTool
    var points: [CGPoint]          // image pixel space, origin top-left
    var color: NSColor
    var width: CGFloat
    var text = ""
    var number = 0
}

// MARK: - Renderer

enum CapRenderer {
    private static let ciContext = CIContext()

    /// Renders base + annotations. Output pixel size = crop size × scale.
    static func render(base: CGImage, annotations: [CapAnnotation], crop: CGRect?, scale: CGFloat = 1) -> NSBitmapImageRep? {
        guard !Task.isCancelled else { return nil }
        let full = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let region = (crop?.intersection(full)).flatMap { $0.isNull || $0.width < 2 || $0.height < 2 ? nil : $0 } ?? full
        let pw = max(1, Int((region.width * scale).rounded())), ph = max(1, Int((region.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let gc = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let cg = gc.cgContext
        cg.translateBy(x: 0, y: CGFloat(ph))
        cg.scaleBy(x: scale, y: -scale)
        cg.translateBy(x: -region.minX, y: -region.minY)
        let ctx = NSGraphicsContext(cgContext: cg, flipped: true)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high

        NSImage(cgImage: base, size: full.size).draw(in: full, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        defer { NSGraphicsContext.current = previous }
        for a in annotations where a.tool != .redact {
            guard !Task.isCancelled else { return nil }
            draw(a, base: base, draft: false)
        }
        // A later pixelation samples the original, so opaque covers must be drawn last.
        for a in annotations where a.tool == .redact { draw(a, base: base, draft: false) }
        return rep
    }

    static func draw(_ a: CapAnnotation, base: CGImage, draft: Bool) {
        guard let first = a.points.first else { return }
        let last = a.points.last ?? first
        let rect = CGRect(x: min(first.x, last.x), y: min(first.y, last.y), width: abs(last.x - first.x), height: abs(last.y - first.y))
        a.color.setStroke()
        a.color.setFill()
        switch a.tool {
        case .line:
            let p = NSBezierPath(); p.move(to: first); p.line(to: last)
            p.lineWidth = a.width; p.lineCapStyle = .round; p.stroke()
        case .arrow:
            let dx = last.x - first.x, dy = last.y - first.y
            let len = hypot(dx, dy)
            guard len > 1 else { return }
            let head = min(max(a.width * 4.5, 14), len * 0.6)
            let angle = atan2(dy, dx)
            let base0 = CGPoint(x: last.x - cos(angle) * head * 0.8, y: last.y - sin(angle) * head * 0.8)
            let shaft = NSBezierPath(); shaft.move(to: first); shaft.line(to: base0)
            shaft.lineWidth = a.width; shaft.lineCapStyle = .round; shaft.stroke()
            let tri = NSBezierPath()
            tri.move(to: last)
            tri.line(to: CGPoint(x: last.x - cos(angle - 0.45) * head, y: last.y - sin(angle - 0.45) * head))
            tri.line(to: CGPoint(x: last.x - cos(angle + 0.45) * head, y: last.y - sin(angle + 0.45) * head))
            tri.close(); tri.fill()
        case .rect:
            let p = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3); p.lineWidth = a.width; p.stroke()
        case .ellipse:
            let p = NSBezierPath(ovalIn: rect); p.lineWidth = a.width; p.stroke()
        case .pen, .highlight:
            guard a.points.count > 1 else { return }
            let p = NSBezierPath(); p.move(to: first)
            a.points.dropFirst().forEach { p.line(to: $0) }
            p.lineJoinStyle = .round
            if a.tool == .highlight {
                a.color.withAlphaComponent(0.38).setStroke()
                p.lineWidth = a.width * 4; p.lineCapStyle = .butt
            } else {
                p.lineWidth = a.width; p.lineCapStyle = .round
            }
            p.stroke()
        case .text:
            guard !a.text.isEmpty else { return }
            let size = a.width * 4 + 10
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
            shadow.shadowBlurRadius = 2; shadow.shadowOffset = NSSize(width: 0, height: -1)
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .semibold),
                                                        .foregroundColor: a.color, .shadow: shadow]
            (a.text as NSString).draw(at: first, withAttributes: attrs)
        case .step:
            let d = a.width * 5 + 14
            let circle = CGRect(x: first.x - d / 2, y: first.y - d / 2, width: d, height: d)
            a.color.setFill(); NSBezierPath(ovalIn: circle).fill()
            NSColor.white.setStroke(); let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 1, dy: 1)); ring.lineWidth = 1.5; ring.stroke()
            let font = NSFont.systemFont(ofSize: d * 0.55, weight: .bold)
            let lum = (a.color.usingColorSpace(.sRGB).map { 0.299 * $0.redComponent + 0.587 * $0.greenComponent + 0.114 * $0.blueComponent }) ?? 0
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: lum > 0.7 ? NSColor.black : NSColor.white]
            let s = "\(a.number)" as NSString
            let sz = s.size(withAttributes: attrs)
            s.draw(at: CGPoint(x: first.x - sz.width / 2, y: first.y - sz.height / 2), withAttributes: attrs)
        case .blur:
            guard rect.width > 2, rect.height > 2 else { return }
            if draft {
                let p = NSBezierPath(rect: rect); p.lineWidth = 2; p.setLineDash([6, 4], count: 2, phase: 0)
                NSColor.white.setStroke(); p.stroke()
                return
            }
            pixelate(base: base, rect: rect)
        case .redact:
            guard let cg = NSGraphicsContext.current?.cgContext else { return }
            cg.saveGState()
            cg.setBlendMode(.copy)
            cg.setFillColor(NSColor.black.cgColor)
            cg.fill(rect.integral)
            cg.restoreGState()
        case .crop:
            break
        }
    }

    private static func pixelate(base: CGImage, rect: CGRect) {
        let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let r = rect.intersection(bounds).integral
        guard !r.isNull, r.width >= 1, r.height >= 1 else { return }
        let ciRect = CGRect(x: r.minX, y: CGFloat(base.height) - r.maxY, width: r.width, height: r.height)
        let filter = CIFilter.pixellate()
        filter.inputImage = CIImage(cgImage: base).clampedToExtent()
        filter.scale = Float(max(8, min(r.width, r.height) / 9))
        filter.center = CGPoint(x: ciRect.minX, y: ciRect.minY)
        guard let out = filter.outputImage?.cropped(to: ciRect),
              let cg = ciContext.createCGImage(out, from: ciRect) else { return }
        NSImage(cgImage: cg, size: r.size).draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// MARK: - Editor model

@MainActor
final class CaptureEditorModel: ObservableObject {
    let base: CGImage
    let sourceURL: URL?
    @Published var annotations: [CapAnnotation] = []
    @Published var draft: CapAnnotation?
    @Published var tool: CapTool = .arrow
    @Published var color = Color.red
    @Published var lineWidth: CGFloat = 4
    @Published var textInput = ""
    @Published var crop: CGRect?
    @Published var cropDraft: CGRect?
    @Published var status = ""
    @Published private(set) var revision = 0
    @Published private(set) var exporting = false
    private var undoHistory: [UndoEdit] = []
    private enum UndoEdit { case annotation, crop(CGRect?) }

    init(base: CGImage, sourceURL: URL?) { self.base = base; self.sourceURL = sourceURL }

    var size: CGSize { CGSize(width: base.width, height: base.height) }
    var nextStep: Int { annotations.filter { $0.tool == .step }.count + 1 }

    var canUndo: Bool { !undoHistory.isEmpty }
    var hasEdits: Bool { !annotations.isEmpty || crop != nil }

    func undo() {
        guard let edit = undoHistory.popLast() else { return }
        switch edit {
        case .annotation: annotations.removeLast()
        case .crop(let previous): crop = previous
        }
        revision += 1
    }

    func clear() {
        annotations.removeAll()
        crop = nil
        undoHistory.removeAll()
        revision += 1
    }

    func changeCrop(_ newCrop: CGRect?) {
        guard newCrop != crop else { return }
        undoHistory.append(.crop(crop))
        crop = newCrop
        revision += 1
    }

    private func add(_ annotation: CapAnnotation) {
        annotations.append(annotation)
        undoHistory.append(.annotation)
        revision += 1
    }

    func preview(crop: CGRect?, scale: CGFloat) async -> CGImage? {
        let base = base, annotations = annotations
        let worker = Task.detached(priority: .userInitiated) {
            CapRenderer.render(base: base, annotations: annotations, crop: crop, scale: scale)?.cgImage
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    func outputImage() async -> NSImage? {
        guard !exporting else { return nil }
        exporting = true
        defer { exporting = false }
        guard let cg = await preview(crop: crop, scale: 1) else {
            status = "Could not render the image."
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func copy() async -> Bool {
        guard let img = await outputImage() else { return false }
        let copied = CaptureStore.copyImageToPasteboard(img)
        status = copied ? "Copied to clipboard." : "Could not copy the image."
        return copied
    }

    /// Saves a new file; the original is never touched.
    @discardableResult
    func save(as ext: String = "png") async -> URL? {
        guard !exporting else { return nil }
        exporting = true
        defer { exporting = false }
        let base = base, annotations = annotations, crop = crop
        do {
            let url = try await Task.detached { [sourceURL] in
                let type: NSBitmapImageRep.FileType = ext == "jpg" ? .jpeg : .png
                guard let rep = CapRenderer.render(base: base, annotations: annotations, crop: crop),
                      let data = rep.representation(using: type, properties: ext == "jpg" ? [.compressionFactor: 0.9] : [:]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let url: URL
                if let src = sourceURL, CaptureStore.isImage(src) {
                    let name = src.deletingPathExtension().lastPathComponent + " edited"
                    url = CaptureStore.unique(src.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(ext))
                } else {
                    url = CaptureStore.newURL(prefix: "Annotated", ext: ext, in: CaptureStore.screenshotFolder)
                }
                try data.write(to: url, options: .withoutOverwriting)
                return url
            }.value
            status = "Saved \(url.lastPathComponent)"
            return url
        } catch {
            status = "Save failed: \(error.localizedDescription)"
            return nil
        }
    }

    // Gesture handling (points in image space)
    func begin(at p: CGPoint) {
        let ns = NSColor(color)
        switch tool {
        case .crop: cropDraft = CGRect(origin: p, size: .zero)
        case .text:
            guard !textInput.isEmpty else { status = "Type the text in the toolbar first, then click the image."; return }
            add(CapAnnotation(tool: .text, points: [p], color: ns, width: lineWidth, text: textInput))
        case .step:
            add(CapAnnotation(tool: .step, points: [p], color: ns, width: lineWidth, number: nextStep))
        default:
            draft = CapAnnotation(tool: tool, points: [p, p], color: ns, width: lineWidth)
        }
    }

    func drag(to p: CGPoint, from start: CGPoint) {
        switch tool {
        case .crop:
            cropDraft = CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
        case .pen, .highlight:
            guard let last = draft?.points.last, hypot(p.x - last.x, p.y - last.y) >= 1 else { return }
            draft?.points.append(p)
        case .text, .step: break
        default:
            if draft != nil { draft?.points = [start, p] }
        }
    }

    func end() {
        if tool == .crop {
            if let c = cropDraft, c.width > 6, c.height > 6 { changeCrop(c.integral.intersection(CGRect(origin: .zero, size: size))) }
            cropDraft = nil
            return
        }
        if let d = draft, let first = d.points.first {
            let moved = d.points.contains { hypot($0.x - first.x, $0.y - first.y) > 3 }
            if moved { add(d) }
        }
        draft = nil
    }
}

// MARK: - Editor view

private struct CaptureEditorView: View {
    @ObservedObject var model: CaptureEditorModel
    let onPin: (NSImage) -> Void
    let onClose: () -> Void
    @State private var dragging = false
    @State private var preview: CGImage?
    @State private var renderedRegion: CGRect?
    @State private var resetConfirmation = false
    @State private var gestureStarted = false

    private struct PreviewRequest: Equatable {
        let revision: Int
        let region: CGRect
    }

    private var status: String {
        if model.exporting { return "Rendering image…" }
        return model.status.isEmpty ? "\(Int(model.size.width)) × \(Int(model.size.height)) px · original is never modified" : model.status
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            canvas
            Divider()
            HStack {
                Text(status)
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).notchHelp(status)
                Spacer()
                HStack {
                    Button("Undo") { model.undo() }.keyboardShortcut("z", modifiers: .command).disabled(!model.canUndo)
                    Button("Reset…") { resetConfirmation = true }.disabled(!model.hasEdits)
                    Button("Pin") { Task { if let image = await model.outputImage() { onPin(image) } } }
                    Button("Copy") { Task { _ = await model.copy() } }.keyboardShortcut("c", modifiers: [.command, .shift])
                    Menu("Save Copy") {
                        Button("PNG") { save("png") }.keyboardShortcut("s", modifiers: .command)
                        Button("JPEG") { save("jpg") }
                    }
                    Button("Copy & Close") { Task { if await model.copy() { onClose() } } }.buttonStyle(.borderedProminent)
                }
                .disabled(model.exporting)
            }
            .controlSize(.small)
            .padding(8)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .confirmationDialog("Reset all annotations and cropping?", isPresented: $resetConfirmation) {
            Button("Reset", role: .destructive) { model.clear() }
        }
    }

    private func save(_ format: String) {
        Task { if let url = await model.save(as: format) { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            ForEach(CapTool.allCases) { t in
                Button { model.tool = t } label: {
                    Image(systemName: t.symbol).frame(width: 24, height: 22)
                }
                .buttonStyle(.bordered)
                .tint(model.tool == t ? Theme.accent : nil)
                .notchHelp(t.title)
                .accessibilityLabel(t.title)
                .accessibilityAddTraits(model.tool == t ? .isSelected : [])
            }
            Divider().frame(height: 18)
            ColorPicker("Annotation color", selection: $model.color).labelsHidden().frame(width: 34)
            Slider(value: $model.lineWidth, in: 2...14).frame(width: 65).notchHelp("Stroke size").accessibilityLabel("Stroke size")
            if model.tool == .text {
                TextField("Text, then click image", text: $model.textInput).textFieldStyle(.roundedBorder).frame(width: 170)
            }
            if model.tool == .crop, model.crop != nil {
                Button("Remove crop") { model.changeCrop(nil) }
            }
            Spacer()
        }
        .controlSize(.small)
        .padding(8)
        .disabled(model.exporting || dragging)
    }

    private var canvas: some View {
        GeometryReader { geo in
            let cropping = model.tool == .crop
            let region = cropping ? CGRect(origin: .zero, size: model.size) : (model.crop ?? CGRect(origin: .zero, size: model.size))
            let fit = min(geo.size.width / region.width, geo.size.height / region.height)
            let scale = min(fit, 1)
            let shown = CGSize(width: region.width * scale, height: region.height * scale)
            let origin = CGPoint(x: (geo.size.width - shown.width) / 2, y: (geo.size.height - shown.height) / 2)
            let request = PreviewRequest(revision: model.revision, region: region)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.9)
                if let preview, renderedRegion == region {
                    Image(decorative: preview, scale: 1).resizable().interpolation(.high)
                        .frame(width: shown.width, height: shown.height)
                        .offset(x: origin.x, y: origin.y)
                }
                Canvas { ctx, _ in
                    func toView(_ p: CGPoint) -> CGPoint {
                        CGPoint(x: origin.x + (p.x - region.minX) * scale, y: origin.y + (p.y - region.minY) * scale)
                    }
                    if let d = model.draft, d.tool != .blur && d.tool != .redact {
                        var path = Path()
                        let pts = d.points.map(toView)
                        if let f = pts.first, let l = pts.last {
                            switch d.tool {
                            case .rect: path.addRoundedRect(in: CGRect(x: min(f.x, l.x), y: min(f.y, l.y), width: abs(l.x - f.x), height: abs(l.y - f.y)), cornerSize: CGSize(width: 3, height: 3))
                            case .ellipse: path.addEllipse(in: CGRect(x: min(f.x, l.x), y: min(f.y, l.y), width: abs(l.x - f.x), height: abs(l.y - f.y)))
                            default: path.move(to: f); pts.dropFirst().forEach { path.addLine(to: $0) }
                            }
                        }
                        let w = d.tool == .highlight ? d.width * 4 : d.width
                        ctx.stroke(path, with: .color(Color(nsColor: d.color).opacity(d.tool == .highlight ? 0.4 : 1)),
                                   style: StrokeStyle(lineWidth: max(1, w * scale), lineCap: .round, lineJoin: .round))
                        if d.tool == .arrow, let l = pts.last { ctx.fill(Path(ellipseIn: CGRect(x: l.x - 4, y: l.y - 4, width: 8, height: 8)), with: .color(Color(nsColor: d.color))) }
                    }
                    if let d = model.draft, [.blur, .redact].contains(d.tool), let f = d.points.first, let l = d.points.last {
                        let a = toView(f), b = toView(l)
                        let area = Path(CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y)))
                        if d.tool == .redact { ctx.fill(area, with: .color(.black)) }
                        ctx.stroke(area, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    }
                    if cropping {
                        let c = model.cropDraft ?? model.crop
                        if let c {
                            let a = toView(c.origin), b = toView(CGPoint(x: c.maxX, y: c.maxY))
                            let r = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
                            var dim = Path(CGRect(origin: origin, size: shown)); dim.addRect(r)
                            ctx.fill(dim, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                            ctx.stroke(Path(r), with: .color(.white), style: StrokeStyle(lineWidth: 1.5))
                        }
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay {
                if preview == nil || renderedRegion != region {
                    ProgressView("Rendering preview…").padding(8)
                }
            }
            .task(id: request) {
                let previewScale = min(1, 1800 / max(region.width, region.height))
                let image = await model.preview(crop: region, scale: previewScale)
                guard !Task.isCancelled else { return }
                preview = image
                renderedRegion = region
                if image == nil { model.status = "Could not render the preview." }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let imageFrame = CGRect(origin: origin, size: shown)
                        guard scale > 0, imageFrame.contains(v.startLocation), !model.exporting else { return }
                        func toImage(_ p: CGPoint) -> CGPoint {
                            CGPoint(x: min(max(region.minX + (p.x - origin.x) / scale, region.minX), region.maxX),
                                    y: min(max(region.minY + (p.y - origin.y) / scale, region.minY), region.maxY))
                        }
                        let start = toImage(v.startLocation), now = toImage(v.location)
                        if !gestureStarted { gestureStarted = true; dragging = true; model.begin(at: start) }
                        model.drag(to: now, from: start)
                    }
                    .onEnded { _ in
                        if gestureStarted { model.end() }
                        dragging = false
                        gestureStarted = false
                    }
            )
        }
        .frame(minHeight: 280)
    }
}

// MARK: - Window management

@MainActor
enum CaptureEditorWindow {
    private static var windows: [NSWindow] = []
    private static let windowDelegate = EditorWindowDelegate()
    private static var loads: [UUID: Task<Void, Never>] = [:]

    static func open(url: URL) {
        let id = UUID()
        loads[id] = Task {
            let bitmap = await Task.detached {
                NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }.value
            guard !Task.isCancelled else { return }
            loads[id] = nil
            if let bitmap { open(cgImage: bitmap, source: url) }
            else { NSApp.presentError(CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])) }
        }
    }

    static func open(image: NSImage, source: URL? = nil) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            NSApp.presentError(CocoaError(.fileReadCorruptFile))
            return
        }
        open(cgImage: cg, source: source)
    }

    private static func open(cgImage: CGImage, source: URL?) {
        let model = CaptureEditorModel(base: cgImage, sourceURL: source)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = source.map { "Annotate — \($0.lastPathComponent)" } ?? "Annotate"
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 720, height: 420)
        w.delegate = windowDelegate
        w.contentView = NSHostingView(rootView: CaptureEditorView(
            model: model,
            onPin: { [weak w] in
                if w?.isVisible == true, !CapturePinManager.pin(image: $0) { model.status = "Could not pin the image." }
            },
            onClose: { [weak w] in w?.close() }))
        w.center()
        windows.append(w)
        Notch.collapse()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    static func closeAll() {
        loads.values.forEach { $0.cancel() }
        loads.removeAll()
        windows.forEach { $0.close() }
    }

    private final class EditorWindowDelegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            CaptureEditorWindow.windows.removeAll { $0 === notification.object as? NSWindow }
        }
    }
}
