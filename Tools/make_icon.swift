// Renders Resources/AppIcon.icns: graphite squircle, glowing black island with a mint status dot.
// swift Tools/make_icon.swift
import AppKit

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let inset = s * 0.09
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let bg = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(colors: [NSColor(srgbRed: 0.20, green: 0.22, blue: 0.25, alpha: 1), NSColor(srgbRed: 0.07, green: 0.08, blue: 0.09, alpha: 1)])!
        .draw(in: bg, angle: -90)
    // island
    let iw = rect.width * 0.62, ih = rect.width * 0.2
    let island = NSRect(x: rect.midX - iw / 2, y: rect.maxY - rect.height * 0.34 - ih / 2, width: iw, height: ih)
    let shadow = NSShadow(); shadow.shadowColor = NSColor(srgbRed: 0.36, green: 0.89, blue: 0.69, alpha: 0.55); shadow.shadowBlurRadius = s * 0.06
    NSGraphicsContext.saveGraphicsState(); shadow.set()
    NSColor.black.setFill(); NSBezierPath(roundedRect: island, xRadius: ih / 2, yRadius: ih / 2).fill()
    NSGraphicsContext.restoreGraphicsState()
    // status dot + bar
    let d = ih * 0.42
    NSColor(srgbRed: 0.36, green: 0.89, blue: 0.69, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: island.minX + ih * 0.35, y: island.midY - d / 2, width: d, height: d)).fill()
    NSColor.white.withAlphaComponent(0.85).setFill()
    let bw = iw * 0.34, bh = ih * 0.16
    NSBezierPath(roundedRect: NSRect(x: island.maxX - ih * 0.35 - bw, y: island.midY - bh / 2, width: bw, height: bh), xRadius: bh / 2, yRadius: bh / 2).fill()
    // cards hint
    for i in 0..<3 {
        let cw = rect.width * 0.18, ch = rect.width * 0.2
        let x = rect.midX - (cw * 3 + rect.width * 0.04 * 2) / 2 + CGFloat(i) * (cw + rect.width * 0.04)
        NSColor.white.withAlphaComponent(0.10 + 0.06 * CGFloat(i)).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: rect.minY + rect.height * 0.2, width: cw, height: ch), xRadius: cw * 0.22, yRadius: cw * 0.22).fill()
    }
    img.unlockFocus()
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: set)
try! fm.createDirectory(at: set, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(px).write(to: set.appendingPathComponent("icon_\(name).png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "Resources/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print("Resources/AppIcon.icns")
