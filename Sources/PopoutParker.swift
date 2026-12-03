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

    /// ID of the app's focused (key) window; nil if there is none or AX can't see it (e.g. it's on another desktop).
    static func focusedWindowID(pid: pid_t) -> CGWindowID? {
        guard let w = elementAttr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute) else { return nil }
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(w, &id) == .success ? id : nil
    }

    /// Brings the window to the front with the keyboard focus, as choosing it in the app's Window menu does (AppKit
    /// lists the app's windows there). That also switches to the desktop the window is on and un-minimizes it,
    /// which AX alone can't do: AX doesn't see windows on desktops that aren't shown. Otherwise raises it via AX.
    @discardableResult
    static func showWindow(_ w: SourceWindow) -> Bool {
        if pressMenuItem(pid: w.pid, titled: w.title) {
            parkingLog.notice("window \(w.id, privacy: .public) shown via its Window menu item")
            return true
        }
        guard let e = element(for: w) else { return false }
        if attr(e, kAXMinimizedAttribute, as: Bool.self) == true {
            AXUIElementSetAttributeValue(e, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(e, kAXMainAttribute as CFString, kCFBooleanTrue)
        let ok = AXUIElementPerformAction(e, kAXRaiseAction as CFString) == .success
        parkingLog.notice("window \(w.id, privacy: .public) raised via AX: \(ok, privacy: .public)")
        return ok
    }

    /// Presses the first item with this exact title in the app's menu bar menus. Only the top level of each menu is
    /// searched: that's where the Window menu lists the windows, whatever the menu is called in the app's language.
    private static func pressMenuItem(pid: pid_t, titled title: String) -> Bool {
        guard !title.isEmpty, let bar = elementAttr(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else {
            return false
        }
        for barItem in children(bar) {
            for menu in children(barItem) {
                for item in children(menu) where attr(item, kAXTitleAttribute, as: String.self) == title {
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    private static func elementAttr(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        attr(e, kAXChildrenAttribute, as: [AXUIElement].self) ?? []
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

    /// What fraction of the rectangle (CG coordinates) is on some display (0…1).
    static func visibleFraction(of r: CGRect) -> CGFloat {
        guard r.width > 0, r.height > 0 else { return 0 }
        var area: CGFloat = 0
        for d in all() {
            let i = d.bounds.intersection(r)
            if !i.isNull { area += i.width * i.height }
        }
        return min(1, area / (r.width * r.height))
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
    /// Taken-out windows that were pulled onto the screen, with the frame they were parked in: one that comes back to
    /// that frame (whatever pulled it out put it back) is parked again. `thumbnail`: taken out while Mission Control
    /// showed it (see onScreenSince), so it still counts as shown by Mission Control while it looks like a thumbnail;
    /// one the user took out, then resized, is the user's.
    private var tookOutParked: [CGWindowID: (record: Record, frame: CGRect, thumbnail: Bool)] = [:]
    /// The parked window's frame seen in the previous round, when it wasn't the frame it was parked in (or was resized in
    /// place, see unsettledResize): acted on only once it settles (Mission Control's animation frames never last until the
    /// next round).
    private var lastSeenMoved: CGRect?
    /// The same for a taken-out window seen practically all off screen (see update).
    private var lastSeenOut: (id: CGWindowID, frame: CGRect)?
    /// Whether a window we parked was clearly Mission Control's thumbnail in the previous round (see watch), and whether
    /// one of Mission Control's closing frames may be shown in this one: they come so close to the window's frame that
    /// they don't count as clear thumbnails, so for one round, any thumbnail-like frame still means Mission Control.
    private var missionControlShownLastRound = false
    private var missionControlClosing = false
    /// Practically all off screen: less than this fraction of the window is on a display.
    static let offScreen: CGFloat = 0.2
    /// Since when the parked window has been shown on screen as a thumbnail of itself (nil = it isn't). Mission Control
    /// (and App Exposé) shows the parked pop-out like that while it's open, and the window list reports that frame (see
    /// looksLikeThumbnail); it goes back when Mission Control closes. So that counts as taken out only if it stays, and
    /// one that comes back to its parked frame later is parked again (tookOutParked). A window the user drags or resizes
    /// onto the screen is taken out at once.
    private var onScreenSince: Date?
    /// How long a parked window shown on screen as a thumbnail must stay there to count as taken out.
    static let takeOutDelay: TimeInterval = 10
    /// A requested re-park (Park the pop-out now, Parking screen) that couldn't be done yet, e.g. while the pop-out's
    /// desktop wasn't shown: retried every round until it works.
    private var reparkWanted = false
    /// A resize in place of the parked window that watch() took as its parked frame and that hasn't settled yet, and
    /// whether it calls for parking the window again (see watch): acted on only once the window has kept that frame for
    /// another round with the mouse up, as a moved one is (so is the preferred size, which follows the new width). The user
    /// may pull the pop-out out by its strip in several strokes, letting go of the button in between: parking it again
    /// after the first would take the strip away.
    private var unsettledResize: (id: CGWindowID, repark: Bool)?
    /// Whether the left mouse button was down when watch() ran, right after this round's scan. update() runs later in
    /// the same round (the bars may be measured in between) with the frames of that scan, so it doesn't park the window
    /// again from a frame of a drag even if the button has come up since (see update).
    private var mouseDownAtScan = false
    /// The size we last requested for the parked window (so we don't keep repeating it if Discord doesn't accept it).
    private var appliedPreferred: CGSize?
    private var askedForTrust = false
    private(set) var lastProblem: String?

    var isParked: Bool { parked != nil }
    var hasPendingRestore: Bool { !pending.isEmpty }

    func parkedWindowID() -> CGWindowID? { parked?.record.id }
    /// Whether the window is parked, or was taken out while Mission Control showed it and may still be (it goes back to the
    /// edge when Mission Control closes, and is parked again then): parking still handles it, whatever its layer.
    func parks(_ id: CGWindowID) -> Bool {
        parked?.record.id == id || tookOutParked[id]?.thumbnail == true
    }
    /// The parked window, or else one taken out while Mission Control showed it (it goes back to the edge when Mission
    /// Control closes, and is parked again only after that): its id and its owner.
    func parkedWindow() -> (id: CGWindowID, pid: pid_t)? {
        if let p = parked { return (p.record.id, p.record.pid) }
        return tookOutParked.first { $0.value.thumbnail }.map { ($0.key, $0.value.record.pid) }
    }

    /// Whether `r` looks like a thumbnail of a window we parked (still parked, or taken out since): Mission Control is
    /// open, or opening or closing.
    func looksShownByMissionControl(_ id: CGWindowID, at r: CGRect) -> Bool {
        let frame = parked.flatMap { $0.record.id == id ? $0.frame : nil } ?? tookOutParked[id]?.frame
        return frame.map { Self.looksLikeThumbnail(r, of: $0) } ?? false
    }

    /// The windows the scan lists whatever their size: the parked one and those taken out while Mission Control showed
    /// them (its thumbnails can be tiny).
    var watchedIDs: Set<CGWindowID> {
        var ids = Set(tookOutParked.filter { $0.value.thumbnail }.keys)
        if let p = parked { ids.insert(p.record.id) }
        return ids
    }

    /// The size each window counts as when the source is picked (at least its real size). A parked window counts at the
    /// size it was parked at, or at the size it had before it was parked if that was larger: parking can make it smaller
    /// (16:9 plus Discord's bars, or the display's height), and another pop-out mustn't win just because of that (the two
    /// would take turns every round), nor while Mission Control shows it smaller. So does one taken out while Mission
    /// Control showed it, while it's still shown like that or back at its parked frame (it's parked again then). Any
    /// other window counts at its real size.
    func parkedSizes(of windows: [SourceWindow]) -> [CGWindowID: CGSize] {
        var sizes: [CGWindowID: CGSize] = [:]
        for w in windows {
            if let p = parked, p.record.id == w.id {
                sizes[w.id] = Self.larger(p.frame.size, p.record.original.size)
            } else if let t = tookOutParked[w.id], t.thumbnail,
                      Self.near(w.bounds, t.frame) || Self.looksLikeThumbnail(w.bounds, of: t.frame) {
                sizes[w.id] = Self.larger(t.frame.size, t.record.original.size)
            }
        }
        return sizes
    }

    /// The larger of two sizes, by area.
    private static func larger(_ a: CGSize, _ b: CGSize) -> CGSize { a.width * a.height >= b.width * b.height ? a : b }

    /// The size the window is parked at, while it's shown as a thumbnail of itself (see looksLikeThumbnail): Mission
    /// Control's, whose content is the same window at that size. Also after it counted as taken out because Mission
    /// Control stayed open (see onScreenSince), as long as it's still shown like that. nil otherwise.
    func parkedSize(whileShownElsewhere w: SourceWindow) -> CGSize? {
        if let p = parked, p.record.id == w.id {
            return Self.looksLikeThumbnail(w.bounds, of: p.frame) ? p.frame.size : nil
        }
        guard let t = tookOutParked[w.id], t.thumbnail, Self.looksLikeThumbnail(w.bounds, of: t.frame) else { return nil }
        return t.frame.size
    }

    /// Whether `r` looks like a scaled-down picture of a window at `frame`: moved, no larger (give or take 2 pt of
    /// rounding), the same aspect ratio (to within 1 %), and not resized in place. That's what the window list reports
    /// while Mission Control (or App Exposé) shows the parked pop-out as a thumbnail on screen, and during its open and
    /// close animations, while the window itself keeps its frame. A window moved or resized by hand practically never
    /// keeps its aspect ratio this exactly, and dragging the 3 pt strip (one of its edges) resizes it in place.
    static func looksLikeThumbnail(_ r: CGRect, of frame: CGRect) -> Bool {
        guard frame.width > 0, frame.height > 0, r.size != frame.size,
              abs(r.minX - frame.minX) > 0.5 || abs(r.minY - frame.minY) > 0.5, !resizedInPlace(r, from: frame) else { return false }
        let sx = r.width / frame.width, sy = r.height / frame.height
        return sx <= 1 + 2 / frame.width && sy <= 1 + 2 / frame.height && abs(sx - sy) <= 0.01
    }

    /// A thumbnail at rest, as Mission Control shows it (clearly smaller and elsewhere), not one of the frames its
    /// animations pass through for a moment.
    private static func clearlyThumbnail(_ r: CGRect, of frame: CGRect) -> Bool {
        looksLikeThumbnail(r, of: frame) && r.width <= frame.width * 0.95 && r.height <= frame.height * 0.95
            && (abs(r.minX - frame.minX) > 6 || abs(r.minY - frame.minY) > 6)
    }

    /// Resized in place: at least one of the frame's vertical edges and one of its horizontal edges stayed where they were.
    /// The strip (one of the window's edges) or a corner of it was dragged, or Discord changed the size (keeping the top
    /// left corner). Mission Control scales the whole window instead, which moves all four edges (its thumbnail of a
    /// parked window is on screen, while the parked window's edges are at or beyond the display's edge).
    private static func resizedInPlace(_ r: CGRect, from f: CGRect) -> Bool {
        (r.minX == f.minX || r.maxX == f.maxX) && (r.minY == f.minY || r.maxY == f.maxY)
    }

    init() {
        loadPending()
    }

    /// Called every second while a pop-out exists. `preferredSize`: the size to stretch the parked window to
    /// (e.g. taller, so Discord's bars fall onto the black borders), nil = keep the size.
    func update(popout: SourceWindow, allWindows: [SourceWindow], pipDisplay: CGDirectDisplayID?, preferredUUID: String,
                preferredSize: CGSize? = nil) {
        if tookOut.contains(popout.id) {
            guard let back = tookOutParked[popout.id] else { return }
            if Self.near(popout.bounds, back.frame) {
                // At the frame it's at (a few pt off is still near), so a resize in place from there is followed (see
                // watch); a frame of Mission Control's closing animation isn't the window's frame, though.
                adopt(popout.id, at: Self.looksLikeThumbnail(popout.bounds, of: back.frame) ? back.frame : popout.bounds)
            } else if NSEvent.pressedMouseButtons & 1 == 0, !Displays.all().isEmpty,
                      visibleFraction(of: popout.bounds) < Self.offScreen, Self.resizedInPlace(popout.bounds, from: back.frame) {
                // Back in its spot at another size: it was resized there in a way the parked frame missed (so Mission
                // Control's thumbnail didn't look like one, and it was taken out). Parked there once the frame settles.
                // A window that is off screen somewhere else isn't (Show Desktop, for one, slides all windows to the
                // screen's edges for a while), and nothing counts as on screen while all displays sleep.
                if let seen = lastSeenOut, seen.id == popout.id, seen.frame == popout.bounds {
                    adopt(popout.id, at: popout.bounds)
                } else {
                    lastSeenOut = (popout.id, popout.bounds)
                }
            } else {
                lastSeenOut = nil
            }
            return
        }
        if let p = pending[popout.id], p.keepOut { return } // waiting to be moved back on screen

        if let current = parked, current.record.id == popout.id {
            let thumbnail = Self.looksLikeThumbnail(popout.bounds, of: current.frame)
            guard Self.moved(popout.bounds, from: current.frame) else {
                cameBack(popout.id)
                if NSEvent.pressedMouseButtons & 1 != 0 { lastSeenMoved = nil; return } // being dragged right now
                // The strip of a window parked at the left edge is its right edge: dragging it widens the window onto the
                // screen without moving it. Mostly on screen like that, it was pulled out (as below).
                if !thumbnail, !Self.near(popout.bounds, current.frame), visibleFraction(of: popout.bounds) > 0.5 {
                    takeOut(popout, from: current, asThumbnail: false)
                    return
                }
                // The button came up after the scan (e.g. while the bars were measured): this frame is the drag's, which
                // watch() didn't take as the parked frame. Nothing is parked again before the next round.
                if mouseDownAtScan { lastSeenMoved = nil; return }
                // A resize in place (see watch) is acted on once it settles: the user may be pulling the window out by its
                // strip in strokes.
                if let resize = unsettledResize, resize.id == popout.id {
                    if lastSeenMoved != popout.bounds { lastSeenMoved = popout.bounds; return }
                    unsettledResize = nil
                    if resize.repark { reparkWanted = true }
                }
                lastSeenMoved = nil
                // Park again (a resize in place is already the parked frame, see watch): a requested re-park that couldn't
                // be done yet, or that a resize asked for, or a new preferred size (e.g. Discord's bars were just measured).
                let newSize = preferredSize.flatMap { Self.same($0, appliedPreferred) ? nil : $0 }
                if reparkWanted || newSize != nil {
                    parked = nil
                    if !park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID,
                             original: current.record.original, size: newSize ?? preferredSize) { parked = current }
                }
                return
            }
            if NSEvent.pressedMouseButtons & 1 != 0 { return } // the user is dragging the window right now
            if visibleFraction(of: popout.bounds) > 0.5 {
                // On screen: put there by the user (or by macOS after a display change), so it's left there. Only as a
                // thumbnail of itself (Mission Control) it's taken out just if it stays (see onScreenSince); either way,
                // it isn't moved meanwhile.
                if thumbnail {
                    let since = onScreenSince ?? Date()
                    onScreenSince = since
                    guard Date().timeIntervalSince(since) >= Self.takeOutDelay else { return }
                }
                takeOut(popout, from: current, asThumbnail: thumbnail)
                return
            }
            // Mostly off screen as a thumbnail of itself: Mission Control's animation (or a swipe held partway), which
            // goes back by itself.
            if thumbnail { return }
            onScreenSince = nil
            if mouseDownAtScan { return } // a frame of a drag (the button came up after the scan): see above
            // e.g. macOS moved it after a display change: park it again once the position settles, on the display it was
            // parked on (see chooseTarget)
            if lastSeenMoved != popout.bounds { lastSeenMoved = popout.bounds; return }
            lastSeenMoved = nil
            parked = nil
            if !park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID,
                     original: current.record.original, size: preferredSize, from: current.frame) { parked = current }
            return
        }
        // New pop-out. Not while the mouse button is down (the user may be dragging it, e.g. right after it opened), nor
        // while Mission Control seems to be open (a window we parked shows as its thumbnail): the window list then reports
        // this one's thumbnail frame too, which would become its size and the frame it's restored to.
        if NSEvent.pressedMouseButtons & 1 != 0 || missionControlSeemsOpen(allWindows) { return }
        // First move the previously parked (other) window back on screen, and taken-out ones that are back in their spot.
        unpark()
        park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID, original: nil, size: preferredSize)
    }

    /// The parked window is at (or within a few pt of) its parked frame: if it was shown as a thumbnail, that's over.
    private func cameBack(_ id: CGWindowID) {
        guard let since = onScreenSince else { return }
        onScreenSince = nil
        parkingLog.notice("""
            pop-out \(id, privacy: .public) was on screen for \
            \(Int(Date().timeIntervalSince(since).rounded()), privacy: .public) s and came back by itself
            """)
    }

    private func takeOut(_ popout: SourceWindow, from current: (record: Record, frame: CGRect), asThumbnail: Bool) {
        onScreenSince = nil
        lastSeenMoved = nil
        parked = nil
        tookOut.insert(popout.id)
        tookOutParked[popout.id] = (current.record, current.frame, asThumbnail)
        parkingLog.notice("""
            pop-out \(popout.id, privacy: .public) is on screen at \(NSStringFromRect(popout.bounds), privacy: .public): \
            taken out, not parked again
            """)
    }

    /// Called every round with the windows just listed (before update()), whatever the PiP's source is (update() only
    /// sees the source, and only while it parks it): another window may be the source meanwhile, picked by hand or
    /// waiting for Stay On Top.
    /// - The parked window, mostly on screen somewhere else and not as a thumbnail of itself, was put there (by the user,
    ///   or by macOS): it counts as taken out, as in update(). Back at its parked frame, it isn't shown by Mission
    ///   Control any more. Resized in place, it's parked at its new frame.
    /// - A window taken out while Mission Control showed it, seen elsewhere for real (not at its parked frame, and not
    ///   as a thumbnail of itself: e.g. it was dragged to another display in Mission Control), no longer counts as shown
    ///   by Mission Control.
    func watch(_ windows: [SourceWindow]) {
        let shown = thumbnails(in: windows)
        missionControlClosing = missionControlShownLastRound && !shown.clear && shown.any
        missionControlShownLastRound = shown.clear
        mouseDownAtScan = NSEvent.pressedMouseButtons & 1 != 0
        guard !mouseDownAtScan else { return } // being dragged right now
        if let current = parked, let w = windows.first(where: { $0.id == current.record.id }) {
            if !Self.moved(w.bounds, from: current.frame) { cameBack(w.id) }
            if !Self.near(w.bounds, current.frame), !Self.looksLikeThumbnail(w.bounds, of: current.frame),
               visibleFraction(of: w.bounds) > 0.5 {
                takeOut(w, from: current, asThumbnail: false)
            } else if w.bounds != current.frame, Self.resizedInPlace(w.bounds, from: current.frame) {
                // Resized in place (the user dragged the strip or a corner of it, Discord adjusted the size): that's the
                // parked frame from now on, right away, so Mission Control's thumbnail (a smaller copy of the real frame)
                // is judged by it. (Mission Control's frames move all four edges.) It's parked again, so only the strip
                // shows, if that moved it by more than a few pt (the strip of a window parked at the right or bottom edge
                // is its left or top edge) or left none of it on screen (the strip of one parked at the left edge is its
                // right edge, so narrowing it hides it without moving it): by update(), once it parks this window and the
                // frame has settled (see unsettledResize).
                parked = (current.record, w.bounds)
                let repark = Self.moved(w.bounds, from: current.frame) || Self.allOffScreen(w.bounds)
                    || unsettledResize?.id == w.id && unsettledResize?.repark == true
                unsettledResize = (w.id, repark)
            }
        }
        for (id, entry) in tookOutParked where entry.thumbnail {
            guard let w = windows.first(where: { $0.id == id }), !Self.near(w.bounds, entry.frame),
                  !Self.looksLikeThumbnail(w.bounds, of: entry.frame) else { continue }
            tookOutParked[id] = (entry.record, entry.frame, false)
            parkingLog.notice("""
                taken-out pop-out \(id, privacy: .public) is at \(NSStringFromRect(w.bounds), privacy: .public): \
                not shown by Mission Control
                """)
        }
    }

    /// For when update() wasn't called for a while (a window picked by hand was the source, and the user just chose
    /// Automatic): a parked window that is now mostly on screen somewhere else was put there, so it counts as taken out,
    /// even as a smaller copy of itself (Mission Control isn't open while the menu is used).
    func parkedWindowMayHaveMoved() {
        guard let current = parked, let now = WindowScanner.bounds(of: current.record.id), !Self.near(now, current.frame),
              visibleFraction(of: now) > 0.5 else { return }
        let w = SourceWindow(id: current.record.id, pid: current.record.pid, appName: "", title: "", bounds: now,
                             onScreen: true, layer: 0)
        takeOut(w, from: current, asThumbnail: false)
    }

    /// Whether a window we parked (still parked, or taken out while Mission Control showed it) is shown as Mission
    /// Control's thumbnail of itself (or Mission Control is closing, see missionControlClosing).
    private func missionControlSeemsOpen(_ windows: [SourceWindow]) -> Bool {
        missionControlClosing || thumbnails(in: windows).clear
    }

    /// Whether a window we parked (still parked, or taken out while Mission Control showed it) is shown as a thumbnail of
    /// itself: `any` thumbnail-like frame, or a `clear` one (at rest in Mission Control, not an animation frame).
    private func thumbnails(in windows: [SourceWindow]) -> (any: Bool, clear: Bool) {
        var any = false
        for w in windows {
            guard let frame = parked.flatMap({ $0.record.id == w.id ? $0.frame : nil })
                    ?? tookOutParked[w.id].flatMap({ $0.thumbnail ? $0.frame : nil }),
                  Self.looksLikeThumbnail(w.bounds, of: frame) else { continue }
            if Self.clearlyThumbnail(w.bounds, of: frame) { return (true, true) }
            any = true
        }
        return (any, false)
    }

    /// Small differences aren't worth a move (Discord may round the size, and the bar measurement can "drift" by a few pt).
    private static func same(_ a: CGSize, _ b: CGSize?) -> Bool {
        guard let b else { return false }
        return abs(a.width - b.width) <= 12 && abs(a.height - b.height) <= 12
    }

    /// Moved from `f` by more than a few pt (resizing the window by its strip, or Discord adjusting its size, doesn't
    /// move it that much).
    private static func moved(_ r: CGRect, from f: CGRect) -> Bool {
        abs(r.minX - f.minX) > 6 || abs(r.minY - f.minY) > 6
    }

    /// Practically the same frame: not moved and the same size.
    private static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        !moved(a, from: b) && same(a.size, b.size)
    }

    /// Entirely off screen while some display is awake (while all of them sleep, nothing counts as on screen): no strip is
    /// left, so macOS considers the window hidden and Discord stops painting it.
    private static func allOffScreen(_ r: CGRect) -> Bool {
        !Displays.all().isEmpty && Displays.visibleFraction(of: r) == 0
    }

    /// Manual "park the pop-out now" (also after a restore, or after the user pulled it out).
    func forcePark(popout: SourceWindow, allWindows: [SourceWindow], pipDisplay: CGDirectDisplayID?, preferredUUID: String,
                   preferredSize: CGSize? = nil) {
        tookOut.remove(popout.id)
        tookOutParked[popout.id] = nil
        var kept: (record: Record, frame: CGRect)?
        if let current = parked {
            if current.record.id == popout.id { kept = current; parked = nil } else { unpark() }
        }
        if !park(popout, allWindows: allWindows, pipDisplay: pipDisplay, preferredUUID: preferredUUID,
                 original: kept?.record.original, size: preferredSize), let kept {
            parked = kept // still parked where it was (so hiding and quitting restore it); update() tries again
            reparkWanted = true
        }
    }

    /// A taken-out window that is back in its spot (whatever pulled it out put it back) is parked again, at `frame`: the
    /// frame it was parked in, or the one it's at now.
    private func adopt(_ id: CGWindowID, at frame: CGRect) {
        guard let back = tookOutParked[id] else { return }
        tookOut.remove(id)
        tookOutParked[id] = nil // first: unpark() moves the taken-out windows it finds back in their spot on screen
        if let other = parked, other.record.id != id { unpark() }
        parked = (back.record, frame)
        lastSeenMoved = nil
        lastSeenOut = nil
        onScreenSince = nil
        if Self.near(frame, back.frame) {
            parkingLog.notice("pop-out \(id, privacy: .public) is back at its parked frame: parked again")
        } else {
            parkingLog.notice("pop-out \(id, privacy: .public) is back in its spot at \(NSStringFromRect(frame), privacy: .public): parked again")
        }
    }

    /// Moves the parked pop-out back to where it was. If that isn't possible right now (e.g. its desktop isn't shown),
    /// it is retried every round. `keepOut`: the user asked for it, so don't park it again on our own afterwards.
    /// `quitting`: the app quits, so this is the last chance (see below).
    func unpark(keepOut: Bool = false, quitting: Bool = false) {
        // A taken-out window back in its spot (e.g. Mission Control closed after more than takeOutDelay) is parked again
        // by update(), but only if it's the source, and not while the PiP is hidden, parking is off or the app quits: it
        // would stay at the edge. So it's moved back on screen too: one at the frame it was parked in, or practically all
        // off screen there at another size (see update). One that Mission Control still shows is moved back once it's
        // back there (this runs every round while the PiP is hidden or parking is off); when the app quits, there's no
        // later round, so then one that looks like a thumbnail of itself is moved back right away.
        // (Not while the mouse button is down: it may be being dragged. Nor while all displays sleep: then nothing counts
        // as on screen.)
        let unsure = NSEvent.pressedMouseButtons & 1 != 0 || Displays.all().isEmpty
        for (id, entry) in tookOutParked where id != parked?.record.id {
            guard let b = WindowScanner.bounds(of: id),
                  Self.near(b, entry.frame)
                    || !unsure && visibleFraction(of: b) < Self.offScreen && Self.resizedInPlace(b, from: entry.frame)
                    || quitting && Self.looksLikeThumbnail(b, of: entry.frame) else { continue }
            tookOut.remove(id)
            tookOutParked[id] = nil
            parkingLog.notice("taken-out pop-out \(id, privacy: .public) is back in its spot: moving it back on screen")
            restore(entry.record, keepOut: keepOut)
        }
        guard let current = parked else { return }
        parked = nil
        lastSeenMoved = nil
        lastSeenOut = nil
        onScreenSince = nil
        reparkWanted = false
        unsettledResize = nil
        let record = current.record
        tookOutParked[record.id] = nil // restored on purpose: not parked again even if something puts it there
        // Mostly on screen somewhere else (a window the user picked as the source and moved, one macOS moved after a
        // display change, or Mission Control's thumbnail of it): it stays where it is. Unless the user asked for it, it
        // still counts as taken out from the edge, so if it goes back there (as it does when Mission Control closes),
        // it's moved back on screen as above. (When the app quits, a thumbnail of itself is moved back right away.)
        if let now = WindowScanner.bounds(of: record.id), !Self.near(now, current.frame), visibleFraction(of: now) > 0.5,
           !(quitting && Self.looksLikeThumbnail(now, of: current.frame)) {
            tookOut.insert(record.id)
            if !keepOut {
                tookOutParked[record.id] = (record, current.frame, Self.looksLikeThumbnail(now, of: current.frame))
            }
            parkingLog.notice("""
                pop-out \(record.id, privacy: .public) is on screen at \(NSStringFromRect(now), privacy: .public) \
                since it was parked: left there
                """)
            return
        }
        restore(record, keepOut: keepOut)
    }

    /// Moves a window back to where it was before it was parked, now or (see pending) as soon as possible.
    private func restore(_ record: Record, keepOut: Bool) {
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
        if let p = parked, WindowScanner.bounds(of: p.record.id) == nil {
            parked = nil
            reparkWanted = false
            unsettledResize = nil
        }
        for id in pending.keys where WindowScanner.bounds(of: id) == nil { pending[id] = nil }
        tookOut = tookOut.filter { WindowScanner.bounds(of: $0) != nil }
        tookOutParked = tookOutParked.filter { tookOut.contains($0.key) }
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

    /// Returns whether it parked the window (if not, `parked` is left as it was and lastProblem says why). `previous`: the
    /// frame it was parked in, when it's parked again because the window list reported it elsewhere.
    @discardableResult
    private func park(_ popout: SourceWindow, allWindows: [SourceWindow], pipDisplay: CGDirectDisplayID?,
                      preferredUUID: String, original: CGRect?, size: CGSize? = nil, from previous: CGRect? = nil) -> Bool {
        guard AXWindows.canControl(pid: popout.pid) else {
            if !askedForTrust {
                askedForTrust = true
                AXWindows.requestTrust()
            }
            lastProblem = L("Discord PiP needs permission to control Discord (System & App Protection Override).")
            return false
        }
        guard popout.onScreen else {
            lastProblem = L("The pop-out isn't on a desktop that's currently shown; switch to it.")
            return false
        }
        guard let e = AXWindows.element(for: popout) else {
            lastProblem = L("Can't find the pop-out window via the Accessibility API.")
            return false
        }
        guard let (displayID, target) = chooseTarget(for: popout, size: size ?? popout.bounds.size, allWindows: allWindows,
                                                     displays: Displays.all(), pipDisplay: pipDisplay,
                                                     preferredUUID: preferredUUID, previous: previous) else {
            lastProblem = L("No display has a free outer edge.")
            return false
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
        onScreenSince = nil
        reparkWanted = false
        unsettledResize = nil
        lastProblem = visibleFraction(of: actual) > 0.2 ? L("macOS didn't allow the pop-out to be parked all the way.") : nil
        return true
    }

    /// Picks the display and frame: first the display of Discord's main window or of the pop-out (unless it's the PiP's
    /// display), then the other displays, and the PiP's display only last (that's where desktops change most often).
    /// `previous` (see park) comes right after the chosen parking screen.
    private func chooseTarget(for popout: SourceWindow, size: CGSize, allWindows: [SourceWindow],
                              displays: [(id: CGDirectDisplayID, bounds: CGRect)], pipDisplay: CGDirectDisplayID?,
                              preferredUUID: String, previous: CGRect?) -> (CGDirectDisplayID, CGRect)? {
        var order: [CGDirectDisplayID] = []
        func add(_ id: CGDirectDisplayID?) {
            if let id, !order.contains(id), displays.contains(where: { $0.id == id }) { order.append(id) }
        }
        if !preferredUUID.isEmpty, let s = NSScreen.screen(withUUID: preferredUUID) { add(s.displayID) }
        // Parked again because the window list reported it elsewhere (macOS moved it, or Show Desktop slid it away): back
        // on the display it was parked on, not on another one because that frame (or the main window's) is off them all.
        if let previous, let d = Displays.best(for: previous, among: displays), d != pipDisplay { add(d) }
        let mainWindow = allWindows.filter { WindowScanner.looksLikeMainWindow($0) && $0.pid == popout.pid }.max { $0.area < $1.area }
        let candidates = [mainWindow.flatMap { Displays.best(for: $0.bounds, among: displays) },
                          Displays.best(for: popout.bounds, among: displays) ?? Self.nearestDisplay(to: popout.bounds, among: displays)]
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

    /// The display nearest to `r`, for a window entirely off the displays: one parked at an edge that a resize left with
    /// nothing on screen (see watch) is just past the edge of the display it's parked at.
    private static func nearestDisplay(to r: CGRect, among displays: [(id: CGDirectDisplayID, bounds: CGRect)]) -> CGDirectDisplayID? {
        func gap(_ d: CGRect) -> CGFloat { max(d.minX - r.maxX, r.minX - d.maxX, 0) + max(d.minY - r.maxY, r.minY - d.maxY, 0) }
        return displays.min { gap($0.bounds) < gap($1.bounds) }?.id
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
    private func visibleFraction(of r: CGRect) -> CGFloat { Displays.visibleFraction(of: r) }
}
