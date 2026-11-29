import AppKit

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Stable display identifier (survives restarts, unlike CGDirectDisplayID).
    var uuidString: String? {
        guard let id = displayID, let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// The screen with the menu bar (first in NSScreen.screens).
    static var primary: NSScreen? { screens.first }

    static func screen(withUUID uuid: String) -> NSScreen? {
        guard !uuid.isEmpty else { return nil }
        return screens.first { $0.uuidString == uuid }
    }
}

enum ScreenNames {
    /// Human-readable screen names: "Main", "Left", "Right", "Top", "Bottom" (+ a number if there are several
    /// of the same kind), followed by the display's own name. The main screen gets an empty UUID.
    static func all() -> [(uuid: String, label: String)] {
        let screens = NSScreen.screens
        guard let main = screens.first else { return [] }
        var counts: [String: Int] = [:]
        var result: [(String, String)] = []
        for (i, s) in screens.enumerated() {
            var base: String
            if i == 0 {
                base = L("Main screen (with menu bar)")
            } else {
                let dx = s.frame.midX - main.frame.midX
                let dy = s.frame.midY - main.frame.midY
                if abs(dx) >= abs(dy) { base = dx < 0 ? L("Left screen") : L("Right screen") }
                else { base = dy > 0 ? L("Top screen") : L("Bottom screen") }
            }
            counts[base, default: 0] += 1
            if counts[base]! > 1 { base += " \(counts[base]!)" }
            let name = s.localizedName
            if !name.isEmpty, !name.hasPrefix("Unknown") { base += " – \(name)" }
            result.append((i == 0 ? "" : (s.uuidString ?? ""), base))
        }
        return result
    }
}
