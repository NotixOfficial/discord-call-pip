import AppKit
import ApplicationServices
import os

/// Parking and bar-measurement events, readable in the unified log (numbers only, no names):
/// log stream --predicate 'subsystem == "com.dragangavric.discordpip"'
let parkingLog = Logger(subsystem: "com.dragangavric.discordpip", category: "parking")

/// Other apps' windows via the Accessibility API (requires the "Accessibility" permission in Privacy & Security).
@MainActor
enum AXWindows {
    /// Permission for the whole Mac ("Control Your Entire Mac and All Apps").
    static var isTrusted: Bool { AXIsProcessTrusted() }

    private static var probeCache: [pid_t: (ok: Bool, at: Date)] = [:]

    /// Whether Discord PiP may control the app `pid`. On macOS 27 the permission can be limited to selected
    /// apps (Privacy & Security → System & App Protection Override → Discord), so AXIsProcessTrusted()
    /// can be false even though AX calls to Discord work: in that case we check with a real call.
    static func canControl(pid: pid_t) -> Bool {
        // The single gate for every Accessibility action: never touch apps other than Discord.
        guard WindowScanner.isPermittedOwner(pid) else { return false }
        if AXIsProcessTrusted() { return true }
        if let c = probeCache[pid], Date().timeIntervalSince(c.at) < 3 { return c.ok }
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &v)
        // Only apiDisabled means "no permission"; other errors (Discord busy, timeout) are transient: go ahead and try.
        guard err == .apiDisabled || err == .success || err == .noValue else { return true }
        let ok = err != .apiDisabled
        probeCache[pid] = (ok, Date())
        return ok
    }

    /// The longest any app may take to answer an Accessibility call (the default is ~6 s,
    /// so a Discord stall would freeze the PiP). Called once at launch.
    static func limitMessagingTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }

    /// Shows the system dialog that leads to Privacy & Security → Accessibility (only if the permission is missing).
    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// macOS 27: "System & App Protection Override" (formerly "Accessibility").
    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func attr<T>(_ e: AXUIElement, _ name: String, as: T.Type) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    /// The AX window for the given CGWindowID. AX only sees windows on the desktops currently shown.
    static func element(for w: SourceWindow) -> AXUIElement? {
        let app = AXUIElementCreateApplication(w.pid)
        guard let windows = attr(app, kAXWindowsAttribute, as: [AXUIElement].self) else { return nil }
        for e in windows {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(e, &id) == .success, id == w.id { return e }
        }
        // fallback: same title and frame (±2 pt)
        return windows.first { e in
            guard let f = frame(e) else { return false }
            let t = attr(e, kAXTitleAttribute, as: String.self) ?? ""
            return t == w.title && abs(f.minX - w.bounds.minX) <= 2 && abs(f.minY - w.bounds.minY) <= 2
                && abs(f.width - w.bounds.width) <= 2 && abs(f.height - w.bounds.height) <= 2
        }
    }

    /// Frame in global CG coordinates (origin at the top left), same as CGWindowList/SCWindow.
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let pv = attr(e, kAXPositionAttribute, as: AXValue.self),
              let sv = attr(e, kAXSizeAttribute, as: AXValue.self) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pv, .cgPoint, &p), AXValueGetValue(sv, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// Moves/resizes the window (size → position → size, like Rectangle does).
    @discardableResult
    static func setFrame(_ e: AXUIElement, pid: pid_t, _ r: CGRect) -> Bool {
        if attr(e, "AXFullScreen", as: Bool.self) == true { return false }
        let app = AXUIElementCreateApplication(pid)
        let eui = "AXEnhancedUserInterface" as CFString
        let hadEUI = attr(app, "AXEnhancedUserInterface", as: Bool.self) == true
        if hadEUI { AXUIElementSetAttributeValue(app, eui, kCFBooleanFalse) }
        defer { if hadEUI { AXUIElementSetAttributeValue(app, eui, kCFBooleanTrue) } }
        var origin = r.origin, size = r.size
        guard let pv = AXValueCreate(.cgPoint, &origin), let sv = AXValueCreate(.cgSize, &size) else { return false }
        _ = AXUIElementSetAttributeValue(e, kAXSizeAttribute as CFString, sv)
        let ok = AXUIElementSetAttributeValue(e, kAXPositionAttribute as CFString, pv) == .success
        _ = AXUIElementSetAttributeValue(e, kAXSizeAttribute as CFString, sv)
        return ok
    }
}

/// Displays in global CG coordinates.
enum Displays {
    static func all() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &n) == .success else { return [] }
        return ids.prefix(Int(n)).map { ($0, CGDisplayBounds($0)) }
    }

    /// The display that holds the largest part of the rectangle (CG coordinates).
    static func best(for r: CGRect, among list: [(id: CGDirectDisplayID, bounds: CGRect)]) -> CGDirectDisplayID? {
        var bestID: CGDirectDisplayID?
        var bestArea: CGFloat = 0
        for d in list {
            let i = d.bounds.intersection(r)
            let a = i.isNull ? 0 : i.width * i.height
            if a > bestArea { bestArea = a; bestID = d.id }
        }
        return bestID
    }
}

/// Parks the Discord pop-out at the outer edge of a display so that only a thin sliver stays visible:
/// macOS then still considers it visible, so Discord keeps rendering it, and ScreenCaptureKit captures the whole window.
/// Moving it back on screen is retried until it succeeds (AX can't see windows on a desktop that isn't shown),
/// and if it still fails at quit, it is finished on the next launch.
@MainActor
final class PopoutParker {
    /// How many pt of the pop-out window stay on screen.
    static let sliver: CGFloat = 3
    private static let pendingKey = "pendingRestores"

    private struct Record {
        let id: CGWindowID
        let pid: pid_t
        /// Where the window was before it was parked (CG coordinates).
        let original: CGRect
    }

    /// The currently parked window and the frame it was parked in.
    private var parked: (record: Record, frame: CGRect)?
    /// Windows to move back on screen as soon as AX can see them; keepOut = don't park again after restoring.
    private var pending: [CGWindowID: (record: Record, keepOut: Bool)] = [:]
    /// Windows the user pulled out themselves (or asked to restore): don't park them on our own.
    private var tookOut = Set<CGWindowID>()
    /// The parked window's frame seen in the previous round (re-park only once it settles).
    private var lastSeenMoved: CGRect?
    /// The size we last requested for the parked window (so we don't keep repeating it if Discord doesn't accept it).
    private var appliedPreferred: CGSize?
    private var askedForTrust = false
    private(set) var lastProblem: String?

    var isParked: Bool { parked != nil }
    var hasPendingRestore: Bool { !pending.isEmpty }

    func parkedWindowID() -> CGWindowID? { parked?.record.id }

    init() {
        loadPending()
    }

    /// Called every second while a pop-out exists. `preferredSize`: the size to stretch the parked window to
    /// (e.g. taller, so Discord's bars fall onto the black borders), nil = keep the size.
    func update(popout: SourceWindow, allWindows: [SourceWindow], pipDisplay: CGDirectDisplayID?, preferredUUID: String,
                preferredSize: CGSize? = nil) {
        if tookOut.contains(popout.id) { return }
        if let p = pending[popout.id], p.keepOut { return } // waiting to be moved back on screen

        if let current = parked, current.record.id == popout.id {
            let moved = abs(popout.bounds.minX - current.frame.minX) > 6 || abs(popout.bounds.minY - current.frame.minY) > 6
            guard moved else {
                lastSeenMoved = nil
                // New preferred size (e.g. Discord's bars were just measured): park again at that size.
                if let ps = preferredSize, !Self.same(ps, appliedPreferred) {
                    let record = current.record
                    parked = nil
                    park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID,
                         original: record.original, size: ps)
                }
                return
            }
            if NSEvent.pressedMouseButtons & 1 != 0 { return } // the user is dragging the window right now
            if visibleFraction(of: popout.bounds) > 0.5 {
                // the user pulled it onto the screen: leave it there
                parked = nil
                tookOut.insert(popout.id)
                return
            }
            // e.g. macOS moved it after a display change: park it again once the position settles
            if lastSeenMoved != popout.bounds { lastSeenMoved = popout.bounds; return }
            lastSeenMoved = nil
            let record = current.record
            parked = nil
            park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID, original: record.original,
                 size: preferredSize)
            return
        }
        // New pop-out: first move the previously parked (other) window back on screen.
        if parked != nil { unpark() }
        park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID, original: nil, size: preferredSize)
    }

    /// Small differences aren't worth a move (Discord may round the size, and the bar measurement can "drift" by a few pt).
    private static func same(_ a: CGSize, _ b: CGSize?) -> Bool {
        guard let b else { return false }
        return abs(a.width - b.width) <= 12 && abs(a.height - b.height) <= 12
    }

    /// Manual "park the pop-out now" (also after a restore, or after the user pulled it out).
    func forcePark(popout: SourceWindow, allWindows: [SourceWindow], pipDisplay: CGDirectDisplayID?, preferredUUID: String,
                   preferredSize: CGSize? = nil) {
        tookOut.remove(popout.id)
        var original: CGRect?
        if let current = parked {
            if current.record.id == popout.id { original = current.record.original; parked = nil } else { unpark() }
        }
        park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID, original: original,
             size: preferredSize)
    }

    /// Moves the parked pop-out back to where it was. If that isn't possible right now (e.g. its desktop isn't shown),
    /// it is retried every round. `keepOut`: the user asked for it, so don't park it again on our own afterwards.
    func unpark(keepOut: Bool = false) {
        guard let current = parked else { return }
        parked = nil
        lastSeenMoved = nil
        let record = current.record
        if keepOut { tookOut.insert(record.id) }
        if tryRestore(record) { return }
        if WindowScanner.bounds(of: record.id) != nil {
            pending[record.id] = (record, keepOut)
        }
    }

    /// Tries to restore all waiting windows (AppDelegate calls it every few seconds and after desktop changes, even while
    /// the PiP is off).
    func retryPendingRestores() {
        guard !pending.isEmpty else { return }
        for (id, entry) in pending {
            if WindowScanner.bounds(of: id) == nil || tryRestore(entry.record) { pending[id] = nil }
        }
    }

    /// Forgets windows that no longer exist.
    func forgetMissing() {
        if let p = parked, WindowScanner.bounds(of: p.record.id) == nil { parked = nil }
        for id in pending.keys where WindowScanner.bounds(of: id) == nil { pending[id] = nil }
        tookOut = tookOut.filter { WindowScanner.bounds(of: $0) != nil }
    }

    /// On quit: saves whatever couldn't be restored, so it gets restored on the next launch (if the window still exists).
    func savePendingForNextLaunch() {
        let list: [[String: Double]] = pending.values.map { e in
            ["id": Double(e.record.id), "pid": Double(e.record.pid), "x": e.record.original.minX, "y": e.record.original.minY,
             "w": e.record.original.width, "h": e.record.original.height]
        }
        UserDefaults.standard.set(list, forKey: Self.pendingKey)
    }

    private func loadPending() {
        guard let list = UserDefaults.standard.array(forKey: Self.pendingKey) as? [[String: Double]] else { return }
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        for d in list {
            guard let id = d["id"], let pid = d["pid"], let x = d["x"], let y = d["y"], let w = d["w"], let h = d["h"] else { continue }
            let record = Record(id: CGWindowID(id), pid: pid_t(pid), original: CGRect(x: x, y: y, width: w, height: h))
            pending[record.id] = (record, false)
        }
    }

    private func tryRestore(_ r: Record) -> Bool {
        guard AXWindows.canControl(pid: r.pid), let current = WindowScanner.bounds(of: r.id) else { return false }
        let w = SourceWindow(id: r.id, pid: r.pid, appName: "", title: "", bounds: current, onScreen: true, layer: 0)
        guard let e = AXWindows.element(for: w) else { return false }
        // If the original position is no longer on any display, center the window on the main one.
        var target = r.original
        if Displays.best(for: target, among: Displays.all()) == nil,
           let main = Displays.all().first(where: { CGDisplayIsMain($0.id) != 0 }) ?? Displays.all().first {
            target.origin = CGPoint(x: main.bounds.midX - target.width / 2, y: main.bounds.midY - target.height / 2)
        }
        return AXWindows.setFrame(e, pid: r.pid, target)
    }

    // MARK: - Parking

    private func park(_ popout: SourceWindow, allWindows: [SourceWindow], pipDisplay: CGDirectDisplayID?,
                      preferredUUID: String, original: CGRect?, size: CGSize? = nil) {
        guard AXWindows.canControl(pid: popout.pid) else {
            if !askedForTrust {
                askedForTrust = true
                AXWindows.requestTrust()
            }
            lastProblem = L("Discord PiP needs permission to control Discord (System & App Protection Override).")
            return
        }
        guard popout.onScreen else {
            lastProblem = L("The pop-out isn't on a desktop that's currently shown; switch to it.")
            return
        }
        guard let e = AXWindows.element(for: popout) else {
            lastProblem = L("Can't find the pop-out window via the Accessibility API.")
            return
        }
        guard let (displayID, target) = chooseTarget(for: popout, size: size ?? popout.bounds.size, allWindows: allWindows,
                                                     displays: Displays.all(), pipDisplay: pipDisplay,
                                                     preferredUUID: preferredUUID) else {
            lastProblem = L("No display has a free outer edge.")
            return
        }
        // Original position: passed in, or from a failed restore, or the current one. If the window is already almost
        // off-screen (e.g. parked before the app was restarted), "restore" it to the center of the main display instead of the edge.
        var restoreTo = original ?? pending[popout.id]?.record.original ?? popout.bounds
        pending[popout.id] = nil
        if original == nil, visibleFraction(of: restoreTo) < 0.5,
           let main = Displays.all().first(where: { CGDisplayIsMain($0.id) != 0 }) {
            restoreTo = CGRect(x: main.bounds.midX - popout.bounds.width / 2, y: main.bounds.midY - popout.bounds.height / 2,
                               width: popout.bounds.width, height: popout.bounds.height)
        }
        AXWindows.setFrame(e, pid: popout.pid, target)
        let actual = AXWindows.frame(e) ?? target
        parkingLog.notice("""
            pop-out \(popout.id, privacy: .public) parked on display \(displayID, privacy: .public): \
            was \(NSStringFromRect(popout.bounds), privacy: .public), requested \(NSStringFromRect(target), privacy: .public), \
            got \(NSStringFromRect(actual), privacy: .public)
            """)
        parked = (Record(id: popout.id, pid: popout.pid, original: restoreTo), actual)
        appliedPreferred = size
        lastSeenMoved = nil
        lastProblem = visibleFraction(of: actual) > 0.2 ? L("macOS didn't allow the pop-out to be parked all the way.") : nil
    }

    /// Picks the display and frame: first the display of Discord's main window or of the pop-out (unless it's the PiP's
    /// display), then the other displays, and the PiP's display only last (that's where desktops change most often).
    private func chooseTarget(for popout: SourceWindow, size: CGSize, allWindows: [SourceWindow],
                              displays: [(id: CGDirectDisplayID, bounds: CGRect)],
                              pipDisplay: CGDirectDisplayID?, preferredUUID: String) -> (CGDirectDisplayID, CGRect)? {
        var order: [CGDirectDisplayID] = []
        func add(_ id: CGDirectDisplayID?) {
            if let id, !order.contains(id), displays.contains(where: { $0.id == id }) { order.append(id) }
        }
        if !preferredUUID.isEmpty, let s = NSScreen.screen(withUUID: preferredUUID) { add(s.displayID) }
        let mainWindow = allWindows.filter { WindowScanner.looksLikeMainWindow($0) && $0.pid == popout.pid }.max { $0.area < $1.area }
        let candidates = [mainWindow.flatMap { Displays.best(for: $0.bounds, among: displays) },
                          Displays.best(for: popout.bounds, among: displays)]
        for c in candidates where c != pipDisplay { add(c) }
        for d in displays where d.id != pipDisplay { add(d.id) }
        add(pipDisplay)
        for id in order {
            guard let d = displays.first(where: { $0.id == id }) else { continue }
            let others = displays.filter { $0.id != id }.map(\.bounds)
            // no taller than the display (below the menu bar)
            let fitted = CGSize(width: size.width, height: min(size.height, d.bounds.height - 60))
            if let r = Self.edgeFrame(size: fitted, on: d.bounds, others: others) { return (id, r) }
        }
        return nil
    }

    /// A frame at the outer edge of display `d` (left, right or bottom) such that the off-screen part doesn't land on another display.
    static func edgeFrame(size: CGSize, on d: CGRect, others: [CGRect]) -> CGRect? {
        let w = size.width, h = size.height
        let topLimit = d.minY + 44 // below that display's menu bar
        let y = max(topLimit, min(d.midY - h / 2, d.maxY - h))
        let x = max(d.minX, min(d.midX - w / 2, d.maxX - w))
        let candidates = [
            CGRect(x: d.minX - w + sliver, y: y, width: w, height: h), // left
            CGRect(x: d.maxX - sliver, y: y, width: w, height: h), // right
            CGRect(x: x, y: d.maxY - sliver, width: w, height: h), // bottom
        ]
        return candidates.first { c in
            let outside = c.insetBy(dx: 1, dy: 1)
            return others.allSatisfy { !$0.intersects(outside) }
        }
    }

    /// What fraction of the window is on some display (0…1).
    private func visibleFraction(of r: CGRect) -> CGFloat {
        guard r.width > 0, r.height > 0 else { return 0 }
        var area: CGFloat = 0
        for d in Displays.all() {
            let i = d.bounds.intersection(r)
            if !i.isNull { area += i.width * i.height }
        }
        return min(1, area / (r.width * r.height))
    }
}
