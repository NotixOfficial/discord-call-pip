import AppKit

/// Manages the PiP window: position (corner + offset), size, opacity, click-through, snapping to corners.
@MainActor
final class PiPController: PiPViewDelegate {
    let panel: PiPPanel
    let view: PiPView
    private let settings = AppSettings.shared

    /// Width/height ratio of the displayed (cropped) content.
    private(set) var aspect: CGFloat = 16.0 / 9.0
    /// Temporary enlargement (double click); not saved.
    private var expanded = false
    private var hoverTimer: Timer?
    private var faded = false

    var onCloseClicked: (() -> Void)?
    var onClickThroughClicked: (() -> Void)?
    var onSettingsClicked: (() -> Void)?
    var onOpenDiscordClicked: (() -> Void)?
    var onMicClicked: (() -> Void)?
    var onCameraClicked: (() -> Void)?
    var onHangup: (() -> Void)?
    var onShareStart: (() -> Void)?
    var onShareStop: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    /// Click in the PiP (single, without dragging): point in the image's unit coordinates (0…1, origin at top left).
    var onClicked: ((CGPoint) -> Void)?
    var onBackMouseButton: (() -> Void)?

    private let snapDistance: CGFloat = 40
    private let maxScreenFraction: CGFloat = 0.95

    init() {
        let initial = NSRect(x: 0, y: 0, width: 360, height: 203)
        view = PiPView(frame: initial)
        panel = PiPPanel(contentRect: initial)
        panel.contentView = view
        view.delegate = self
        applyAppearance()
    }

    var isVisible: Bool { panel.isVisible }

    func show() {
        guard !panel.isVisible else { return }
        layout()
        panel.orderFrontRegardless()
        updateHoverTimer()
    }

    func hide() {
        guard panel.isVisible else { return }
        view.resetHover()
        panel.orderOut(nil)
        updateHoverTimer()
    }

    /// At most 0.99: to macOS, a fully opaque window would "occlude" the Discord pop-out beneath it.
    private var baseAlpha: CGFloat { min(0.99, max(0.05, CGFloat(settings.opacity))) }

    func applyAppearance() {
        if settings.clickThrough, !panel.ignoresMouseEvents { view.resetHover() } // mouseExited won't arrive
        panel.ignoresMouseEvents = settings.clickThrough
        let level = settings.aboveEverything ? PiPPanel.topLevel : PiPPanel.normalLevel
        if panel.level != level { panel.level = level }
        view.cornerRadius = CGFloat(settings.cornerRadius)
        faded = false
        panel.alphaValue = baseAlpha
        updateHoverTimer()
    }

    func setAspect(_ newAspect: CGFloat) {
        guard newAspect.isFinite, newAspect > 0.05 else { return }
        if abs(newAspect - aspect) / aspect < 0.003 { return }
        aspect = newAspect
        layout()
    }

    func targetScreen() -> NSScreen? {
        NSScreen.screen(withUUID: settings.screenUUID) ?? NSScreen.primary
    }

    /// Width that actually fits on the screen (height too) at the current aspect ratio.
    private func fittedWidth(_ w: CGFloat, in vf: CGRect) -> CGFloat {
        min(max(w, PiPView.minWidth), vf.width * maxScreenFraction, (vf.height * maxScreenFraction * aspect).rounded())
    }

    /// Enlarged PiP: the saved enlarged width, or double the normal width.
    private var bigWidth: CGFloat {
        settings.bigWidth > 0 ? CGFloat(settings.bigWidth) : CGFloat(settings.width) * 2
    }

    /// The width the PiP should have right now (normal or enlarged).
    private var wantedWidth: CGFloat { expanded ? bigWidth : CGFloat(settings.width) }

    /// If the normal size is stretched past the enlarged one (or the enlarged one shrunk below normal),
    /// the enlarged size resets to "auto" (2×).
    private func keepBigLargerThanNormal() {
        if settings.bigWidth > 0, settings.bigWidth <= settings.width { settings.bigWidth = 0 }
    }

    /// Return to the normal size (e.g. when a size is picked from the menu).
    func collapse() {
        guard expanded else { return }
        expanded = false
        layout(animated: true)
    }

    /// Place the window according to the settings (corner, offset, width, aspect ratio).
    func layout(animated: Bool = false) {
        guard let screen = targetScreen() else { return }
        let vf = screen.visibleFrame
        let w = fittedWidth(wantedWidth, in: vf)
        let h = (w / aspect).rounded()
        let dx = CGFloat(settings.offsetX), dy = CGFloat(settings.offsetY)
        var x = settings.corner.isRight ? vf.maxX - dx - w : vf.minX + dx
        var y = settings.corner.isTop ? vf.maxY - dy - h : vf.minY + dy
        x = min(max(x, vf.minX), vf.maxX - w)
        y = min(max(y, vf.minY), vf.maxY - h)
        let frame = NSRect(x: x, y: y, width: w, height: h).integral
        if frame != panel.frame {
            panel.setFrame(frame, display: true, animate: animated && panel.isVisible)
            panel.invalidateShadow()
        }
        view.needsLayout = true
    }

    // MARK: - PiPViewDelegate

    var pipAspect: CGFloat { aspect }
    var pipAnchorIsRight: Bool { settings.corner.isRight }
    var pipAnchorIsTop: Bool { settings.corner.isTop }

    /// After moving/resizing: anchor to the nearest corner of the screen the PiP is on.
    func pipViewDidFinishDragging(_ view: PiPView, resized: Bool) {
        let f = panel.frame
        let center = NSPoint(x: f.midX, y: f.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? targetScreen() else { return }
        let vf = screen.visibleFrame
        let right = center.x >= vf.midX
        let top = center.y >= vf.midY
        var dx = right ? vf.maxX - f.maxX : f.minX - vf.minX
        var dy = top ? vf.maxY - f.maxY : f.minY - vf.minY
        if dx < snapDistance { dx = AppSettings.defaultMargin }
        if dy < snapDistance { dy = AppSettings.defaultMargin }
        let corner: Corner = top ? (right ? .topRight : .topLeft) : (right ? .bottomRight : .bottomLeft)

        // Resizing changes only the current size: the normal (default) one or the enlarged one,
        // and only after a real resize (not after moving to another screen, where the width was merely fitted).
        let widthChanged = resized && abs(f.width - fittedWidth(wantedWidth, in: vf)) > 1
        if widthChanged {
            if expanded { settings.bigWidth = Double(f.width) } else { settings.width = Double(f.width) }
            keepBigLargerThanNormal()
        }
        settings.corner = corner
        settings.offsetX = Double(max(0, dx))
        settings.offsetY = Double(max(0, dy))
        settings.screenUUID = (screen == NSScreen.primary) ? "" : (screen.uuidString ?? "")
        layout(animated: true)
        view.needsLayout = true
    }

    func pipViewDidDoubleClick(_ view: PiPView) {
        expanded.toggle()
        layout(animated: true)
    }

    func pipView(_ view: PiPView, scaleBy factor: CGFloat) {
        guard let screen = targetScreen() else { return }
        // from the actually displayed width (not the saved one), so there's no "dead zone" and 2× doesn't stick forever
        let newW = fittedWidth(panel.frame.width * factor, in: screen.visibleFrame)
        if expanded { settings.bigWidth = Double(newW.rounded()) } else { settings.width = Double(newW.rounded()) }
        keepBigLargerThanNormal()
        layout()
    }

    func pipViewCloseClicked(_ view: PiPView) { onCloseClicked?() }
    func pipViewClickThroughClicked(_ view: PiPView) { onClickThroughClicked?() }
    func pipViewSettingsClicked(_ view: PiPView) { onSettingsClicked?() }
    func pipViewOpenDiscordClicked(_ view: PiPView) { onOpenDiscordClicked?() }
    func pipViewMicClicked(_ view: PiPView) { onMicClicked?() }
    func pipViewCameraClicked(_ view: PiPView) { onCameraClicked?() }
    func pipViewHangupConfirmed(_ view: PiPView) { onHangup?() }
    func pipViewShareConfirmed(_ view: PiPView) { onShareStart?() }
    func pipViewStopShareClicked(_ view: PiPView) { onShareStop?() }
    func pipView(_ view: PiPView, hoverChanged inside: Bool) { onHoverChanged?(inside) }
    func pipView(_ view: PiPView, clickedAtUnit point: CGPoint) { onClicked?(point) }
    func pipViewBackMouseButton(_ view: PiPView) { onBackMouseButton?() }

    // MARK: - Fade while the mouse is over it (only in click-through mode)

    private func updateHoverTimer() {
        let needed = panel.isVisible && settings.clickThrough && settings.fadeOnHover
        if needed, hoverTimer == nil {
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.hoverTick() }
            }
            RunLoop.main.add(t, forMode: .common)
            hoverTimer = t
        } else if !needed, let t = hoverTimer {
            t.invalidate()
            hoverTimer = nil
            if faded {
                faded = false
                panel.alphaValue = baseAlpha
            }
        }
    }

    private func hoverTick() {
        let inside = panel.frame.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
        guard inside != faded else { return }
        faded = inside
        let target = baseAlpha * (inside ? 0.12 : 1)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = target
        }
    }
}
