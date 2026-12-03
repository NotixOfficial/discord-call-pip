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

    // MARK: - Discord's processes

    /// Discord's pids, cached. Walking NSWorkspace.runningApplications and reading every bundleIdentifier costs a
    /// synchronous call to launchservicesd per running app (~5 ms per second with ~130 apps, plus as much in
    /// launchservicesd), so the pids are looked up again only after an app launches or quits, and at least every 30 s.
    private static var cachedPIDs: Set<pid_t>?
    private static var cachedPIDsAt = Date.distantPast
    private static var launchObservers: [NSObjectProtocol] = []

    static func discordPIDs() -> Set<pid_t> {
        if launchObservers.isEmpty {
            let nc = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
                launchObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { _ in cachedPIDs = nil })
            }
        }
        if let cached = cachedPIDs, Date().timeIntervalSince(cachedPIDsAt) < 30 { return cached }
        var pids = Set<pid_t>()
        for bundleID in discordBundleIDs {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
                pids.insert(app.processIdentifier)
            }
        }
        cachedPIDs = pids
        cachedPIDsAt = Date()
        return pids
    }

    // MARK: - Windows

    /// Owner pid of every window seen in the previous scan. A window's owner never changes and window IDs aren't
    /// reused, so other apps' windows are described only once, when they appear.
    private static var ownerOfWindow: [CGWindowID: pid_t] = [:]

    /// All "real" Discord windows (normal window layers, reasonable size), including those on other Spaces.
    /// Window titles are visible only with the Screen Recording permission.
    /// `keeping`: windows listed whatever their size (e.g. the parked pop-out, whose Mission Control thumbnail can be tiny).
    static func scan(keeping: Set<CGWindowID> = []) -> [SourceWindow] {
        scan(ownerPIDs: discordPIDs(), debug: debugTitle, keeping: keeping)
    }

    /// `ownerPIDs`: the apps whose windows are candidates. `debug`: test build only, any window whose title contains it.
    /// Instead of describing all ~350 windows every second (CGWindowListCopyWindowInfo: ~8 ms of WindowServer time and
    /// ~2 ms here), lists only the window IDs and describes the new windows plus the candidates' windows.
    static func scan(ownerPIDs pids: Set<pid_t>, debug: String?, keeping: Set<CGWindowID> = []) -> [SourceWindow] {
        if pids.isEmpty && debug == nil { ownerOfWindow.removeAll(); return [] }
        guard let idList = DPWindowListCopyIDs([.optionAll, .excludeDesktopElements]) else { return [] }
        let count = CFArrayGetCount(idList)
        var owners: [CGWindowID: pid_t] = [:]
        owners.reserveCapacity(count)
        var toDescribe: [CGWindowID] = []
        for i in 0..<count {
            let id = DPWindowListIDAtIndex(idList, i)
            if let pid = ownerOfWindow[id] {
                owners[id] = pid
                // A candidate's frame, title or desktop can change, so its windows are described every time. In the test
                // build any window can match by title (which can change), so all of them are.
                if pids.contains(pid) || debug != nil { toDescribe.append(id) }
            } else {
                toDescribe.append(id) // new window
            }
        }
        var result: [SourceWindow] = []
        let described: CFArray? = toDescribe.isEmpty ? nil
            : toDescribe.withUnsafeBufferPointer { DPWindowListCopyDescriptions($0.baseAddress!, $0.count) }
        if let descriptions = described as NSArray? {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            for case let info as NSDictionary in descriptions { // same order as toDescribe (front to back)
                guard let pidNum = info.object(forKey: kCGWindowOwnerPID) as? NSNumber,
                      let idNum = info.object(forKey: kCGWindowNumber) as? NSNumber else { continue }
                let pid = pidNum.int32Value
                owners[CGWindowID(idNum.uint32Value)] = pid
                if pid == ownPID { continue }
                if let w = sourceWindow(info, pid: pid, isCandidate: pids.contains(pid), debug: debug, keeping: keeping) {
                    result.append(w)
                }
            }
        }
        ownerOfWindow = owners
        return result
    }

    /// A window description → SourceWindow, if it's acceptable as a source.
    private static func sourceWindow(_ info: NSDictionary, pid: pid_t, isCandidate: Bool, debug: String?,
                                     keeping: Set<CGWindowID>) -> SourceWindow? {
        guard isCandidate || debug != nil else { return nil } // other apps' window titles are never read
        let title = info.object(forKey: kCGWindowName) as? String ?? ""
        let isDebug = debug.map { !title.isEmpty && title.localizedCaseInsensitiveContains($0) } ?? false
        guard isCandidate || isDebug else { return nil }
        // 0 = normal window, 3 = Discord "Stay On Top" (Electron .floating); the rest are system layers.
        let layer = (info.object(forKey: kCGWindowLayer) as? NSNumber)?.intValue ?? -1
        guard (0...8).contains(layer) else { return nil }
        guard let idNum = info.object(forKey: kCGWindowNumber) as? NSNumber,
              let bd = info.object(forKey: kCGWindowBounds),
              let bounds = CGRect(dictionaryRepresentation: bd as! CFDictionary) else { return nil }
        let alpha = (info.object(forKey: kCGWindowAlpha) as? NSNumber)?.doubleValue ?? 1
        let id = CGWindowID(idNum.uint32Value)
        guard alpha > 0.01, bounds.width >= 160 && bounds.height >= 100 || keeping.contains(id) else { return nil }
        return SourceWindow(
            id: id,
            pid: pid,
            appName: info.object(forKey: kCGWindowOwnerName) as? String ?? "",
            title: title,
            bounds: bounds,
            onScreen: (info.object(forKey: kCGWindowIsOnscreen) as? NSNumber)?.boolValue ?? false,
            layer: layer
        )
    }

    /// Current frame of a single window (nil if it no longer exists).
    static func bounds(of id: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as NSArray? else { return nil }
        for case let info as NSDictionary in list {
            guard (info.object(forKey: kCGWindowNumber) as? NSNumber)?.uint32Value == id,
                  let bd = info.object(forKey: kCGWindowBounds) else { continue }
            return CGRect(dictionaryRepresentation: bd as! CFDictionary)
        }
        return nil
    }

    /// Whether the window is on a desktop that is currently shown (and not minimized or hidden).
    static func isOnScreen(_ id: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as NSArray? else { return false }
        for case let info as NSDictionary in list where (info.object(forKey: kCGWindowNumber) as? NSNumber)?.uint32Value == id {
            return (info.object(forKey: kCGWindowIsOnscreen) as? NSNumber)?.boolValue ?? false
        }
        return false
    }

    /// Rough estimate of whether the on-screen part of the window is completely covered by opaque windows above
    /// it (Discord then stops rendering it). Only looks at normal and floating windows of other apps.
    static func isCovered(_ id: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as NSArray? else {
            return false
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var above: [CGRect] = []
        var target: CGRect?
        for case let info as NSDictionary in list { // from topmost to bottommost
            guard let idNum = info.object(forKey: kCGWindowNumber) as? NSNumber,
                  let bd = info.object(forKey: kCGWindowBounds),
                  let b = CGRect(dictionaryRepresentation: bd as! CFDictionary) else { continue }
            if CGWindowID(idNum.uint32Value) == id { target = b; break }
            let layer = (info.object(forKey: kCGWindowLayer) as? NSNumber)?.intValue ?? -1
            let alpha = (info.object(forKey: kCGWindowAlpha) as? NSNumber)?.doubleValue ?? 1
            let pid = (info.object(forKey: kCGWindowOwnerPID) as? NSNumber)?.int32Value ?? 0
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
    /// `parkedSizes`: windows that count at (at least) another size than their own: the parked one, which Mission Control
    /// shows as a smaller thumbnail (another pop-out mustn't win meanwhile). See PopoutParker.parkedSizes(of:).
    static func pickPopout(_ windows: [SourceWindow], parkedSizes: [CGWindowID: CGSize] = [:]) -> SourceWindow? {
        if let debug = debugTitle { // the test's "main window" is titled "<debug title> - Discord"
            return windows.first { $0.title.localizedCaseInsensitiveContains(debug) && !looksLikeMainWindow($0) }
        }
        let titled = windows.filter { !$0.title.isEmpty }
        let notPopouts: Set<String> = ["Discord Updater", "Discord Crash Reporter"]
        let popouts = titled.filter { w in
            !looksLikeMainWindow(w) && !notPopouts.contains(w.title) && !w.title.hasPrefix("Developer Tools")
        }
        // If there are several (e.g. a call pop-out and a stream pop-out), take the largest.
        func area(_ w: SourceWindow) -> CGFloat {
            guard let parked = parkedSizes[w.id] else { return w.area }
            return max(w.area, parked.width * parked.height)
        }
        return popouts.max { area($0) < area($1) }
    }
}
