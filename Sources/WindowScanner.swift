import AppKit
import CoreGraphics

/// A window that can be the image source (the Discord pop-out or, when picked manually, any Discord window).
struct SourceWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    /// Frame in CG coordinates (origin at the top left of the main display), in pt.
    let bounds: CGRect
    let onScreen: Bool
    /// Window level (0 = normal, 3 = "Stay On Top" in Discord).
    let layer: Int

    var area: CGFloat { bounds.width * bounds.height }

    var menuLabel: String {
        let t = title.isEmpty ? L("(untitled)") : title
        return "\(t) – \(Int(bounds.width))×\(Int(bounds.height))"
    }
}

enum WindowScanner {
    static let discordBundleIDs: Set<String> = [
        "com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary", "com.hnc.DiscordDevelopment",
    ]

    /// Testing only: makes a window of any app whose title contains this text acceptable as a source. Honored only
    /// in the separate test build (bundle identifier ending in ".e2e", see tests/e2e.sh), so the real app never
    /// captures or controls non-Discord windows, whatever is written into its preferences.
    static var debugTitle: String? {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".e2e") == true,
              let t = UserDefaults.standard.string(forKey: "debugSourceTitle"), !t.isEmpty else { return nil }
        return t
    }

    /// Whether the app with this pid may be captured and controlled: Discord only (plus any app in the test build).
    static func isPermittedOwner(_ pid: pid_t) -> Bool {
        if debugTitle != nil { return true }
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return discordBundleIDs.contains(bundle)
    }

    static func discordPIDs() -> Set<pid_t> {
        var pids = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications {
            if let b = app.bundleIdentifier, discordBundleIDs.contains(b) { pids.insert(app.processIdentifier) }
        }
        return pids
    }

    /// All "real" Discord windows (normal window layers, reasonable size), including those on other Spaces.
    /// Window titles are visible only with the Screen Recording permission.
    static func scan() -> [SourceWindow] {
        let pids = discordPIDs()
        let debug = debugTitle
        if pids.isEmpty && debug == nil { return [] }
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var result: [SourceWindow] = []
        for info in list {
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pidNum.int32Value
            if pid == ownPID { continue }
            let isDiscord = pids.contains(pid)
            guard isDiscord || debug != nil else { continue } // other apps' window titles are never read
            let title = info[kCGWindowName as String] as? String ?? ""
            let isDebug = debug.map { !title.isEmpty && title.localizedCaseInsensitiveContains($0) } ?? false
            guard isDiscord || isDebug else { continue }
            // 0 = normal window, 3 = Discord "Stay On Top" (Electron .floating); the rest are system layers.
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard (0...8).contains(layer) else { continue }
            guard let idNum = info[kCGWindowNumber as String] as? NSNumber,
                  let bd = info[kCGWindowBounds as String],
                  let bounds = CGRect(dictionaryRepresentation: bd as! CFDictionary) else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha > 0.01, bounds.width >= 160, bounds.height >= 100 else { continue }
            result.append(SourceWindow(
                id: CGWindowID(idNum.uint32Value),
                pid: pid,
                appName: info[kCGWindowOwnerName as String] as? String ?? "",
                title: title,
                bounds: bounds,
                onScreen: (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
                layer: layer
            ))
        }
        return result
    }

    /// Current frame of a single window (nil if it no longer exists).
    static func bounds(of id: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }),
              let bd = info[kCGWindowBounds as String] else { return nil }
        return CGRect(dictionaryRepresentation: bd as! CFDictionary)
    }

    /// Rough estimate of whether the on-screen part of the window is completely covered by opaque windows above
    /// it (Discord then stops rendering it). Only looks at normal and floating windows of other apps.
    static func isCovered(_ id: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var above: [CGRect] = []
        var target: CGRect?
        for info in list { // from topmost to bottommost
            guard let idNum = info[kCGWindowNumber as String] as? NSNumber,
                  let bd = info[kCGWindowBounds as String],
                  let b = CGRect(dictionaryRepresentation: bd as! CFDictionary) else { continue }
            if CGWindowID(idNum.uint32Value) == id { target = b; break }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard (0...8).contains(layer), alpha >= 0.99, pid != ownPID else { continue }
            above.append(b)
        }
        guard let target else { return false } // not on screen: that is checked separately
        let visible = Displays.all().map { $0.bounds.intersection(target) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        guard !visible.isEmpty else { return true }
        for r in visible {
            for fx in [0.05, 0.5, 0.95] {
                for fy in [0.05, 0.5, 0.95] {
                    let p = CGPoint(x: r.minX + r.width * fx, y: r.minY + r.height * fy)
                    if !above.contains(where: { $0.contains(p) }) { return false }
                }
            }
        }
        return true
    }

    /// Discord's main window is titled "<channel or message> - Discord" (or just "Discord").
    static func looksLikeMainWindow(_ w: SourceWindow) -> Bool {
        w.title == "Discord" || w.title.hasSuffix(" - Discord") || w.title.hasSuffix(" | Discord")
    }

    /// Picks the call pop-out window among the Discord windows.
    static func pickPopout(_ windows: [SourceWindow]) -> SourceWindow? {
        if let debug = debugTitle {
            return windows.first { $0.title.localizedCaseInsensitiveContains(debug) }
        }
        let titled = windows.filter { !$0.title.isEmpty }
        let notPopouts: Set<String> = ["Discord Updater", "Discord Crash Reporter"]
        let popouts = titled.filter { w in
            !looksLikeMainWindow(w) && !notPopouts.contains(w.title) && !w.title.hasPrefix("Developer Tools")
        }
        // If there are several (e.g. a call pop-out and a stream pop-out), take the largest.
        return popouts.max { $0.area < $1.area }
    }
}
