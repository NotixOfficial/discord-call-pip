// Test source for the e2e test: a borderless window with a known pattern.
// Red bar at the top (30 pt), green at the bottom (30 pt), blue on the left (20 pt), yellow on the right (20 pt),
// dark gray middle with a moving white square (so there are always new frames).
// Usage: test_source <seconds> <title> [x y]   (x,y = bottom-left corner in Cocoa coordinates)
import AppKit

let args = CommandLine.arguments
let seconds = args.count > 1 ? Double(args[1]) ?? 20 : 20
let title = args.count > 2 ? args[2] : "PiP Test Source"

final class PatternView: NSView {
    var t: CGFloat = 0
    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSColor(srgbRed: 0.25, green: 0.25, blue: 0.25, alpha: 1).setFill(); b.fill()
        NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill(); NSRect(x: 0, y: b.height - 30, width: b.width, height: 30).fill()
        NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: b.width, height: 30).fill()
        NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1).setFill(); NSRect(x: 0, y: 30, width: 20, height: b.height - 60).fill()
        NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 1).setFill(); NSRect(x: b.width - 20, y: 30, width: 20, height: b.height - 60).fill()
        NSColor.white.setFill()
        let travel = max(1, b.width - 160)
        NSRect(x: 60 + t.truncatingRemainder(dividingBy: travel), y: b.height * 0.7, width: 30, height: 30).fill()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let screen = NSScreen.screens[0]
let vf = screen.visibleFrame
var origin = NSPoint(x: vf.minX + 40, y: vf.minY + 40)
if args.count > 4, let x = Double(args[3]), let y = Double(args[4]) { origin = NSPoint(x: x, y: y) }
let win = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 480, height: 300)),
                   styleMask: [.borderless], backing: .buffered, defer: false)
win.title = title
let view = PatternView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
win.contentView = view
win.isReleasedWhenClosed = false
win.orderFrontRegardless()
let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { _ in
    MainActor.assumeIsolated { view.t += 4; view.needsDisplay = true }
}
RunLoop.main.add(timer, forMode: .common)
// Commands via stdin: "resize W H", "move X Y", "ontop", "normal", "quit"
DispatchQueue.global().async {
    while let line = readLine() {
        let p = line.split(separator: " ")
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if p.first == "resize", p.count == 3, let w = Double(p[1]), let h = Double(p[2]) {
                    var f = win.frame; f.size = NSSize(width: w, height: h); win.setFrame(f, display: true)
                } else if p.first == "move", p.count == 3, let x = Double(p[1]), let y = Double(p[2]) {
                    win.setFrameOrigin(NSPoint(x: x, y: y))
                } else if p.first == "ontop" { win.level = .floating      // like Discord's "Stay On Top" (layer 3)
                } else if p.first == "normal" { win.level = .normal
                } else if p.first == "quit" { exit(0) }
            }
        }
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exit(0) }
app.run()
