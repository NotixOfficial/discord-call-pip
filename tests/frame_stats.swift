// Compares two PNG captures of the PiP without showing their content: brightness, share of non-dark pixels and
// mean difference between the frames (> ~0.5 means the image is changing, i.e. the video is live).
import AppKit

func load(_ p: String) -> NSBitmapImageRep? {
    guard let d = FileManager.default.contents(atPath: p) else { return nil }
    return NSBitmapImageRep(data: d)
}
guard CommandLine.arguments.count > 2, let a = load(CommandLine.arguments[1]), let b = load(CommandLine.arguments[2]) else {
    print("usage: frame_stats a.png b.png"); exit(1)
}
let W = min(a.pixelsWide, b.pixelsWide), H = min(a.pixelsHigh, b.pixelsHigh)
var sum = 0.0, nonDark = 0, diff = 0.0, n = 0
for y in stride(from: 0, to: H, by: 4) {
    for x in stride(from: 0, to: W, by: 4) {
        guard let ca = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), let cb = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        let la = (ca.redComponent + ca.greenComponent + ca.blueComponent) / 3
        let lb = (cb.redComponent + cb.greenComponent + cb.blueComponent) / 3
        sum += la; if la > 0.08 { nonDark += 1 }
        diff += abs(la - lb) * 255
        n += 1
    }
}
print(String(format: "size=%dx%d brightness=%.2f nonDark=%.0f%% meanDiff=%.2f", W, H, sum / Double(n), 100 * Double(nonDark) / Double(n), diff / Double(n)))
