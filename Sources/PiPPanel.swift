import AppKit
import QuartzCore

/// Borderless floating window: on every Space, above full-screen apps, never takes focus.
/// Stays visible when the whole screen is shared (sharingType stays .readOnly).
final class PiPPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true // this resets level to .floating, so level is set afterwards
        level = PiPPanel.normalLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false // we move the window ourselves (to snap it to corners)
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none
        title = "Discord PiP"
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// 22 = mainMenu − 2: above Discord's "Stay On Top" window (3), the system PiP (19) and the Dock (20),
    /// below Notification Center (23), the menu bar (24) and menus (101).
    static let normalLevel = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 2)
    /// Above everything, including full-screen video (but it also covers menus).
    static let topLevel = NSWindow.Level.screenSaver
}

@MainActor
protocol PiPViewDelegate: AnyObject {
    var pipAspect: CGFloat { get }
    var pipAnchorIsRight: Bool { get }
    var pipAnchorIsTop: Bool { get }
    /// `resized`: the size changed (edge/grip), not just the position.
    func pipViewDidFinishDragging(_ view: PiPView, resized: Bool)
    func pipViewDidDoubleClick(_ view: PiPView)
    func pipView(_ view: PiPView, scaleBy factor: CGFloat)
    func pipViewCloseClicked(_ view: PiPView)
    func pipViewClickThroughClicked(_ view: PiPView)
    func pipViewSettingsClicked(_ view: PiPView)
    func pipViewOpenDiscordClicked(_ view: PiPView)
    func pipViewMicClicked(_ view: PiPView)
    func pipViewCameraClicked(_ view: PiPView)
    func pipViewHangupConfirmed(_ view: PiPView)
    /// Screen sharing: starts on the second click (Discord shares immediately), stops with a single click.
    func pipViewShareConfirmed(_ view: PiPView)
    func pipViewStopShareClicked(_ view: PiPView)
    /// The mouse entered / left the PiP (refresh the mic and camera state).
    func pipView(_ view: PiPView, hoverChanged inside: Bool)
    /// Single click in the picture (after the double-click interval), unit coordinates, origin at top left.
    func pipView(_ view: PiPView, clickedAtUnit point: CGPoint)
    /// Mouse "Back" button (button 4) over the PiP.
    func pipViewBackMouseButton(_ view: PiPView)
}

/// State of the call buttons in the PiP (nil = Discord's button wasn't found, so ours isn't shown).
struct CallButtonsState: Equatable {
    var micMuted: Bool?
    var cameraOn: Bool?
    var streaming: Bool? = nil
    var canDisconnect: Bool
}

/// Button that also reacts to the first click in an inactive window. The second click of a double click is
/// ignored, so a double click can't "arm" and confirm screen sharing or hanging up in one go.
private final class OverlayButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount < 2 else { return }
        super.mouseDown(with: event)
    }
}

/// Shows frames (IOSurface) with rounded corners; handles moving, resizing and the hover buttons.
@MainActor
final class PiPView: NSView {
    weak var delegate: PiPViewDelegate?

    private let videoLayer = CALayer()
    private let messageLayer = CATextLayer()
    private let badgeLayer = CALayer()
    private let badgeText = CATextLayer()
    private let controls = NSView()
    private let grip = NSImageView()
    private let callBar = NSView()
    private var micHolder: NSView?, micButton: NSButton?
    private var cameraHolder: NSView?, cameraButton: NSButton?
    private var hangupHolder: NSView?, hangupButton: NSButton?
    private var hangupArmed = false
    private var hangupDisarm: DispatchWorkItem?
    private var shareHolder: NSView?, shareButton: NSButton?
    private var shareArmed = false
    private var shareDisarm: DispatchWorkItem?
    private var shareArmedAt = Date.distantPast
    private var hangupArmedAt = Date.distantPast
    /// After a share/stop press the button ignores clicks until Discord changes state (or 1.5 s pass).
    private var shareLockedUntil = Date.distantPast
    private var controlsShown = false
    private var callState = CallButtonsState(micMuted: nil, cameraOn: nil, canDisconnect: false)

    /// Size of the hover buttons (large enough to hit easily on a small PiP).
    static let buttonSize: CGFloat = 34
    static let symbolSize: CGFloat = 15
    static let buttonGap: CGFloat = 6
    private var trackingArea: NSTrackingArea?

    private var hasFrame = false
    private var lastFrame: CapturedFrame?
    private var sourcePointSize: CGSize = .zero
    private var crop = CropInsets()

    private enum DragMode { case none, move, resize(Edges) }
    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }

    private var dragMode: DragMode = .none
    private var pendingClick: DispatchWorkItem?
    private var dragStartMouse: NSPoint = .zero
    private var dragStartFrame: NSRect = .zero
    private var didDrag = false
    private let edgeHotZone: CGFloat = 10
    static let minWidth: CGFloat = 160

    var cornerRadius: CGFloat = 12 {
        didSet { layer?.cornerRadius = cornerRadius; window?.invalidateShadow() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        guard let root = layer else { return }
        // Must not be fully opaque: macOS would then treat the Discord window under the PiP as occluded,
        // and Discord doesn't render occluded windows. (IOSurface frames don't count as opaque.)
        root.backgroundColor = NSColor(white: 0, alpha: 0.9).cgColor
        root.cornerRadius = cornerRadius
        root.cornerCurve = .continuous
        root.masksToBounds = true

        let noAnim: [String: CAAction] = [
            "contents": NSNull(), "contentsRect": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "frame": NSNull(), "hidden": NSNull(), "string": NSNull(),
        ]
        videoLayer.contentsGravity = .resizeAspect
        videoLayer.actions = noAnim
        videoLayer.isOpaque = false
        root.addSublayer(videoLayer)

        messageLayer.actions = noAnim
        messageLayer.alignmentMode = .center
        messageLayer.isWrapped = true
        messageLayer.fontSize = 13
        messageLayer.foregroundColor = NSColor(white: 1, alpha: 0.75).cgColor
        messageLayer.contentsScale = 2
        root.addSublayer(messageLayer)

        badgeLayer.actions = noAnim
        badgeLayer.backgroundColor = NSColor(white: 0, alpha: 0.7).cgColor
        badgeLayer.cornerRadius = 7
        badgeLayer.isHidden = true
        badgeText.actions = noAnim
        badgeText.alignmentMode = .center
        badgeText.fontSize = 11
        badgeText.foregroundColor = NSColor(white: 1, alpha: 0.95).cgColor
        badgeText.contentsScale = 2
        badgeText.truncationMode = .end
        badgeLayer.addSublayer(badgeText)
        root.addSublayer(badgeLayer)

        setupControls()
        showMessage(L("Waiting for video from Discord…"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Invisible buttons (before hover) must not receive clicks: the click goes to the PiP (for moving).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        if !controlsShown, let v, v !== self, v.isDescendant(of: controls) || v.isDescendant(of: callBar) { return self }
        return v
    }

    /// Hide the buttons immediately (PiP hidden, click-through turned on...), without waiting for mouseExited.
    func resetHover() {
        setControlsVisible(false)
    }

    // MARK: - Frame display

    func showMessage(_ text: String?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        messageLayer.string = text
        messageLayer.isHidden = (text == nil)
        CATransaction.commit()
    }

    /// Brief ring at the click location (the click was forwarded to Discord).
    func flashClick(at unit: CGPoint) {
        guard let root = layer else { return }
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -16, y: -16, width: 32, height: 32), transform: nil)
        ring.position = CGPoint(x: unit.x * bounds.width, y: (1 - unit.y) * bounds.height)
        ring.fillColor = NSColor(white: 1, alpha: 0.22).cgColor
        ring.strokeColor = NSColor(white: 1, alpha: 0.9).cgColor
        ring.lineWidth = 2
        root.addSublayer(ring)
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.5; scale.toValue = 1.5
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1; fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.35
        ring.opacity = 0
        ring.add(group, forKey: "flash")
        CATransaction.commit()
    }

    /// Small label at the bottom of the PiP over the last frame (e.g. when Discord pauses the video). nil = hide.
    func showBadge(_ text: String?) {
        guard (badgeText.string as? String) != text else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        badgeText.string = text
        badgeLayer.isHidden = (text == nil)
        CATransaction.commit()
        needsLayout = true
    }

    func resetFrames() {
        hasFrame = false
        lastFrame = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        CATransaction.commit()
    }

    var showsVideo: Bool { hasFrame }

    func display(_ frame: CapturedFrame, sourcePointSize: CGSize, crop: CropInsets) {
        lastFrame = frame
        self.sourcePointSize = sourcePointSize
        self.crop = crop
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = frame.surface
        videoLayer.contentsRect = contentsRect(for: frame)
        CATransaction.commit()
        if !hasFrame {
            hasFrame = true
            showMessage(nil)
        }
    }

    /// Reapply the crop to the last frame (when the setting changes).
    func updateCrop(_ crop: CropInsets, sourcePointSize: CGSize) {
        self.crop = crop
        self.sourcePointSize = sourcePointSize
        guard let lastFrame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contentsRect = contentsRect(for: lastFrame)
        CATransaction.commit()
    }

    /// contentsRect in the image's unit coordinates (CALayer on macOS: y grows upward, 0 = bottom of the image).
    private func contentsRect(for frame: CapturedFrame) -> CGRect {
        let W = frame.pixelSize.width, H = frame.pixelSize.height
        guard W > 0, H > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let content = frame.contentPixelRect // origin at top left, in buffer pixels
        let src = frame.sourcePointSize ?? (sourcePointSize.width > 0 ? sourcePointSize : content.size)
        let kx = content.width / max(1, src.width)
        let ky = content.height / max(1, src.height)
        let c = crop.clamped(to: src)
        let left = content.minX + c.left * kx
        let right = content.maxX - c.right * kx
        let top = content.minY + c.top * ky
        let bottom = content.maxY - c.bottom * ky
        guard right - left >= 2, bottom - top >= 2 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(x: left / W, y: (H - bottom) / H, width: (right - left) / W, height: (bottom - top) / H)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        let textH: CGFloat = 40
        messageLayer.frame = CGRect(x: 12, y: (bounds.height - textH) / 2, width: max(0, bounds.width - 24), height: textH)
        if let text = badgeText.string as? String {
            let font = NSFont.systemFont(ofSize: badgeText.fontSize)
            let textW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
            let w = min(bounds.width - 16, textW + 16)
            let h: CGFloat = 20
            // while the call buttons are visible, the label goes above them
            let y: CGFloat = (controlsShown && !callBar.isHidden) ? callBar.frame.maxY + 6 : 8
            badgeLayer.frame = CGRect(x: (bounds.width - w) / 2, y: y, width: w, height: h)
            badgeText.frame = CGRect(x: 8, y: 3, width: w - 16, height: h - 5)
        }
        CATransaction.commit()
        layoutControls()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        messageLayer.contentsScale = scale
        badgeText.contentsScale = scale
    }

    // MARK: - Buttons (shown while the mouse is over the PiP)

    private static let buttonBackground = NSColor(white: 0, alpha: 0.55)
    private static let offBackground = NSColor(srgbRed: 0.85, green: 0.2, blue: 0.22, alpha: 0.85)

    private func makeButton(symbol: String, tip: String, action: Selector) -> (holder: NSView, button: NSButton) {
        let size = PiPView.buttonSize
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        holder.wantsLayer = true
        holder.layer?.backgroundColor = PiPView.buttonBackground.cgColor
        holder.layer?.cornerRadius = size / 2
        let b = OverlayButton(frame: holder.bounds)
        b.isBordered = false
        b.bezelStyle = .shadowlessSquare
        b.imagePosition = .imageOnly
        b.image = PiPView.symbol(symbol, tip)
        b.contentTintColor = .white
        b.toolTip = tip
        b.target = self
        b.action = action
        b.autoresizingMask = [.width, .height]
        holder.addSubview(b)
        return (holder, b)
    }

    private static func symbol(_ name: String, _ description: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .semibold))
    }

    private func setupControls() {
        let step = PiPView.buttonSize + PiPView.buttonGap
        controls.wantsLayer = true
        controls.alphaValue = 0
        let close = makeButton(symbol: "xmark", tip: L("Hide PiP (⌃⌥⌘P to show it again)"), action: #selector(closeClicked))
        let through = makeButton(symbol: "cursorarrow.motionlines", tip: L("Let clicks pass through PiP (⌃⌥⌘L to undo)"), action: #selector(clickThroughClicked))
        let gear = makeButton(symbol: "gearshape.fill", tip: L("Settings"), action: #selector(settingsClicked))
        let discord = makeButton(symbol: "arrow.up.forward.app", tip: L("Open Discord"), action: #selector(openDiscordClicked))
        let top = [close, through, gear, discord]
        for (i, v) in top.enumerated() {
            v.holder.frame.origin = NSPoint(x: CGFloat(i) * step, y: 0)
            controls.addSubview(v.holder)
        }
        controls.frame = NSRect(x: 0, y: 0, width: CGFloat(top.count) * step - PiPView.buttonGap, height: PiPView.buttonSize)
        addSubview(controls)

        // Discord call buttons (bottom center)
        callBar.wantsLayer = true
        callBar.alphaValue = 0
        let mic = makeButton(symbol: "mic.fill", tip: L("Microphone (Discord Mute)"), action: #selector(micClicked))
        let cam = makeButton(symbol: "web.camera.fill", tip: L("Camera (Discord Camera)"), action: #selector(cameraClicked))
        let share = makeButton(symbol: "display", tip: L("Share screen (click, then click again)"), action: #selector(shareClicked))
        let hang = makeButton(symbol: "phone.down.fill", tip: L("End call (click, then click again)"), action: #selector(hangupClicked))
        hang.holder.layer?.backgroundColor = PiPView.offBackground.cgColor
        (micHolder, micButton) = mic
        (cameraHolder, cameraButton) = cam
        (shareHolder, shareButton) = share
        (hangupHolder, hangupButton) = hang
        addSubview(callBar)
        for v in [mic.holder, cam.holder, share.holder, hang.holder] { callBar.addSubview(v) }
        applyCallState()

        grip.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: L("Resize"))?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: PiPView.symbolSize, weight: .bold))
        grip.contentTintColor = NSColor(white: 1, alpha: 0.85)
        grip.wantsLayer = true
        grip.layer?.backgroundColor = NSColor(white: 0, alpha: 0.45).cgColor
        grip.layer?.cornerRadius = 13
        grip.frame = NSRect(x: 0, y: 0, width: 26, height: 26)
        grip.alphaValue = 0
        addSubview(grip)
    }

    /// Mic/camera state from Discord (refreshed on hover and after a click).
    func setCallState(_ state: CallButtonsState) {
        guard state != callState else { return }
        if state.streaming != callState.streaming { shareLockedUntil = .distantPast } // Discord changed the state
        callState = state
        applyCallState()
        needsLayout = true
    }

    private func applyCallState() {
        if let muted = callState.micMuted {
            micHolder?.isHidden = false
            micButton?.image = PiPView.symbol(muted ? "mic.slash.fill" : "mic.fill", L("Microphone"))
            micButton?.toolTip = muted ? L("Microphone is muted – click to unmute") : L("Mute microphone")
            micHolder?.layer?.backgroundColor = (muted ? PiPView.offBackground : PiPView.buttonBackground).cgColor
        } else {
            micHolder?.isHidden = true
        }
        if let on = callState.cameraOn {
            cameraHolder?.isHidden = false
            cameraButton?.image = PiPView.symbol(on ? "web.camera.fill" : "web.camera", L("Camera"))
            cameraButton?.toolTip = on ? L("Turn off camera") : L("Camera is off – click to turn it on")
            cameraHolder?.layer?.backgroundColor = (on ? PiPView.buttonBackground : PiPView.offBackground).cgColor
        } else {
            cameraHolder?.isHidden = true
        }
        if let live = callState.streaming {
            shareHolder?.isHidden = false
            if !shareArmed {
                shareButton?.image = PiPView.symbol(live ? "rectangle.on.rectangle.slash" : "display", L("Screen sharing"))
                    ?? PiPView.symbol("display", L("Screen sharing"))
                shareButton?.toolTip = live ? L("You're sharing your screen – click to stop") : L("Share screen (click, then click again)")
                shareHolder?.layer?.backgroundColor = (live ? PiPView.offBackground : PiPView.buttonBackground).cgColor
            }
            if live { disarmShare() }
        } else {
            shareHolder?.isHidden = true
            disarmShare()
        }
        hangupHolder?.isHidden = !callState.canDisconnect
        if !callState.canDisconnect { disarmHangup() }
        let visible = [micHolder, cameraHolder, shareHolder, hangupHolder].compactMap { $0 }.filter { !$0.isHidden }
        callBar.isHidden = visible.isEmpty
        let step = PiPView.buttonSize + PiPView.buttonGap + 3
        for (i, v) in visible.enumerated() { v.frame.origin = NSPoint(x: CGFloat(i) * step, y: 0) }
        callBar.frame.size = NSSize(width: max(0, CGFloat(visible.count) * step - PiPView.buttonGap - 3), height: PiPView.buttonSize)
    }

    private func disarmHangup() {
        hangupDisarm?.cancel()
        hangupDisarm = nil
        guard hangupArmed else { return }
        hangupArmed = false
        hangupButton?.image = PiPView.symbol("phone.down.fill", L("End call"))
        hangupButton?.toolTip = L("End call (click, then click again)")
        hangupHolder?.layer?.backgroundColor = PiPView.offBackground.cgColor
    }

    private func disarmShare() {
        shareDisarm?.cancel()
        shareDisarm = nil
        guard shareArmed else { return }
        shareArmed = false
        let live = callState.streaming == true
        shareButton?.image = PiPView.symbol(live ? "rectangle.on.rectangle.slash" : "display", L("Screen sharing"))
            ?? PiPView.symbol("display", L("Screen sharing"))
        shareButton?.toolTip = live ? L("You're sharing your screen – click to stop") : L("Share screen (click, then click again)")
        shareHolder?.layer?.backgroundColor = (live ? PiPView.offBackground : PiPView.buttonBackground).cgColor
    }

    private func layoutControls() {
        let pad: CGFloat = 8
        controls.frame.origin = NSPoint(x: pad, y: bounds.height - controls.frame.height - pad)
        callBar.frame.origin = NSPoint(x: ((bounds.width - callBar.frame.width) / 2).rounded(), y: pad)
        // The resize grip sits in the corner opposite the one the PiP is anchored to.
        let right = !(delegate?.pipAnchorIsRight ?? true)
        let top = !(delegate?.pipAnchorIsTop ?? true)
        let x = right ? bounds.width - grip.frame.width - 4 : 4
        let y = top ? bounds.height - grip.frame.height - 4 : 4
        grip.frame.origin = NSPoint(x: x, y: y)
        if top && !right {
            // don't overlap the buttons at the top left
            grip.frame.origin.y = bounds.height - controls.frame.height - pad - grip.frame.height - 6
        }
    }

    private func setControlsVisible(_ visible: Bool) {
        guard visible != controlsShown else { return }
        controlsShown = visible
        if !visible { disarmHangup(); disarmShare() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            controls.animator().alphaValue = visible ? 1 : 0
            callBar.animator().alphaValue = visible ? 1 : 0
            grip.animator().alphaValue = visible ? 1 : 0
        }
        needsLayout = true
        delegate?.pipView(self, hoverChanged: visible)
    }

    @objc private func micClicked() { delegate?.pipViewMicClicked(self) }
    @objc private func cameraClicked() { delegate?.pipViewCameraClicked(self) }

    /// Screen sharing: while sharing, one click stops it; otherwise the first click "arms" it (3 s), the second shares.
    @objc private func shareClicked() {
        guard Date() >= shareLockedUntil else { return } // waiting for Discord to change state
        if callState.streaming == true {
            disarmShare()
            shareLockedUntil = Date().addingTimeInterval(1.5)
            delegate?.pipViewStopShareClicked(self)
            return
        }
        if shareArmed {
            // the second click must be separate (not part of a double click)
            guard Date().timeIntervalSince(shareArmedAt) >= 0.3 else { return }
            disarmShare()
            shareLockedUntil = Date().addingTimeInterval(1.5)
            delegate?.pipViewShareConfirmed(self)
            return
        }
        shareArmed = true
        shareArmedAt = Date()
        shareButton?.image = PiPView.symbol("display.trianglebadge.exclamationmark", L("Share screen"))
            ?? PiPView.symbol("display", L("Share screen"))
        shareButton?.toolTip = L("Click again to share your screen (Discord shares the last selected screen/window)")
        shareHolder?.layer?.backgroundColor = NSColor(srgbRed: 0.2, green: 0.55, blue: 1, alpha: 1).cgColor
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.disarmShare() }
        }
        shareDisarm = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// The first click "arms" the button (3 s), the second ends the call.
    @objc private func hangupClicked() {
        if hangupArmed {
            guard Date().timeIntervalSince(hangupArmedAt) >= 0.3 else { return } // not part of a double click
            disarmHangup()
            delegate?.pipViewHangupConfirmed(self)
            return
        }
        hangupArmed = true
        hangupArmedAt = Date()
        hangupButton?.image = PiPView.symbol("phone.down.circle.fill", L("End call"))
        hangupButton?.toolTip = L("Click again to end the call")
        hangupHolder?.layer?.backgroundColor = NSColor(srgbRed: 1, green: 0.1, blue: 0.1, alpha: 1).cgColor
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.disarmHangup() }
        }
        hangupDisarm = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    @objc private func closeClicked() { delegate?.pipViewCloseClicked(self) }
    @objc private func clickThroughClicked() { delegate?.pipViewClickThroughClicked(self) }
    @objc private func settingsClicked() { delegate?.pipViewSettingsClicked(self) }
    @objc private func openDiscordClicked() { delegate?.pipViewOpenDiscordClicked(self) }

    // MARK: - Mouse: hover, moving, resizing

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        // After moving/resizing or hiding, mouseExited can be skipped: sync with the actual mouse position.
        syncHoverWithMouse()
    }

    /// Shows or hides the buttons according to the actual mouse position (mouseExited can be skipped).
    func syncHoverWithMouse() {
        guard case .none = dragMode, let window else { return }
        let inside = window.isVisible && !window.ignoresMouseEvents
            && bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        setControlsVisible(inside)
    }

    override func mouseEntered(with event: NSEvent) { setControlsVisible(true) }

    override func mouseExited(with event: NSEvent) {
        if case .none = dragMode { setControlsVisible(false) }
        NSCursor.arrow.set()
    }


    override func mouseMoved(with event: NSEvent) {
        updateCursor(for: edges(at: convert(event.locationInWindow, from: nil)))
    }

    private func edges(at p: NSPoint) -> Edges {
        var e: Edges = []
        if p.x <= edgeHotZone { e.insert(.left) }
        if p.x >= bounds.width - edgeHotZone { e.insert(.right) }
        if p.y <= edgeHotZone { e.insert(.bottom) }
        if p.y >= bounds.height - edgeHotZone { e.insert(.top) }
        if grip.alphaValue > 0, grip.frame.insetBy(dx: -4, dy: -4).contains(p) {
            e = []
            e.insert(grip.frame.midX > bounds.midX ? .right : .left)
            e.insert(grip.frame.midY > bounds.midY ? .top : .bottom)
        }
        return e
    }

    private func updateCursor(for e: Edges) {
        if e.isEmpty { NSCursor.arrow.set(); return }
        if #available(macOS 15.0, *) {
            let pos: NSCursor.FrameResizePosition
            switch (e.contains(.top), e.contains(.bottom), e.contains(.left), e.contains(.right)) {
            case (true, _, true, _): pos = .topLeft
            case (true, _, _, true): pos = .topRight
            case (_, true, true, _): pos = .bottomLeft
            case (_, true, _, true): pos = .bottomRight
            case (true, _, _, _): pos = .top
            case (_, true, _, _): pos = .bottom
            case (_, _, true, _): pos = .left
            default: pos = .right
            }
            NSCursor.frameResize(position: pos, directions: .all).set()
        } else {
            if e.contains(.left) || e.contains(.right) { NSCursor.resizeLeftRight.set() } else { NSCursor.resizeUpDown.set() }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            pendingClick?.cancel() // double click: the first click doesn't go to Discord
            pendingClick = nil
            dragMode = .none
            didDrag = false // a slightly "shaky" double click is not a drag
            dragStartMouse = NSEvent.mouseLocation
            delegate?.pipViewDidDoubleClick(self)
            return
        }
        let e = edges(at: convert(event.locationInWindow, from: nil))
        dragMode = e.isEmpty ? .move : .resize(e)
        dragStartMouse = NSEvent.mouseLocation
        dragStartFrame = window.frame
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let m = NSEvent.mouseLocation
        let dx = m.x - dragStartMouse.x
        let dy = m.y - dragStartMouse.y
        if case .none = dragMode { return }
        if !didDrag, hypot(dx, dy) < 2 { return }
        didDrag = true
        let s = dragStartFrame
        switch dragMode {
        case .none:
            return
        case .move:
            window.setFrameOrigin(NSPoint(x: s.minX + dx, y: s.minY + dy))
        case .resize(let e):
            let aspect = max(0.1, delegate?.pipAspect ?? (16.0 / 9.0))
            var w = s.width
            if e.contains(.right) { w += dx } else if e.contains(.left) { w -= dx }
            else if e.contains(.top) { w += dy * aspect } else if e.contains(.bottom) { w -= dy * aspect }
            let vf = (window.screen ?? NSScreen.primary)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 4000, height: 4000)
            w = min(max(w, PiPView.minWidth), vf.width * 0.95, (vf.height * 0.95 * aspect).rounded())
            let h = (w / aspect).rounded()
            let anchorRight = delegate?.pipAnchorIsRight ?? true
            let anchorTop = delegate?.pipAnchorIsTop ?? true
            let x: CGFloat
            if e.contains(.left) { x = s.maxX - w }
            else if e.contains(.right) { x = s.minX }
            else { x = anchorRight ? s.maxX - w : s.minX }
            let y: CGFloat
            if e.contains(.bottom) { y = s.maxY - h }
            else if e.contains(.top) { y = s.minY }
            else { y = anchorTop ? s.maxY - h : s.minY } // left/right edge: keep the anchored corner in place
            window.setFrame(NSRect(x: x, y: y, width: w, height: h).integral, display: true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = didDrag
        let wasMove: Bool
        if case .move = dragMode { wasMove = true } else { wasMove = false }
        dragMode = .none
        didDrag = false
        if wasDragging { delegate?.pipViewDidFinishDragging(self, resized: !wasMove) }
        // Plain click (no drag, not on an edge): forward it to Discord once the double-click interval has passed.
        if !wasDragging, wasMove, event.clickCount == 1, bounds.width > 0, bounds.height > 0 {
            let p = convert(event.locationInWindow, from: nil)
            let unit = CGPoint(x: min(1, max(0, p.x / bounds.width)), y: min(1, max(0, 1 - p.y / bounds.height)))
            pendingClick?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingClick = nil
                    self.delegate?.pipView(self, clickedAtUnit: unit)
                }
            }
            pendingClick = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if !inside { setControlsVisible(false) }
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 3 { delegate?.pipViewBackMouseButton(self) } else { super.otherMouseDown(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.004 : event.scrollingDeltaY * 0.05
        guard abs(delta) > 0.0001 else { return }
        delegate?.pipView(self, scaleBy: 1 + max(-0.3, min(0.3, delta)))
    }

    override func magnify(with event: NSEvent) {
        delegate?.pipView(self, scaleBy: 1 + max(-0.3, min(0.3, event.magnification)))
    }
}
