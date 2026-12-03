import AppKit
import Carbon.HIToolbox
import Combine

enum AppStatus: Equatable {
    case starting
    case paused
    case needsPermission
    case noDiscord
    case noPopout
    case connecting(String)
    case live(String)
    case stalled(String)
    case error(String)

    var text: String {
        switch self {
        case .starting: return L("Starting…")
        case .paused: return L("PiP is hidden (⌃⌥⌘P)")
        case .needsPermission: return "⚠︎ " + L("Screen Recording permission needed")
        case .noDiscord: return L("Discord is not running")
        case .noPopout: return L("Waiting for the Discord call pop-out window")
        case .connecting(let t): return LF("Connecting: %@", t)
        case .live(let t): return "● " + LF("Live: %@", t)
        case .stalled(let t): return "⏸ " + LF("No new frames: %@", t)
        case .error(let m): return LF("Error: %@", m)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = AppSettings.shared
    private var statusItem: NSStatusItem!
    private let pip = PiPController()
    private let capture = CaptureController()
    private var scanTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []

    /// Source picked manually (from the menu); nil = automatic pop-out.
    private var manualWindowID: CGWindowID?
    private var source: SourceWindow?
    /// The window the automatic pick chose last (the one parking follows). The parked-size bonus goes to it (see tick),
    /// also in the first automatic round after a window picked by hand was the source.
    private var autoSourceID: CGWindowID?
    private var missingTicks = 0
    private var retryAfter: [CGWindowID: Date] = [:]
    private var captureStartedAt: Date?
    private var lastFrameAt: Date?
    private let parker = PopoutParker()
    private let call = DiscordCallControls()
    /// ⌘⇧M hotkeys, registered only while the pointer is over the PiP (see updateHoverMuteHotKeys).
    private var hoverMuteHotKeys: [UInt32] = []
    /// How many times we've tried to turn on Stay On Top automatically, per pop-out window (at most 3).
    private var autoOnTopAttempts: [CGWindowID: Int] = [:]
    private var autoOnTopInFlight = false
    /// Measuring Discord's bars was requested (new window, resize, click); stays pending until it succeeds (at most ~10 attempts).
    private var insetsPending = true
    private var insetsAttempts = 0
    private var hoverInside = false
    private var hoverWork: DispatchWorkItem?
    private var lastStateRefresh = Date.distantPast
    private var warmUpRefreshScheduled = false
    /// Pending pop-out restores are retried every 5 s, and right after a desktop or display change (that is when AX
    /// can see the window again).
    private var restoreRetryCountdown = 0
    private var restoreFastRetries = 0
    /// When the main Discord window was last brought to the front for the user (see discordCameToFront).
    private var mainWindowShownAt = Date.distantPast
    /// The app in front (updated on every activation; when Discord comes to the front, the one before it).
    private var frontApp = NSWorkspace.shared.frontmostApplication
    /// When the desktop last changed (on any display).
    private var spaceChangedAt = Date.distantPast
    /// Automatic paths (⌘⇧M, click, hover) open the permission settings at most once per launch.
    private var accessibilityPrompted = false
    /// Measured Discord bars (top/bottom) in the pop-out; kept until they're measured again.
    private var discordInsets: (top: CGFloat, bottom: CGFloat)?
    private var insetsWindowID: CGWindowID?
    private var insetsMeasuredAt = Date.distantPast
    private var lastWindows: [SourceWindow] = []
    private var notOnScreenTicks = 0
    private var coveredTicks = 0
    private var appliedParkMode: ParkMode?

    private var status: AppStatus = .starting {
        didSet { if status != oldValue { updateStatusIcon() } }
    }

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        HotKeys.shared.register(keyCode: kVK_ANSI_P) { [weak self] in self?.toggleEnabled() }
        HotKeys.shared.register(keyCode: kVK_ANSI_L) { [weak self] in self?.toggleClickThrough() }

        capture.fps = settings.fps
        capture.onFrame = { [weak self] frame in self?.handle(frame) }
        capture.onStopped = { [weak self] id, error in self?.captureStopped(windowID: id, error: error) }
        pip.onCloseClicked = { [weak self] in self?.settings.enabled = false }
        pip.onClickThroughClicked = { [weak self] in self?.settings.clickThrough = true }
        pip.onSettingsClicked = { SettingsWindowController.shared.show() }
        pip.onOpenDiscordClicked = { [weak self] in self?.openDiscord() }
        pip.onMicClicked = { [weak self] in self?.pressCallControl(.mic) }
        pip.onCameraClicked = { [weak self] in self?.pressCallControl(.camera) }
        pip.onHangup = { [weak self] in self?.pressCallControl(.disconnect) }
        pip.onShareStart = { [weak self] in self?.pressCallControl(.shareStart) }
        pip.onShareStop = { [weak self] in self?.pressCallControl(.shareStop) }
        pip.onClicked = { [weak self] unit in self?.forwardClick(unit) }
        pip.onBackMouseButton = { [weak self] in
            guard let self, self.settings.muteKeyOverPiP else { return }
            self.pressCallControl(.mic, automatic: true)
        }
        AXWindows.limitMessagingTimeout()
        pip.onHoverChanged = { [weak self] inside in
            guard let self else { return }
            self.hoverInside = inside
            self.updateHoverMuteHotKeys()
            self.hoverWork?.cancel()
            guard inside else { return }
            // Short delay: a mouse just passing over the PiP doesn't wake Discord's accessibility tree.
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.hoverInside, self.source != nil else { return }
                    // Turns Discord's tree on for the buttons, but only if the pop-out can be reached (not on a desktop
                    // that isn't shown).
                    self.refreshCallState()
                }
            }
            self.hoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }

        settings.objectWillChange
            .receive(on: DispatchQueue.main) // also fires while a slider is being dragged (RunLoop.main would wait)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.settingsChanged() } }
            .store(in: &cancellables)

        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pip.layout(); self?.restoreFastRetries = 3 }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartCapture(); self?.restoreFastRetries = 3 }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreFastRetries = 3; self?.spaceChangedAt = Date() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let previous = self.frontApp
                self.frontApp = app
                self.discordCameToFront(pid: app.processIdentifier, from: previous)
            }
        })

        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }

        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.1 // lets macOS combine this wakeup with others
        RunLoop.main.add(t, forMode: .common)
        scanTimer = t
        tick()
        if CommandLine.arguments.contains("--show-settings") { SettingsWindowController.shared.show() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        parker.unpark(quitting: true) // bring the Discord pop-out back on screen
        parker.retryPendingRestores()
        parker.savePendingForNextLaunch() // whatever didn't work is restored on the next launch
        call.releaseAll()
        capture.stop()
    }

    // MARK: - Main loop (every second)

    private func tick() {
        retryPendingRestoresIfDue() // also while the PiP is off or there's no Screen Recording permission
        if hoverInside { pip.view.syncHoverWithMouse() } // a missed mouseExited must not keep Discord's tree on
        call.releaseIdle(keepAlive: hoverInside && pip.isVisible)
        guard settings.enabled else {
            parker.unpark() // PiP hidden: let the pop-out be visible
            stopCapture()
            status = .paused
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            parker.unpark() // no picture, so no point keeping the pop-out parked
            stopCapture()
            status = .needsPermission
            return
        }

        // Listed whatever their size: Mission Control's thumbnails can be tiny.
        var keep = parker.watchedIDs
        if let manual = manualWindowID { keep.insert(manual) }
        if let current = source { keep.insert(current.id) }
        let windows = WindowScanner.scan(keeping: keep)
        lastWindows = windows
        parker.watch(windows) // the parked pop-out, also while another window is the source
        var target: SourceWindow?
        if let manual = manualWindowID {
            target = windows.first { $0.id == manual }
            if target == nil { manualWindowID = nil }
        }
        if target == nil {
            // Only the automatic source counts at its parked size (see parkedSizes), and a parked pop-out that isn't the
            // source is taken only if there's nothing else while Mission Control shows it: Mission Control shows them all
            // smaller, and mustn't switch the source (e.g. while a larger pop-out waits for Stay On Top). Once the last
            // automatic pick is gone (closed), the window parking follows counts in its place.
            if let id = autoSourceID, !windows.contains(where: { $0.id == id }) { autoSourceID = parker.parkedWindow()?.id }
            let sizes = parker.parkedSizes(of: windows).filter { $0.key == autoSourceID }
            let notShownSmaller = windows.filter { $0.id == autoSourceID || parker.parkedSize(whileShownElsewhere: $0) == nil }
            target = WindowScanner.pickPopout(notShownSmaller, parkedSizes: sizes)
                ?? WindowScanner.pickPopout(windows, parkedSizes: sizes)
            if let target { autoSourceID = target.id }
        }

        guard let target else {
            missingTicks += 1
            if missingTicks >= 2 || source == nil {
                parker.forgetMissing()
                stopCapture()
                let discordRunning = !WindowScanner.discordPIDs().isEmpty || WindowScanner.debugTitle != nil
                status = discordRunning ? .noPopout : .noDiscord
            }
            return
        }
        missingTicks = 0

        // Mission Control shows the parked pop-out as a smaller thumbnail on screen while it's open (and its animations
        // pass through sizes in between), but the window and its content keep their size: meanwhile it counts as the size
        // it's parked at (no capture reconfiguration, crop change or bar measurement, which would turn on Discord's
        // accessibility tree), also if it stays open so long that the pop-out counts as taken out. Parking sees the real
        // frame. Only for the automatic source, which is the window we park: a window picked by hand may have been
        // parked, but parking doesn't follow its changes while it's picked (see updateParking).
        let parking = manualWindowID == nil && settings.parkMode == .edge
        let thumbnail = parking ? parker.parkedSize(whileShownElsewhere: target) : nil
        let shown = thumbnail.map { SourceWindow(id: target.id, pid: target.pid, appName: target.appName, title: target.title,
                                                 bounds: CGRect(origin: target.bounds.origin, size: $0),
                                                 onScreen: target.onScreen, layer: target.layer) } ?? target
        let sizeChanged = source.map { $0.bounds.size != shown.bounds.size || $0.id != shown.id } ?? true
        source = shown

        var startedCapture = false
        if capture.windowID != target.id {
            if let until = retryAfter[target.id], until > Date() { return }
            pip.view.resetFrames()
            pip.view.showMessage(L("Connecting to the Discord window…"))
            captureStartedAt = Date()
            lastFrameAt = nil
            capture.start(windowID: target.id)
            startedCapture = true
            status = .connecting(target.title)
        } else {
            // Every round, not only on a change: a capture that started while Mission Control was open got the
            // thumbnail's size. (Does nothing if the size is the one already set.)
            capture.sourceSizeChanged(shown.bounds.size)
            if sizeChanged {
                parkingLog.notice(
                    "source \(target.id, privacy: .public) is now \(Int(shown.bounds.width), privacy: .public)x\(Int(shown.bounds.height), privacy: .public) pt")
            }
        }
        if sizeChanged || startedCapture { updateAspectAndCrop() }
        if thumbnail == nil { refreshDiscordInsets(target, force: sizeChanged || startedCapture) }
        pip.show()
        updateParking(target, shown: shown, windows: windows)
        updateBadge(target)
        checkStall(target)
        // While the mouse is over the PiP, refresh the button state every 3 s (not every second: reading goes through Discord).
        if hoverInside, Date().timeIntervalSince(lastStateRefresh) > 3 { refreshCallState() }
        updateHoverMuteHotKeys()
    }

    /// A restore can only succeed once the pop-out's desktop is shown, so it isn't retried (with AX calls into
    /// Discord) every second: every 5 s, and on each of the 3 ticks after a desktop, display or wake change.
    private func retryPendingRestoresIfDue() {
        guard parker.hasPendingRestore else { restoreRetryCountdown = 0; restoreFastRetries = 0; return }
        restoreRetryCountdown -= 1
        if restoreFastRetries > 0 { restoreFastRetries -= 1 } else if restoreRetryCountdown > 0 { return }
        restoreRetryCountdown = 5
        parker.retryPendingRestores()
    }

    /// Keeps the pop-out where Discord still renders it (see ParkMode). `shown`: the target at the size it counts as
    /// (see tick), which the preferred size is based on.
    private func updateParking(_ target: SourceWindow, shown: SourceWindow, windows: [SourceWindow]) {
        appliedParkMode = settings.parkMode
        switch settings.parkMode {
        case .off:
            parker.unpark()
        case .edge:
            // Never move a manually picked window or the main Discord window.
            guard manualWindowID == nil, !WindowScanner.looksLikeMainWindow(target) else { return }
            // Park only once the pop-out is "Stay On Top" (layer 3): otherwise the 3 pt sliver at the edge would be
            // covered by the first window above it. We try to turn on the pop-out's pin ourselves (up to 3 attempts).
            // (One parked anyway, with Park the pop-out now, stays parking's: also while Mission Control shows it.)
            if !parker.parks(target.id), target.layer == 0 {
                let attempts = autoOnTopAttempts[target.id, default: 0]
                if target.onScreen, attempts < 3, !autoOnTopInFlight, AXWindows.canControl(pid: target.pid) {
                    autoOnTopAttempts[target.id] = attempts + 1
                    autoOnTopInFlight = true
                    call.press(.stayOnTop, popout: target) { [weak self] ok in
                        self?.autoOnTopInFlight = false
                        if ok { self?.autoOnTopAttempts[target.id] = 3 }
                    }
                }
                return
            }
            parker.update(popout: target, allWindows: windows, pipDisplay: pip.targetScreen()?.displayID,
                          preferredUUID: settings.parkScreenUUID, preferredSize: preferredPopoutSize(for: shown))
        }
    }

    // MARK: - Discord's button bars (cropped out of the picture)

    private func refreshDiscordInsets(_ t: SourceWindow, force: Bool) {
        guard settings.hideDiscordControls else {
            insetsMeasuredAt = .distantPast // when turned back on: measure right away
            if discordInsets != nil { discordInsets = nil; updateAspectAndCrop() }
            return
        }
        if t.id != insetsWindowID {
            insetsWindowID = t.id
            insetsPending = true
            insetsAttempts = 0
            if discordInsets != nil { discordInsets = nil; updateAspectAndCrop() } // don't inherit another window's bars
        }
        if force || insetsMeasuredAt == .distantPast { insetsPending = true; insetsAttempts = 0; insetsMeasuredAt = Date() }
        // Measured only on request (the bar heights don't change), so Discord's accessibility tree can shut down.
        // While the pop-out isn't on the visible desktop, AX can't see it: don't waste attempts.
        guard insetsPending, insetsAttempts < 10, t.onScreen else { return }
        insetsAttempts += 1
        // If measuring fails (the tree is still being built, the pop-out is on a desktop that isn't shown), retry next round.
        guard let new = call.controlBarInsets(of: t) else { return }
        insetsPending = false
        parkingLog.notice("""
            bars measured in pop-out \(t.id, privacy: .public) (\(Int(t.bounds.width), privacy: .public)x\(Int(t.bounds.height), privacy: .public) pt, \
            attempt \(self.insetsAttempts, privacy: .public)): top \(Int(new.top), privacy: .public), bottom \(Int(new.bottom), privacy: .public)
            """)
        if discordInsets.map({ abs($0.top - new.top) > 1 || abs($0.bottom - new.bottom) > 1 }) ?? true {
            discordInsets = new
            updateAspectAndCrop()
        }
    }

    /// The crop actually applied: the user's crop + Discord's bars (if enabled and measured).
    private func effectiveCrop() -> CropInsets {
        var c = settings.crop
        if settings.hideDiscordControls, let ins = discordInsets {
            c.top = max(c.top, ins.top)
            c.bottom = max(c.bottom, ins.bottom)
        }
        return c
    }

    /// Stretch the parked pop-out so the 16:9 camera fits between Discord's bars: the bars then fall
    /// on the black borders, so cropping them doesn't cut into the picture.
    private func preferredPopoutSize(for t: SourceWindow) -> CGSize? {
        guard settings.hideDiscordControls, let ins = discordInsets else { return nil }
        let w = max(t.bounds.width, 640)
        let h = (w * 9 / 16).rounded() + ins.top + ins.bottom
        return CGSize(width: w, height: min(h, 820))
    }

    // MARK: - Discord call buttons (microphone, camera, hang up)

    private func refreshCallState() {
        lastStateRefresh = Date()
        let s = source.flatMap { call.state(of: $0) }
        // The tree was just turned on and Electron is still building it: look again shortly, so the buttons appear as
        // soon as they exist instead of at the next refresh 3-4 s later.
        if s?.micMuted == nil, hoverInside, !warmUpRefreshScheduled, let src = source, call.isWarmingUp(pid: src.pid) {
            warmUpRefreshScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.warmUpRefreshScheduled = false
                    if self.hoverInside { self.refreshCallState() }
                }
            }
        }
        guard let s else {
            pip.view.setCallState(CallButtonsState(micMuted: nil, cameraOn: nil, canDisconnect: false))
            return
        }
        pip.view.setCallState(CallButtonsState(micMuted: s.micMuted, cameraOn: s.cameraOn, streaming: s.streaming,
                                               canDisconnect: s.canDisconnect))
    }

    /// Click in the PiP → the same click in the Discord pop-out (via Accessibility, without moving the cursor or focus).
    private func forwardClick(_ unit: CGPoint) {
        guard let src = source else { return }
        guard AXWindows.canControl(pid: src.pid) else { promptAccessibilityOnce(); return }
        let size = src.bounds.size
        let c = effectiveCrop().clamped(to: size)
        let p = CGPoint(x: c.left + unit.x * (size.width - c.left - c.right),
                        y: c.top + unit.y * (size.height - c.top - c.bottom))
        // Never forward clicks onto Discord's own control bars (share / hang up act on a single click there):
        // the measured bars, or — while they aren't measured, e.g. in another Discord language — the top 15 %
        // and the bottom 25 % of the window.
        let blocked: [CGRect]
        if let ins = discordInsets {
            blocked = [CGRect(x: 0, y: 0, width: size.width, height: ins.top),
                       CGRect(x: 0, y: size.height - ins.bottom, width: size.width, height: ins.bottom)]
        } else {
            blocked = [CGRect(x: 0, y: 0, width: size.width, height: size.height * 0.15),
                       CGRect(x: 0, y: size.height * 0.75, width: size.width, height: size.height * 0.25)]
        }
        call.press(atWindowPoint: p, popout: src, blocked: blocked) { [weak self] pressed in
            guard let self, pressed else { return }
            self.pip.view.flashClick(at: unit)
            self.insetsMeasuredAt = .distantPast // Discord's layout changed: measure the bars right away
            NSLog("Discord PiP: click forwarded to Discord") // no element label: it can be a participant's name
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated { self?.refreshCallState() }
            }
        }
    }

    /// `automatic`: triggered by a shortcut or mouse button, not a PiP button (asks for the permission at most once per launch).
    private func pressCallControl(_ control: DiscordCallControls.Control, automatic: Bool = false) {
        guard let src = source else { return }
        guard AXWindows.canControl(pid: src.pid) else {
            if automatic { promptAccessibilityOnce() } else { requestAccessibility() }
            return
        }
        call.press(control, popout: src) { [weak self] ok in
            if !ok {
                NSSound.beep()
                NSLog("Discord PiP: button \(control) not found in the Discord pop-out")
            }
            // Discord changes the button's label after a click: refresh the display a bit later.
            for delay in [0.3, 1.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated { self?.refreshCallState() }
                }
            }
        }
    }

    private func promptAccessibilityOnce() {
        guard !accessibilityPrompted else { NSSound.beep(); return }
        accessibilityPrompted = true
        requestAccessibility()
    }

    /// ⌘⇧M toggles the Discord mic only while the pointer is over the visible PiP: it is registered as an ordinary
    /// global hotkey on hover and unregistered on exit, so nothing listens to the keyboard and outside the PiP the
    /// shortcut reaches the frontmost app as usual. Registers the US "M" key position (what mouse utilities such as
    /// Logitech Options+ send) and, if different, the key that types "m" in the current layout.
    private func updateHoverMuteHotKeys() {
        let wanted = settings.muteKeyOverPiP && hoverInside && source != nil && pip.isVisible && !settings.clickThrough
        if wanted, hoverMuteHotKeys.isEmpty {
            var codes = [kVK_ANSI_M]
            if let typed = HotKeys.keyCode(typing: "m"), typed != kVK_ANSI_M { codes.append(typed) }
            for code in codes {
                let id = HotKeys.shared.register(keyCode: code, modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in
                    self?.pressCallControl(.mic, automatic: true)
                }
                if let id { hoverMuteHotKeys.append(id) }
            }
        } else if !wanted, !hoverMuteHotKeys.isEmpty {
            hoverMuteHotKeys.forEach { HotKeys.shared.unregister($0) }
            hoverMuteHotKeys.removeAll()
        }
    }

    // MARK: - Switching to Discord

    /// The user switched to Discord (its Dock icon, ⌘-Tab, Spotlight, a Discord notification, the PiP's Discord
    /// button). macOS counts the parked pop-out as a visible Discord window, so it doesn't switch to the desktop with
    /// Discord's main window, and the focus lands in the parked pop-out (or in the main window on a desktop that isn't
    /// shown): nothing seems to happen. In that case the main window is brought to the front, as if the pop-out
    /// weren't there.
    /// Only works when Discord wasn't in front already (macOS tells other apps nothing about a click on the Dock icon
    /// of the active app), and only for a main window that is open (on any desktop) or minimized.
    /// `previous`: the app that was in front before. `requested`: the user asked for Discord in the PiP.
    private func discordCameToFront(pid: pid_t, from previous: NSRunningApplication?, requested: Bool = false) {
        // The parked pop-out, not the PiP's source: that can be another window picked in the menu.
        guard let parked = parker.parkedWindow(), parked.pid == pid else { return }
        let popoutID = parked.id
        let notAsked = requested ? nil : whyNotAsked(from: previous, popoutID: popoutID) // the pointer and clock move on
        // Discord restores its focused window as it comes to the front: look where the focus landed a moment later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let reason = requested ? nil : notAsked ?? self.whyNotAsked(from: previous, popoutID: popoutID, later: true)
                self.showDiscordMainWindowIfFocusIsHidden(pid: pid, popoutID: popoutID, notAsked: reason)
            }
        }
    }

    /// Why Discord came to the front without the user switching to it (nil: they did). macOS brings Discord back by
    /// itself, and the main window must not then pop up or pull the user to another desktop. Not covered (left as
    /// macOS does it): ⌥-clicking Discord in the Dock (it hides the app in front), and switching from a Discord PiP
    /// window or within a second of a desktop change.
    /// `later`: checked again a moment after the switch, when only a hide is still being reported (an app that quits
    /// often hides itself first); an app that quits only then was left by the user, not the reason for the switch.
    private func whyNotAsked(from previous: NSRunningApplication?, popoutID: CGWindowID, later: Bool = false) -> String? {
        if clickedOn(popoutID) { return "a click on the parked pop-out" }
        if Date().timeIntervalSince(spaceChangedAt) < 1 { return "the desktop changed" }
        guard let previous else { return nil }
        if previous.isHidden { return "the app in front was hidden" }
        if later { return nil }
        // LaunchServices reports a quit up to ~0.2 s after the process is gone: ask the system directly too.
        if previous.isTerminated || (kill(previous.processIdentifier, 0) == -1 && errno == ESRCH) {
            return "the app in front quit"
        }
        if previous.processIdentifier == ProcessInfo.processInfo.processIdentifier { return "a Discord PiP window closed" }
        switch previous.bundleIdentifier {
        case "com.apple.loginwindow": return "after loginwindow: the screen was unlocked or the app in front quit"
        case "com.apple.ScreenSaver.Engine": return "the screen saver ended"
        default: return nil
        }
    }

    /// A mouse button went down on the pop-out just now: a click or drag on its parked strip also brings Discord to the
    /// front. (Only where no other window is in front of the strip, such as the Dock.)
    private func clickedOn(_ popoutID: CGWindowID) -> Bool {
        let sinceDown = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        return sinceDown < 0.7
            && NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == Int(popoutID)
    }

    private func showDiscordMainWindowIfFocusIsHidden(pid: pid_t, popoutID: CGWindowID, notAsked: String?,
                                                      retries: Int = 4) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, // the user hasn't moved on already
              AXWindows.canControl(pid: pid), Date().timeIntervalSince(mainWindowShownAt) > 1 else { return }
        // Only while the pop-out is parked (practically all off screen; judged by where it is, not by the parker's
        // state). A pop-out that can be seen is a fine place for the focus.
        guard let frame = WindowScanner.bounds(of: popoutID) else { return }
        guard Displays.visibleFraction(of: frame) < PopoutParker.offScreen else {
            // Shown as a thumbnail of itself: Mission Control is closing (a click on Discord's Dock icon ends it), and
            // the parked pop-out goes back to the edge in a moment. Look again then.
            if retries > 0, parker.looksShownByMissionControl(popoutID, at: frame) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    MainActor.assumeIsolated {
                        self?.showDiscordMainWindowIfFocusIsHidden(pid: pid, popoutID: popoutID, notAsked: notAsked,
                                                                   retries: retries - 1)
                    }
                }
            }
            return
        }
        // The focus is in a Discord window that can be seen (e.g. the main window on this desktop): leave it there.
        if let focused = AXWindows.focusedWindowID(pid: pid), focused != popoutID, WindowScanner.isOnScreen(focused) { return }
        let main = WindowScanner.scan().filter { $0.pid == pid && WindowScanner.looksLikeMainWindow($0) }
            .max { $0.area < $1.area }
        guard let main else {
            if notAsked == nil { parkingLog.notice("Discord came to the front, but it has no main window to show (closed?)") }
            return
        }
        if let notAsked {
            parkingLog.notice("Discord came to the front by itself (\(notAsked, privacy: .public)): main window left alone")
            return
        }
        mainWindowShownAt = Date()
        if !AXWindows.showWindow(main) { parkingLog.notice("Discord came to the front, its main window can't be reached") }
    }

    /// The pop-out is waiting for the user to turn on Stay On Top before it can be parked.
    private func waitingForOnTop(_ t: SourceWindow) -> Bool {
        settings.parkMode == .edge && manualWindowID == nil && !parker.parks(t.id) && t.layer == 0
            && t.onScreen && !WindowScanner.looksLikeMainWindow(t)
    }

    /// Badge on the PiP when Discord is probably not sending new frames.
    private func updateBadge(_ t: SourceWindow) {
        notOnScreenTicks = t.onScreen ? 0 : notOnScreenTicks + 1
        coveredTicks = (t.onScreen && WindowScanner.isCovered(t.id)) ? coveredTicks + 1 : 0
        var text: String?
        if notOnScreenTicks >= 2 {
            text = "⏸ " + L("Discord pop-out is not on screen – video is frozen")
        } else if waitingForOnTop(t) {
            text = "📌 " + L("Turn on Stay On Top in the Pop Out so it can be parked")
        } else if coveredTicks >= 2 {
            text = t.layer == 0 ? "⏸ " + L("Pop-out is covered – turn on Stay On Top") : "⏸ " + L("Pop-out is covered – video is frozen")
        }
        pip.view.showBadge(text)
    }

    /// If no new frames arrive for a while, say so (Discord doesn't render a window that isn't visible, or rendering has stopped).
    private func checkStall(_ target: SourceWindow) {
        guard capture.isRunning else { return }
        let now = Date()
        if let last = lastFrameAt {
            // SCK sends no new frames while the picture doesn't change (e.g. nobody has a camera on): informational only.
            if now.timeIntervalSince(last) > 6, case .live = status { status = .stalled(target.title) }
        } else if let started = captureStartedAt, now.timeIntervalSince(started) > 4 {
            pip.view.showMessage(L("No video from the Discord window.") + "\n" + L("Open Help in the Discord PiP menu."))
            status = .stalled(target.title)
        }
    }

    private func handle(_ frame: CapturedFrame) {
        guard let source else { return }
        lastFrameAt = Date()
        pip.view.display(frame, sourcePointSize: source.bounds.size, crop: effectiveCrop())
        switch status {
        case .live: break
        default: status = .live(source.title)
        }
    }

    private func captureStopped(windowID: CGWindowID, error: Error?) {
        if let error, error.isUserStoppedCapture {
            // The user stopped the capture from the system menu: respect that until they turn the PiP back on.
            settings.enabled = false
            return
        }
        NSLog("Discord PiP: capture of window \(windowID) stopped: \(error?.localizedDescription ?? "-")")
        retryAfter[windowID] = Date().addingTimeInterval(3)
        captureStartedAt = nil
        lastFrameAt = nil
        if let error { status = .error(error.localizedDescription) }
        pip.view.showMessage(L("Connection to the Discord window was lost…"))
    }

    private func stopCapture() {
        if capture.windowID != nil { capture.stop() }
        defer { updateHoverMuteHotKeys() }
        notOnScreenTicks = 0
        coveredTicks = 0
        if source != nil || pip.isVisible {
            source = nil
            pip.view.showBadge(nil)
            pip.view.resetFrames()
            pip.view.showMessage(L("Waiting for video from Discord…"))
            pip.hide()
        }
        captureStartedAt = nil
        lastFrameAt = nil
    }

    private func restartCapture() {
        capture.stop()
        source = nil
        retryAfter.removeAll()
        tick()
    }

    private func updateAspectAndCrop() {
        guard let source else { return }
        let size = source.bounds.size
        let crop = effectiveCrop()
        let c = crop.clamped(to: size)
        let w = size.width - c.left - c.right
        let h = size.height - c.top - c.bottom
        if w > 0, h > 0 { pip.setAspect(w / h) }
        pip.view.updateCrop(crop, sourcePointSize: size)
    }

    private func settingsChanged() {
        updateHoverMuteHotKeys()
        if appliedParkMode != nil, settings.parkMode != appliedParkMode {
            if settings.parkMode == .off { parker.unpark() }
            appliedParkMode = settings.parkMode
        }
        pip.applyAppearance()
        if capture.fps != settings.fps {
            capture.fps = settings.fps
            capture.fpsChanged()
        }
        updateAspectAndCrop()
        pip.layout()
        if settings.enabled != (status != .paused) { tick() }
    }

    // MARK: - Menu bar menu

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        switch status {
        case .live: symbol = "pip.fill"
        case .needsPermission, .error: symbol = "exclamationmark.triangle"
        default: symbol = "pip"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Discord PiP")
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = (status == .paused)
        button.toolTip = "Discord PiP – \(status.text)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: status.text, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if status == .needsPermission {
            menu.addItem(item(L("Allow Screen Recording…"), #selector(openScreenRecordingSettings)))
        }
        if settings.parkMode != .off {
            let canControl = source.map { AXWindows.canControl(pid: $0.pid) } ?? AXWindows.isTrusted
            if !canControl {
                menu.addItem(item("⚠︎ " + L("Allow Discord PiP to control Discord…"), #selector(requestAccessibility)))
            } else if source != nil, let problem = parker.lastProblem {
                let it = NSMenuItem(title: problem, action: nil, keyEquivalent: "")
                it.isEnabled = false
                menu.addItem(it)
            }
            if let src = source, src.layer == 0, parker.parks(src.id) || waitingForOnTop(src) {
                let it = NSMenuItem(title: "📌 " + L("In the pop-out, turn on Stay On Top (the pin)"), action: nil, keyEquivalent: "")
                it.isEnabled = false
                menu.addItem(it)
            }
        }
        menu.addItem(.separator())

        let show = item(L("Show PiP"), #selector(toggleEnabled), key: "p", modifiers: [.control, .option, .command])
        show.state = settings.enabled ? .on : .off
        menu.addItem(show)
        let through = item(L("Clicks pass through the PiP"), #selector(toggleClickThrough), key: "l", modifiers: [.control, .option, .command])
        through.state = settings.clickThrough ? .on : .off
        menu.addItem(through)
        menu.addItem(.separator())

        // Source
        let sourceMenu = NSMenu()
        sourceMenu.autoenablesItems = false
        let auto = item(L("Automatic (Discord call pop-out)"), #selector(selectAutoSource))
        auto.state = manualWindowID == nil ? .on : .off
        sourceMenu.addItem(auto)
        sourceMenu.addItem(.separator())
        let windows = WindowScanner.scan()
        if windows.isEmpty {
            let none = NSMenuItem(title: L("No Discord windows"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            sourceMenu.addItem(none)
        }
        for w in windows {
            let it = item(w.menuLabel, #selector(selectSource(_:)))
            it.representedObject = NSNumber(value: w.id)
            if manualWindowID == w.id { it.state = .on } else if manualWindowID == nil, source?.id == w.id { it.state = .mixed }
            sourceMenu.addItem(it)
        }
        menu.addItem(submenu(L("Video source"), sourceMenu))

        // Pop-out window: where to keep it so Discord keeps rendering it
        let parkMenu = NSMenu()
        parkMenu.autoenablesItems = false
        for mode in ParkMode.allCases {
            let it = item(mode.label, #selector(selectParkMode(_:)))
            it.representedObject = mode.rawValue
            it.state = settings.parkMode == mode ? .on : .off
            parkMenu.addItem(it)
        }
        parkMenu.addItem(.separator())
        let parkNow = item(L("Park the pop-out now"), #selector(parkNow))
        parkNow.isEnabled = autoPopout() != nil && settings.parkMode != .off
        parkMenu.addItem(parkNow)
        let unparkNow = item(L("Bring the pop-out back on screen"), #selector(unparkNow))
        unparkNow.isEnabled = parker.isParked
        parkMenu.addItem(unparkNow)
        let screensForPark = ScreenNames.all()
        if screensForPark.count > 1 {
            let sm = NSMenu()
            sm.autoenablesItems = false
            let auto = item(L("Automatic (not the PiP screen)"), #selector(selectParkScreen(_:)))
            auto.representedObject = ""
            auto.state = settings.parkScreenUUID.isEmpty ? .on : .off
            sm.addItem(auto)
            sm.addItem(.separator())
            for sc in screensForPark where !sc.uuid.isEmpty || NSScreen.primary?.uuidString != nil {
                let uuid = sc.uuid.isEmpty ? (NSScreen.primary?.uuidString ?? "") : sc.uuid
                let it = item(sc.label, #selector(selectParkScreen(_:)))
                it.representedObject = uuid
                it.state = settings.parkScreenUUID == uuid ? .on : .off
                sm.addItem(it)
            }
            parkMenu.addItem(submenu(L("Parking screen"), sm))
        }
        parkMenu.addItem(.separator())
        let hideBars = item(L("Hide Discord's controls in the PiP"), #selector(toggleHideDiscordControls))
        hideBars.state = settings.hideDiscordControls ? .on : .off
        parkMenu.addItem(hideBars)
        menu.addItem(submenu(L("Discord pop-out window"), parkMenu))

        // Corner
        let cornerMenu = NSMenu()
        cornerMenu.autoenablesItems = false
        for c in Corner.allCases {
            let it = item(c.label, #selector(selectCorner(_:)))
            it.representedObject = c.rawValue
            it.state = settings.corner == c ? .on : .off
            cornerMenu.addItem(it)
        }
        menu.addItem(submenu(L("Corner"), cornerMenu))

        // Size
        let sizeMenu = NSMenu()
        sizeMenu.autoenablesItems = false
        for (name, w) in AppSettings.widthPresets {
            let it = item("\(name) (\(Int(w)) pt)", #selector(selectWidth(_:)))
            it.representedObject = NSNumber(value: w)
            it.state = abs(settings.width - w) < 1 ? .on : .off
            sizeMenu.addItem(it)
        }
        menu.addItem(submenu(L("Size"), sizeMenu))

        // Screen
        let screens = ScreenNames.all()
        if screens.count > 1 {
            let screenMenu = NSMenu()
            screenMenu.autoenablesItems = false
            let current = NSScreen.screen(withUUID: settings.screenUUID) == nil ? "" : settings.screenUUID
            for s in screens {
                let it = item(s.label, #selector(selectScreen(_:)))
                it.representedObject = s.uuid
                it.state = s.uuid == current ? .on : .off
                screenMenu.addItem(it)
            }
            menu.addItem(submenu(L("Screen"), screenMenu))
        }

        // Opacity
        let alphaMenu = NSMenu()
        alphaMenu.autoenablesItems = false
        for a in [1.0, 0.9, 0.75, 0.6, 0.45] {
            let it = item("\(Int(a * 100)) %", #selector(selectOpacity(_:)))
            it.representedObject = NSNumber(value: a)
            it.state = abs(settings.opacity - a) < 0.01 ? .on : .off
            alphaMenu.addItem(it)
        }
        menu.addItem(submenu(L("Opacity"), alphaMenu))

        menu.addItem(.separator())
        menu.addItem(item(L("Settings…"), #selector(openSettings), key: ","))
        menu.addItem(item(L("Help"), #selector(openHelp)))
        menu.addItem(.separator())
        menu.addItem(item(L("Quit Discord PiP"), #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        if !key.isEmpty { it.keyEquivalentModifierMask = modifiers }
        return it
    }

    private func submenu(_ title: String, _ sub: NSMenu) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.submenu = sub
        return it
    }

    // MARK: - Actions

    @objc private func toggleEnabled() {
        settings.enabled.toggle()
        tick()
    }

    @objc private func toggleHideDiscordControls() {
        settings.hideDiscordControls.toggle()
        insetsMeasuredAt = .distantPast
        if let src = source { refreshDiscordInsets(src, force: true) }
    }

    @objc private func toggleClickThrough() {
        settings.clickThrough.toggle()
    }

    @objc private func selectAutoSource() {
        if manualWindowID != nil { parker.parkedWindowMayHaveMoved() } // it wasn't watched meanwhile
        manualWindowID = nil
        tick()
    }

    @objc private func selectSource(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? NSNumber else { return }
        manualWindowID = CGWindowID(n.uint32Value)
        if !settings.enabled { settings.enabled = true }
        tick()
    }

    @objc private func selectParkMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = ParkMode(rawValue: raw) else { return }
        settings.parkMode = mode
        if mode != .off, !(source.map { AXWindows.canControl(pid: $0.pid) } ?? AXWindows.isTrusted) { AXWindows.requestTrust() }
        tick()
    }

    /// The pop-out that may be moved: picked automatically (not a manually picked source), never the main Discord window.
    private func autoPopout() -> SourceWindow? {
        guard manualWindowID == nil, let src = source, !WindowScanner.looksLikeMainWindow(src) else { return nil }
        return src
    }

    @objc private func parkNow() {
        guard let src = autoPopout() else { return }
        if !AXWindows.canControl(pid: src.pid) { requestAccessibility(); return }
        parker.forcePark(popout: src, allWindows: lastWindows, pipDisplay: pip.targetScreen()?.displayID,
                         preferredUUID: settings.parkScreenUUID)
    }

    @objc private func unparkNow() {
        parker.unpark(keepOut: true)
    }

    @objc private func selectParkScreen(_ sender: NSMenuItem) {
        guard let uuid = sender.representedObject as? String else { return }
        settings.parkScreenUUID = uuid
        // move the window that is actually parked
        if let id = parker.parkedWindowID(), let w = lastWindows.first(where: { $0.id == id }) {
            parker.forcePark(popout: w, allWindows: lastWindows, pipDisplay: pip.targetScreen()?.displayID, preferredUUID: uuid)
        }
    }

    @objc private func requestAccessibility() {
        AXWindows.requestTrust()
        AXWindows.openSettings()
    }

    @objc private func selectCorner(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let c = Corner(rawValue: raw) else { return }
        settings.corner = c
        settings.offsetX = AppSettings.defaultMargin
        settings.offsetY = AppSettings.defaultMargin
    }

    @objc private func selectWidth(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? NSNumber else { return }
        settings.width = n.doubleValue
        pip.collapse()
    }

    @objc private func selectScreen(_ sender: NSMenuItem) {
        guard let uuid = sender.representedObject as? String else { return }
        settings.screenUUID = uuid
    }

    @objc private func selectOpacity(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? NSNumber else { return }
        settings.opacity = n.doubleValue
    }

    /// Bring Discord to the front (like clicking its Dock icon), e.g. to mute the microphone. Its main window comes
    /// forward even if Discord was already in front with the focus in the parked pop-out (no activation then).
    @objc private func openDiscord() {
        let running = NSWorkspace.shared.runningApplications.first { app in
            if let pid = source?.pid { return app.processIdentifier == pid }
            return app.bundleIdentifier.map(WindowScanner.discordBundleIDs.contains) ?? false
        }
        let url = running?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.hnc.Discord")
        guard let url else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { [weak self] app, _ in
            guard let pid = app?.processIdentifier else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.discordCameToFront(pid: pid, from: nil, requested: true) }
            }
        }
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    /// Help.html is localized (Resources/<lang>.lproj); Bundle picks the copy for the user's language.
    @objc private func openHelp() {
        if let url = Bundle.main.url(forResource: "Help", withExtension: "html") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openScreenRecordingSettings() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
