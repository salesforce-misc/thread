import AppKit

/// White disk-image background, drawn at 2x.
/// The heading sits above the icons. The arrow sits between them.
let points = NSSize(width: 620, height: 460)
let scale: CGFloat = 2
let pixels = NSSize(width: points.width * scale, height: points.height * scale)

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(pixels.width),
    pixelsHigh: Int(pixels.height),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("could not make image\n", stderr)
    exit(1)
}
rep.size = points

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

NSColor.white.setFill()
NSRect(origin: .zero, size: points).fill()

let ink = NSColor(red: 0.11, green: 0.16, blue: 0.29, alpha: 1)
ink.setStroke()
ink.setFill()

// Icons are placed at Finder y = 280. AppKit's origin is the bottom.
let arrowY: CGFloat = points.height - 280
let shaft = NSBezierPath()
shaft.lineWidth = 5
shaft.lineCapStyle = .round
shaft.move(to: NSPoint(x: 268, y: arrowY))
shaft.line(to: NSPoint(x: 342, y: arrowY))
shaft.stroke()

let head = NSBezierPath()
head.move(to: NSPoint(x: 332, y: arrowY + 11))
head.line(to: NSPoint(x: 352, y: arrowY))
head.line(to: NSPoint(x: 332, y: arrowY - 11))
head.close()
head.fill()

let font = NSFont.systemFont(ofSize: 26, weight: .bold)
let paragraph = NSMutableParagraphStyle()
paragraph.alignment = .center
let attrs: [NSAttributedString.Key: Any] = [
    .font: font,
    .foregroundColor: ink,
    .paragraphStyle: paragraph,
]
let title = "Drag Thread into your\nApplications folder" as NSString
let textRect = NSRect(x: 40, y: 340, width: points.width - 80, height: 80)
title.draw(in: textRect, withAttributes: attrs)

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fputs("could not encode png\n", stderr)
    exit(1)
}

let out = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "assets/dmg-background.png"
try png.write(to: URL(fileURLWithPath: out))
