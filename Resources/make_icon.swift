// Draws the app icon. Usage: swift make_icon.swift output.iconset
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func draw() {
    // 1024-point canvas
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.42, blue: 0.62, alpha: 1),
               ending: NSColor(srgbRed: 0.20, green: 0.70, blue: 0.72, alpha: 1))!.draw(in: tile, angle: 90)
    let photo = NSBezierPath(roundedRect: NSRect(x: 230, y: 290, width: 564, height: 444), xRadius: 48, yRadius: 48)
    NSColor.white.setFill()
    photo.fill()
    NSGraphicsContext.saveGraphicsState()
    photo.addClip()
    NSColor(srgbRed: 0.98, green: 0.72, blue: 0.22, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 590, y: 560, width: 110, height: 110)).fill()
    NSColor(srgbRed: 0.12, green: 0.46, blue: 0.62, alpha: 1).setFill()
    let hills = NSBezierPath()
    hills.move(to: NSPoint(x: 200, y: 290))
    for p in [(410, 590), (540, 420), (620, 500), (840, 290)] { hills.line(to: NSPoint(x: p.0, y: p.1)) }
    hills.close()
    hills.fill()
    NSGraphicsContext.restoreGraphicsState()
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current!.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        draw()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
