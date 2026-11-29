// Prints windows whose owner or title contains the given text: "id x y w h layer onscreen sharing=N | owner | title"
import CoreGraphics
import Foundation

let needle = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list {
    let owner = w[kCGWindowOwnerName as String] as? String ?? ""
    let title = w[kCGWindowName as String] as? String ?? ""
    guard owner.contains(needle) || title.contains(needle) else { continue }
    let b = CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary) ?? .zero
    let id = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
    let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
    let on = (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
    let sharing = (w[kCGWindowSharingState as String] as? NSNumber)?.intValue ?? -1
    print("\(id) \(Int(b.minX)) \(Int(b.minY)) \(Int(b.width)) \(Int(b.height)) \(layer) \(on ? 1 : 0) sharing=\(sharing) | \(owner) | \(title)")
}
