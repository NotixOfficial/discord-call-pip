import AppKit
import ApplicationServices

/// Controls the Discord call through the buttons in Discord's pop-out window (Accessibility API).
/// Discord has no public API for this; Electron exposes the web content's buttons once
/// AXManualAccessibility is turned on, and AXPress "clicks" a button even while the pop-out is parked off-screen.
/// The labels are Discord's English aria-labels (Discord set to English).
///
/// Optimization: that accessibility tree costs Discord ~13 percentage points of CPU (measured:
/// renderer at 26 % without it, 39 % with it), so it is turned on only when needed and off after 20 s of inactivity.
@MainActor
final class DiscordCallControls {
    enum Control {
        /// shareStart/shareStop: the direction is part of the command, so "stop" can never start sharing.
        case mic, camera, shareStart, shareStop, disconnect, stayOnTop
    }

    struct CallState: Equatable {
        /// nil = button not found
        var micMuted: Bool?
        var cameraOn: Bool?
        var streaming: Bool?
        var canDisconnect: Bool
        var onTop: Bool?
    }

    private static let micLabels: [String: Bool] = ["mute": false, "unmute": true] // label → microphone muted
    private static let cameraLabels: [String: Bool] = ["turn off camera": true, "turn on camera": false] // label → camera on
    /// label → screen share in progress. Careful: in this Discord version "Share Your Screen" IMMEDIATELY shares the last source.
    private static let shareLabels: [String: Bool] = [
        "share your screen": false, "share screen": false, "go live": false,
        "stop streaming": true, "stop sharing": true, "stop screen share": true,
    ]
    private static let disconnectLabels: Set<String> = ["disconnect", "leave call", "hang up", "end call"]
    private static let removeFromTopLabel = "remove from top"

    /// Seconds without use after which the accessibility tree is turned off.
    static let idleTimeout: TimeInterval = 20
    /// How long Electron keeps building the tree after it is turned on (we keep retrying until then).
    private static let warmUp: TimeInterval = 2.5

    private var enabledAt: [pid_t: Date] = [:]
    private var lastUse: [pid_t: Date] = [:]
    /// A mic press waiting for the tree to be built: new requests are ignored meanwhile (otherwise they would cancel it out).
    private var micPressPending = false

    // MARK: - On-demand accessibility tree

    /// Turns on Discord's tree (if it isn't on already) and records the use.
    func prepare(pid: pid_t) {
        lastUse[pid] = Date()
        guard enabledAt[pid] == nil, AXWindows.canControl(pid: pid) else { return }
        let app = AXUIElementCreateApplication(pid)
        if AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
            enabledAt[pid] = Date()
        }
    }

    private func warmingUp(_ pid: pid_t) -> Bool {
        guard let t = enabledAt[pid] else { return false }
        return Date().timeIntervalSince(t) < Self.warmUp
    }

    /// The tree was just turned on and Electron is probably still building it.
    func isWarmingUp(pid: pid_t) -> Bool { warmingUp(pid) }

    /// Called every second: turns off a tree that isn't in use (except while the mouse is over the PiP).
    func releaseIdle(keepAlive: Bool) {
        let now = Date()
        for (pid, _) in enabledAt {
            if keepAlive { lastUse[pid] = now; continue }
            guard now.timeIntervalSince(lastUse[pid] ?? .distantPast) > Self.idleTimeout else { continue }
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXManualAccessibility" as CFString, kCFBooleanFalse)
            enabledAt[pid] = nil
            lastUse[pid] = nil
        }
    }

    /// On quit: puts Discord back into the state without the tree.
    func releaseAll() {
        for (pid, _) in enabledAt {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXManualAccessibility" as CFString, kCFBooleanFalse)
        }
        enabledAt.removeAll()
        lastUse.removeAll()
    }

    /// Repeats `attempt` until it succeeds or Electron has finished building the tree.
    /// Result of one attempt to press something in Discord.
    private enum Attempt {
        /// Pressed successfully.
        case done
        /// The target isn't there (yet): retry while Electron is still building the tree.
        case notFound
        /// Found but refused, or AXPress reported an error. Never retried: a press that "fails" (e.g. times out)
        /// may still have reached Discord, and a second press would undo it (e.g. unmute the mic again).
        case failed
    }

    /// Repeats `attempt` only while the target isn't found yet and Electron is still building the tree.
    private func withRetry(pid: pid_t, attempt: @escaping () -> Attempt, completion: @escaping (Bool) -> Void) {
        switch attempt() {
        case .done: completion(true)
        case .failed: completion(false)
        case .notFound:
            guard warmingUp(pid) else { completion(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                MainActor.assumeIsolated { self?.withRetry(pid: pid, attempt: attempt, completion: completion) }
            }
        }
    }

    // MARK: - State and buttons

    func state(of popout: SourceWindow) -> CallState? {
        guard let buttons = buttons(of: popout), !buttons.isEmpty else { return nil }
        var s = CallState(micMuted: nil, cameraOn: nil, streaming: nil, canDisconnect: false, onTop: nil)
        for (label, _) in buttons {
            if let muted = Self.micLabels[label] { s.micMuted = muted }
            if let on = Self.cameraLabels[label] { s.cameraOn = on }
            if let live = Self.shareLabels[label] { s.streaming = live }
            if Self.disconnectLabels.contains(label) { s.canDisconnect = true }
            if label == Self.removeFromTopLabel { s.onTop = true } else if Self.isStayOnTopLabel(label), s.onTop == nil { s.onTop = false }
        }
        return s
    }

    /// Presses a Discord button (retrying while the tree is being built). completion(false) = button not found.
    func press(_ control: Control, popout: SourceWindow, completion: @escaping (Bool) -> Void = { _ in }) {
        let match: ((String) -> Bool)
        switch control {
        case .mic: match = { Self.micLabels[$0] != nil }
        case .camera: match = { Self.cameraLabels[$0] != nil }
        case .shareStart: match = { Self.shareLabels[$0] == false }
        case .shareStop: match = { Self.shareLabels[$0] == true }
        case .disconnect: match = { Self.disconnectLabels.contains($0) }
        case .stayOnTop: match = { Self.isStayOnTopLabel($0) } // only turns it on, never "Remove From Top"
        }
        let attempt: () -> Attempt = { [weak self] in
            guard let buttons = self?.buttons(of: popout),
                  let (_, element) = buttons.first(where: { match($0.label) }) else { return .notFound }
            return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success ? .done : .failed
        }
        switch control {
        case .shareStart, .shareStop:
            // Sharing: a single attempt only.
            completion(attempt() == .done)
        case .mic:
            guard !micPressPending else { completion(true); return }
            micPressPending = true
            withRetry(pid: popout.pid, attempt: attempt) { [weak self] ok in
                self?.micPressPending = false
                completion(ok)
            }
        default:
            withRetry(pid: popout.pid, attempt: attempt, completion: completion)
        }
    }

    /// "Clicks" whatever is in the pop-out at point `p` (pt from the window's top-left corner): the smallest element
    /// that has AXPress and contains the point (participant tile, button...). Works even when the window is off-screen
    /// (AX hit-testing can't do that). `blocked`: window-relative areas where clicks are never forwarded (Discord's
    /// control bars). completion(true) when something was pressed.
    func press(atWindowPoint p: CGPoint, popout: SourceWindow, blocked: [CGRect], completion: @escaping (Bool) -> Void) {
        if blocked.contains(where: { $0.contains(p) }) { completion(false); return }
        withRetry(pid: popout.pid, attempt: { [weak self] in
            self?.pressOnce(atWindowPoint: p, popout: popout) ?? .failed
        }, completion: completion)
    }

    /// Labels a forwarded click must never press (substring match, lowercased): Discord shares the screen, ends the
    /// call or unpins the pop-out on a single click, while the PiP's own buttons ask for confirmation.
    private static let forwardBlockedFragments = [
        "share your screen", "screen share", "go live", "stop streaming", "stop sharing",
        "disconnect", "leave call", "hang up", "end call", "remove from top",
    ]

    private func pressOnce(atWindowPoint p: CGPoint, popout: SourceWindow) -> Attempt {
        guard AXWindows.canControl(pid: popout.pid) else { return .failed }
        prepare(pid: popout.pid)
        guard let window = AXWindows.element(for: popout), let wf = AXWindows.frame(window) else { return .notFound }
        let point = CGPoint(x: wf.minX + p.x, y: wf.minY + p.y)
        let windowArea = wf.width * wf.height
        var best: (element: AXUIElement, area: CGFloat, label: String)?
        var queue: [AXUIElement] = [window]
        var visited = 0
        while !queue.isEmpty, visited < 4000 {
            let e = queue.removeFirst()
            visited += 1
            if e != window, let f = AXWindows.frame(e), f.width >= 6, f.height >= 6, f.contains(point) {
                let area = f.width * f.height
                if area < windowArea * 0.9, area < (best?.area ?? .infinity) {
                    var actions: CFArray?
                    if AXUIElementCopyActionNames(e, &actions) == .success,
                       ((actions as? [String]) ?? []).contains(kAXPressAction as String) {
                        let label = Self.string(e, kAXDescriptionAttribute) ?? Self.string(e, kAXTitleAttribute)
                            ?? Self.string(e, kAXRoleAttribute) ?? ""
                        best = (e, area, label)
                    }
                }
            }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] { queue.append(contentsOf: list) }
        }
        // A forwarded click never shares the screen, ends the call or turns off Stay On Top: that's what the PiP's
        // buttons (with confirmation) are for. Discord shares the screen and ends the call immediately, on a single click.
        guard let best else { return .notFound }
        let label = best.label.trimmingCharacters(in: .whitespaces).lowercased()
        if Self.forwardBlockedFragments.contains(where: { label.contains($0) }) { return .failed }
        return AXUIElementPerformAction(best.element, kAXPressAction as CFString) == .success ? .done : .failed
    }

    // MARK: - Discord bars (cropping)

    /// Buttons of Discord's bottom call bar (other buttons in the lower part, e.g. on the participant strip
    /// in focus layout, must not be counted).
    private static let bottomBarLabels: Set<String> = [
        "mute", "unmute", "more microphone options", "turn off camera", "turn on camera", "more camera options",
        "share your screen", "stop streaming", "stop sharing", "start an activity", "open soundboard", "more options",
        "disconnect", "leave call", "hang up", "end call", "remove from top", "return to discord",
        "full screen", "exit full screen", "deafen", "undeafen", "options",
    ]
    /// Buttons of Discord's header at the top of the pop-out.
    private static let topBarLabels: Set<String> = ["show chat", "hide chat", "invite", "show members", "hide members"]

    /// How many pt Discord's button bars take up at the top and bottom of the pop-out (including the
    /// 24 pt title bar), measured from the positions of known buttons. The bar heights don't depend on the
    /// participant layout, so they don't change when you focus on someone. nil = buttons not found (yet).
    func controlBarInsets(of popout: SourceWindow) -> (top: CGFloat, bottom: CGFloat)? {
        guard AXWindows.canControl(pid: popout.pid),
              let window = AXWindows.element(for: popout), let wf = AXWindows.frame(window), wf.height > 100 else { return nil }
        prepare(pid: popout.pid) // only once the window can be reached (finding it doesn't need the tree)
        var topEdge: CGFloat = 0, bottomEdge = wf.height, bottomFound = 0
        var queue: [AXUIElement] = [window]
        var visited = 0
        while !queue.isEmpty, visited < 4000 {
            let e = queue.removeFirst()
            visited += 1
            if Self.string(e, kAXRoleAttribute) == kAXButtonRole as String {
                let label = (Self.string(e, kAXDescriptionAttribute) ?? Self.string(e, kAXTitleAttribute) ?? "")
                    .trimmingCharacters(in: .whitespaces).lowercased()
                if let f = AXWindows.frame(e), f.width >= 12, f.height >= 12 {
                    let y = f.minY - wf.minY
                    if (Self.bottomBarLabels.contains(label) || Self.isStayOnTopLabel(label)), y > wf.height * 0.5 {
                        bottomEdge = min(bottomEdge, y)
                        bottomFound += 1
                    } else if Self.topBarLabels.contains(label), y + f.height < wf.height * 0.3 {
                        topEdge = max(topEdge, y + f.height)
                    }
                }
                continue
            }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] { queue.append(contentsOf: list) }
        }
        guard bottomFound >= 2 else { return nil }
        let margin: CGFloat = 8
        let top = max(24, topEdge > 0 ? topEdge + margin : 0)
        let bottom = wf.height - bottomEdge + margin
        guard top + bottom < wf.height - 80 else { return nil }
        return (top.rounded(), bottom.rounded())
    }

    /// The button that TURNS ON "Stay On Top" (once it's on, Discord calls it "Remove From Top").
    private static func isStayOnTopLabel(_ label: String) -> Bool {
        if label == removeFromTopLabel || label.contains("remove") { return false }
        if ["scroll", "jump", "back to top", "go to top"].contains(where: { label.contains($0) }) { return false }
        return label.contains("on top") || label.hasSuffix(" to top")
    }

    /// All buttons in the pop-out window: (lowercased label, element). nil = no permission or no window.
    private func buttons(of popout: SourceWindow) -> [(label: String, element: AXUIElement)]? {
        guard AXWindows.canControl(pid: popout.pid) else { return nil }
        // Finding the window doesn't need the tree. If it can't be reached (e.g. it's on a desktop that isn't shown),
        // don't wake Discord's tree for nothing.
        guard let window = AXWindows.element(for: popout) else { return nil }
        prepare(pid: popout.pid)
        var result: [(String, AXUIElement)] = []
        var queue: [AXUIElement] = [window]
        var visited = 0
        while !queue.isEmpty, visited < 4000 {
            let e = queue.removeFirst()
            visited += 1
            let role = Self.string(e, kAXRoleAttribute)
            if role == kAXButtonRole as String || role == kAXCheckBoxRole as String {
                let label = (Self.string(e, kAXDescriptionAttribute) ?? Self.string(e, kAXTitleAttribute) ?? "")
                    .trimmingCharacters(in: .whitespaces).lowercased()
                if !label.isEmpty { result.append((label, e)) }
                continue // buttons have no interesting children
            }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] {
                queue.append(contentsOf: list)
            }
        }
        return result
    }

    private static func string(_ e: AXUIElement, _ attribute: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success, let s = v as? String, !s.isEmpty else {
            return nil
        }
        return s
    }
}
