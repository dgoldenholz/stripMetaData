// Draws the installer window background. Usage: swift make_dmg_background.swift output_folder
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let size = NSSize(width: 560, height: 360)

func draw() {
    // Points, origin at the bottom left. make_dmg.sh centers the icons 190 points up.
    NSGradient(starting: NSColor(srgbRed: 0.86, green: 0.94, blue: 0.95, alpha: 1),
               ending: NSColor(srgbRed: 0.97, green: 0.99, blue: 0.99, alpha: 1))!
        .draw(in: NSRect(origin: .zero, size: size), angle: 90)

    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 236, y: 190))
    arrow.line(to: NSPoint(x: 322, y: 190))
    arrow.move(to: NSPoint(x: 298, y: 214))
    arrow.line(to: NSPoint(x: 322, y: 190))
    arrow.line(to: NSPoint(x: 298, y: 166))
    arrow.lineWidth = 10
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    NSColor(srgbRed: 0.12, green: 0.46, blue: 0.62, alpha: 1).setStroke()
    arrow.stroke()

    let text = NSAttributedString(string: "Drag the app into the Applications folder", attributes: [
        .font: NSFont.systemFont(ofSize: 17, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.10, green: 0.30, blue: 0.40, alpha: 1),
    ])
    text.draw(at: NSPoint(x: (size.width - text.size().width) / 2, y: 50))
}

for (scale, name) in [(1, "background.png"), (2, "background@2x.png")] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size // records 72 or 144 dpi, which tiffutil needs
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
}
