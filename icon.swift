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
    NSGradient(starting: NSColor(srgbRed: 0.45, green: 0.30, blue: 1.0, alpha: 1),
               ending: NSColor(srgbRed: 0.10, green: 0.62, blue: 1.0, alpha: 1))!.draw(in: tile, angle: 60)

    // A box with an arrow popping out of its corner.
    NSColor.white.setStroke()
    let box = NSBezierPath()
    box.move(to: NSPoint(x: 500, y: 690))
    box.line(to: NSPoint(x: 390, y: 690))
    box.appendArc(from: NSPoint(x: 270, y: 690), to: NSPoint(x: 270, y: 570), radius: 100)
    box.appendArc(from: NSPoint(x: 270, y: 270), to: NSPoint(x: 570, y: 270), radius: 100)
    box.appendArc(from: NSPoint(x: 690, y: 270), to: NSPoint(x: 690, y: 390), radius: 100)
    box.line(to: NSPoint(x: 690, y: 500))
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 470, y: 470))
    arrow.line(to: NSPoint(x: 762, y: 762))
    arrow.move(to: NSPoint(x: 600, y: 770))
    arrow.line(to: NSPoint(x: 770, y: 770))
    arrow.line(to: NSPoint(x: 770, y: 600))
    for path in [box, arrow] {
        path.lineWidth = 78
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }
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
