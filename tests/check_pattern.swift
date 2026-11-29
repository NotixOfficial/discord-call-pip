// Reads a PNG capture of the PiP window and prints the color at key points (top/bottom/left/right/center).
import AppKit

func classify(_ c: NSColor) -> String {
    guard let s = c.usingColorSpace(.sRGB) else { return "?" }
    let r = s.redComponent, g = s.greenComponent, b = s.blueComponent
    if r > 0.7 && g > 0.7 && b < 0.4 { return "yellow" }
    if r > 0.6 && g < 0.35 && b < 0.35 { return "red" }
    if g > 0.6 && r < 0.45 && b < 0.45 { return "green" }
    if b > 0.6 && r < 0.35 && g < 0.45 { return "blue" }
    if r > 0.85 && g > 0.85 && b > 0.85 { return "white" }
    if abs(r - g) < 0.08 && abs(g - b) < 0.08 && r > 0.12 && r < 0.45 { return "gray" }
    if r < 0.08 && g < 0.08 && b < 0.08 { return "black" }
    return String(format: "rgb(%.2f,%.2f,%.2f)", r, g, b)
}

let path = CommandLine.arguments[1]
guard let data = FileManager.default.contents(atPath: path), let rep = NSBitmapImageRep(data: data) else {
    print("cannot read \(path)"); exit(1)
}
let W = rep.pixelsWide, H = rep.pixelsHigh
func at(_ fx: Double, _ fy: Double) -> String { // fy: 0 = top
    let x = min(W - 1, max(0, Int(Double(W) * fx))), y = min(H - 1, max(0, Int(Double(H) * fy)))
    return rep.colorAt(x: x, y: y).map(classify) ?? "?"
}
print("size=\(W)x\(H) top=\(at(0.5, 0.03)) bottom=\(at(0.5, 0.97)) left=\(at(0.015, 0.5)) right=\(at(0.985, 0.5)) center=\(at(0.5, 0.45))")
