// Draws the app icon into an .iconset folder (make icon). Usage: make_icon <output.iconset>
// Original artwork made of simple shapes (no SF Symbols: Apple doesn't allow them in app icons).
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"

/// A participant silhouette (head + shoulders) centered at `c`, scaled by `k`.
func person(at c: CGPoint, scale k: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    let head = NSRect(x: c.x - 22 * k, y: c.y + 4 * k, width: 44 * k, height: 44 * k)
    path.appendOval(in: head)
    let body = NSBezierPath(roundedRect: NSRect(x: c.x - 40 * k, y: c.y - 52 * k, width: 80 * k, height: 50 * k),
                            xRadius: 26 * k, yRadius: 26 * k)
    path.append(body)
    return path
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024

    // Background (macOS icon grid: 824 pt rounded square inside a 1024 canvas), teal gradient
    let bgRect = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let bg = NSBezierPath(roundedRect: bgRect, xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.72, blue: 0.62, alpha: 1),
               ending: NSColor(srgbRed: 0.05, green: 0.31, blue: 0.36, alpha: 1))!.draw(in: bg, angle: -90)

    // Screen
    let screen = NSRect(x: 205 * s, y: 300 * s, width: 614 * s, height: 420 * s)
    let sp = NSBezierPath(roundedRect: screen, xRadius: 42 * s, yRadius: 42 * s)
    sp.lineWidth = 34 * s
    NSColor(white: 1, alpha: 0.92).setStroke()
    sp.stroke()
    // Stand
    let stand = NSBezierPath(roundedRect: NSRect(x: 432 * s, y: 222 * s, width: 160 * s, height: 30 * s), xRadius: 15 * s, yRadius: 15 * s)
    NSColor(white: 1, alpha: 0.92).setFill()
    stand.fill()

    // Picture-in-picture window at the top right, showing two call participants
    let pip = NSRect(x: 486 * s, y: 478 * s, width: 284 * s, height: 196 * s)
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 24 * s
    shadow.shadowOffset = NSSize(width: 0, height: -8 * s)
    shadow.shadowColor = NSColor(white: 0, alpha: 0.35)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSColor.white.setFill()
    NSBezierPath(roundedRect: pip, xRadius: 30 * s, yRadius: 30 * s).fill()
    NSGraphicsContext.restoreGraphicsState()

    let teal = NSColor(srgbRed: 0.07, green: 0.45, blue: 0.47, alpha: 1)
    teal.setFill()
    person(at: CGPoint(x: pip.minX + pip.width * 0.31, y: pip.midY - 4 * s), scale: s).fill()
    NSColor(srgbRed: 0.16, green: 0.66, blue: 0.58, alpha: 1).setFill()
    person(at: CGPoint(x: pip.minX + pip.width * 0.69, y: pip.midY - 4 * s), scale: s).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in sizes {
    try! render(px).write(to: URL(fileURLWithPath: outDir).appendingPathComponent("\(name).png"))
}
print("icon: \(outDir)")
