import AppKit
import Combine

/// The screen corner the PiP is "anchored" to. The offset (offsetX/offsetY) is measured from that corner.
enum Corner: String, CaseIterable, Identifiable {
    case topRight, topLeft, bottomRight, bottomLeft

    var id: String { rawValue }
    var isRight: Bool { self == .topRight || self == .bottomRight }
    var isTop: Bool { self == .topRight || self == .topLeft }

    var label: String {
        switch self {
        case .topRight: return L("Top right")
        case .topLeft: return L("Top left")
        case .bottomRight: return L("Bottom right")
        case .bottomLeft: return L("Bottom left")
        }
    }
}

/// What Discord PiP does with the Discord pop-out window so that Discord keeps rendering it.
/// Discord stops rendering the pop-out as soon as macOS considers it invisible (on another desktop,
/// fully covered, minimized to the Dock).
enum ParkMode: String, CaseIterable, Identifiable {
    /// The pop-out stays wherever the user puts it.
    case off
    /// The pop-out is parked at the outer edge of a screen; only a thin strip stays visible (enough for
    /// Discord to keep rendering it).
    case edge
    // Virtual displays are intentionally not used: adding a display can make macOS reset the resolutions
    // and the arrangement of the real monitors. Unknown saved values fall back to .edge.

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return L("Don't move the pop-out")
        case .edge: return L("Park the pop-out at the screen edge")
        }
    }
}

/// How much to crop from each side of the source window, in that window's points (pt).
struct CropInsets: Equatable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    var left: CGFloat = 0
    var right: CGFloat = 0

    /// The crop scaled down so that at least `minKeep` pt of a window of size `size` remains on each axis.
    func clamped(to size: CGSize, minKeep: CGFloat = 40) -> CropInsets {
        guard size.width > 0, size.height > 0 else { return CropInsets() }
        var c = self
        c.top = max(0, c.top); c.bottom = max(0, c.bottom)
        c.left = max(0, c.left); c.right = max(0, c.right)
        let maxH = max(0, size.width - minKeep)
        if c.left + c.right > maxH {
            let k = maxH / (c.left + c.right)
            c.left *= k; c.right *= k
        }
        let maxV = max(0, size.height - minKeep)
        if c.top + c.bottom > maxV {
            let k = maxV / (c.top + c.bottom)
            c.top *= k; c.bottom *= k
        }
        return c
    }
}

/// All app settings, persisted in UserDefaults (the app's bundle identifier).
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    static let defaultMargin: Double = 16
    static let widthPresets: [(String, Double)] = [(L("Small"), 240), (L("Medium"), 360), (L("Large"), 480), (L("Extra large"), 640)]

    private let d = UserDefaults.standard

    /// The PiP is enabled (shown as soon as a Discord pop-out window exists). Deliberately not saved: hiding the PiP
    /// (⌃⌥⌘P, its close button, stopping the capture) lasts until Discord PiP quits, so it is on after every launch.
    @Published var enabled = true
    @Published var corner: Corner { didSet { d.set(corner.rawValue, forKey: K.corner) } }
    @Published var offsetX: Double { didSet { d.set(offsetX, forKey: K.offsetX) } }
    @Published var offsetY: Double { didSet { d.set(offsetY, forKey: K.offsetY) } }
    /// PiP width in pt; the height follows from the source's aspect ratio.
    @Published var width: Double { didSet { d.set(width, forKey: K.width) } }
    /// Width of the enlarged PiP (double-click); 0 = twice the normal width.
    @Published var bigWidth: Double { didSet { d.set(bigWidth, forKey: K.bigWidth) } }
    @Published var opacity: Double { didSet { d.set(opacity, forKey: K.opacity) } }
    @Published var cornerRadius: Double { didSet { d.set(cornerRadius, forKey: K.cornerRadius) } }
    /// Clicks pass through the PiP to the windows below it.
    @Published var clickThrough: Bool { didSet { d.set(clickThrough, forKey: K.clickThrough) } }
    /// In click-through mode: the PiP almost disappears while the mouse is over it.
    @Published var fadeOnHover: Bool { didSet { d.set(fadeOnHover, forKey: K.fadeOnHover) } }
    @Published var cropTop: Double { didSet { d.set(cropTop, forKey: K.cropTop) } }
    @Published var cropBottom: Double { didSet { d.set(cropBottom, forKey: K.cropBottom) } }
    @Published var cropLeft: Double { didSet { d.set(cropLeft, forKey: K.cropLeft) } }
    @Published var cropRight: Double { didSet { d.set(cropRight, forKey: K.cropRight) } }
    /// UUID of the screen the PiP is on; empty = the main screen (the one with the menu bar).
    @Published var screenUUID: String { didSet { d.set(screenUUID, forKey: K.screenUUID) } }
    @Published var fps: Int { didSet { d.set(fps, forKey: K.fps) } }
    @Published var parkMode: ParkMode { didSet { d.set(parkMode.rawValue, forKey: K.parkMode) } }
    /// Screen whose edge the pop-out is parked on (.edge mode); empty = automatic.
    @Published var parkScreenUUID: String { didSet { d.set(parkScreenUUID, forKey: K.parkScreenUUID) } }
    /// Crop Discord's button bars (top and bottom) out of the picture; the parked pop-out is made taller so
    /// the bars land on the black margins around the cameras instead of over the video.
    @Published var hideDiscordControls: Bool { didSet { d.set(hideDiscordControls, forKey: K.hideDiscordControls) } }
    /// ⌘⇧M (also when a mouse button sends it as a macro, e.g. a Logitech "back" button) while the mouse is
    /// over the PiP toggles the Discord microphone.
    @Published var muteKeyOverPiP: Bool { didSet { d.set(muteKeyOverPiP, forKey: K.muteKeyOverPiP) } }
    /// PiP above everything, even over full-screen video (screen saver level; also covers menus).
    @Published var aboveEverything: Bool { didSet { d.set(aboveEverything, forKey: K.aboveEverything) } }

    var crop: CropInsets {
        CropInsets(top: CGFloat(cropTop), bottom: CGFloat(cropBottom), left: CGFloat(cropLeft), right: CGFloat(cropRight))
    }

    private enum K {
        /// Saved by version 1.0 (the PiP stayed hidden after a relaunch); now only removed.
        static let enabled = "enabled"
        static let corner = "corner"
        static let offsetX = "offsetX"
        static let offsetY = "offsetY"
        static let width = "width"
        static let bigWidth = "bigWidth"
        static let opacity = "opacity"
        static let cornerRadius = "cornerRadius"
        static let clickThrough = "clickThrough"
        static let fadeOnHover = "fadeOnHover"
        static let cropTop = "cropTop"
        static let cropBottom = "cropBottom"
        static let cropLeft = "cropLeft"
        static let cropRight = "cropRight"
        static let screenUUID = "screenUUID"
        static let fps = "fps"
        static let parkMode = "parkMode"
        static let parkScreenUUID = "parkScreenUUID"
        static let aboveEverything = "aboveEverything"
        static let hideDiscordControls = "hideDiscordControls"
        static let muteKeyOverPiP = "muteKeyOverPiP"
    }

    private init() {
        d.removeObject(forKey: K.enabled)
        d.register(defaults: [
            K.corner: Corner.topRight.rawValue,
            K.offsetX: AppSettings.defaultMargin,
            K.offsetY: AppSettings.defaultMargin,
            K.width: 360.0,
            K.bigWidth: 0.0,
            K.opacity: 1.0,
            K.cornerRadius: 12.0,
            K.clickThrough: false,
            K.fadeOnHover: true,
            K.cropTop: 24.0, // the Discord pop-out window's title bar (24 pt, traffic-light buttons)
            K.cropBottom: 0.0,
            K.cropLeft: 0.0,
            K.cropRight: 0.0,
            K.screenUUID: "",
            K.fps: 30,
            K.parkMode: ParkMode.edge.rawValue,
            K.parkScreenUUID: "",
            K.aboveEverything: false,
            K.hideDiscordControls: true,
            K.muteKeyOverPiP: true,
        ])
        corner = Corner(rawValue: d.string(forKey: K.corner) ?? "") ?? .topRight
        offsetX = d.double(forKey: K.offsetX)
        offsetY = d.double(forKey: K.offsetY)
        // The enlarged width must be larger than the normal one (keep the pair consistent).
        var normalW = d.double(forKey: K.width)
        var bigW = d.double(forKey: K.bigWidth)
        if bigW > 0, bigW < normalW {
            swap(&normalW, &bigW)
            d.set(normalW, forKey: K.width)
            d.set(bigW, forKey: K.bigWidth)
        }
        width = normalW
        bigWidth = bigW
        opacity = d.double(forKey: K.opacity)
        cornerRadius = d.double(forKey: K.cornerRadius)
        clickThrough = d.bool(forKey: K.clickThrough)
        fadeOnHover = d.bool(forKey: K.fadeOnHover)
        cropTop = d.double(forKey: K.cropTop)
        cropBottom = d.double(forKey: K.cropBottom)
        cropLeft = d.double(forKey: K.cropLeft)
        cropRight = d.double(forKey: K.cropRight)
        screenUUID = d.string(forKey: K.screenUUID) ?? ""
        fps = d.integer(forKey: K.fps)
        parkMode = ParkMode(rawValue: d.string(forKey: K.parkMode) ?? "") ?? .edge
        parkScreenUUID = d.string(forKey: K.parkScreenUUID) ?? ""
        aboveEverything = d.bool(forKey: K.aboveEverything)
        hideDiscordControls = d.bool(forKey: K.hideDiscordControls)
        muteKeyOverPiP = d.bool(forKey: K.muteKeyOverPiP)
    }

    func resetPosition() {
        corner = .topRight
        offsetX = AppSettings.defaultMargin
        offsetY = AppSettings.defaultMargin
        screenUUID = ""
    }
}
