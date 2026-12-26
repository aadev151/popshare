// Draws the app icon and writes AppIcon.icns. Run: swift icon.swift
import AppKit

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = CGFloat(px) / 1024
    let t = NSAffineTransform()
    t.scale(by: scale)
    t.concat()

    // The standard macOS icon shape: 824 points wide on a 1024 canvas.
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    let top = NSColor(srgbRed: 0.25, green: 0.61, blue: 1.0, alpha: 1)
    let bottom = NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)     // Apple's system blue
    NSGradient(starting: bottom, ending: top)!.draw(in: tile, angle: 90)

    // Same as the menu bar icon: a filled circle with a share arrow cut out of it.
    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: 212, y: 212, width: 600, height: 600)).fill()

    let glyph = NSBezierPath()
    glyph.move(to: NSPoint(x: 446, y: 552))          // the open box
    glyph.line(to: NSPoint(x: 424, y: 552))
    glyph.appendArc(from: NSPoint(x: 384, y: 552), to: NSPoint(x: 384, y: 512), radius: 40)
    glyph.appendArc(from: NSPoint(x: 384, y: 352), to: NSPoint(x: 424, y: 352), radius: 40)
    glyph.appendArc(from: NSPoint(x: 640, y: 352), to: NSPoint(x: 640, y: 392), radius: 40)
    glyph.appendArc(from: NSPoint(x: 640, y: 552), to: NSPoint(x: 600, y: 552), radius: 40)
    glyph.line(to: NSPoint(x: 578, y: 552))
    glyph.move(to: NSPoint(x: 512, y: 456))          // the arrow
    glyph.line(to: NSPoint(x: 512, y: 700))
    glyph.move(to: NSPoint(x: 432, y: 624))
    glyph.line(to: NSPoint(x: 512, y: 704))
    glyph.line(to: NSPoint(x: 592, y: 624))
    glyph.lineWidth = 42
    glyph.lineCapStyle = .round
    glyph.lineJoinStyle = .round
    bottom.setStroke()
    glyph.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try! draw(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try! draw(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", "AppIcon.icns"]
try! tool.run()
tool.waitUntilExit()
try? FileManager.default.removeItem(at: set)
