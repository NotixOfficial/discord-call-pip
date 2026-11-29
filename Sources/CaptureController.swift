import AppKit
import CoreMedia
import CoreVideo
@preconcurrency import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case windowNotFound

    var errorDescription: String? {
        switch self {
        case .windowNotFound: return L("The window no longer exists.")
        }
    }
}

/// A single captured frame of the source window.
struct CapturedFrame {
    let surface: IOSurface
    /// Buffer dimensions in pixels.
    let pixelSize: CGSize
    /// Where the window content is inside the buffer, in pixels (origin at the top left).
    let contentPixelRect: CGRect
    /// Size of the source window (pt) at the time of this frame, if ScreenCaptureKit reports it.
    let sourcePointSize: CGSize?
}

/// Captures a single window via ScreenCaptureKit (SCContentFilter desktopIndependentWindow).
/// All public methods and callbacks run on the main thread.
@MainActor
final class CaptureController: NSObject, SCStreamOutput, SCStreamDelegate {
    private enum State: Equatable {
        case idle
        case starting(CGWindowID)
        case running(CGWindowID)
    }

    private var state: State = .idle
    private var stream: SCStream?
    /// Incremented on every start()/stop(), so late replies from an old start don't start another stream.
    private var startToken = 0
    private var configuredPointSize: CGSize = .zero
    private var pixelScale: CGFloat = 2

    var fps: Int = 30
    var onFrame: ((CapturedFrame) -> Void)?
    /// Capture stopped on its own (window closed, error, the user stopped it from the system).
    var onStopped: ((CGWindowID, Error?) -> Void)?

    private let sampleQueue = DispatchQueue(label: "com.dragangavric.discordpip.frames", qos: .userInteractive)
    private let pendingLock = NSLock()
    nonisolated(unsafe) private var pendingFrame: CapturedFrame?

    var windowID: CGWindowID? {
        switch state {
        case .idle: return nil
        case .starting(let id), .running(let id): return id
        }
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    // MARK: - Start / stop

    func start(windowID: CGWindowID) {
        stop()
        state = .starting(windowID)
        let token = startToken
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
            let window = content?.windows.first { $0.windowID == windowID }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.finishStart(windowID: windowID, window: window, error: error, token: token)
                }
            }
        }
    }

    private func finishStart(windowID: CGWindowID, window: SCWindow?, error: Error?, token: Int) {
        // stopped or restarted in the meantime (even for the same window)
        guard token == startToken, state == .starting(windowID) else { return }
        guard let window else {
            state = .idle
            onStopped?(windowID, error ?? CaptureError.windowNotFound)
            return
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        pixelScale = CGFloat(max(1, filter.pointPixelScale))
        let size = window.frame.size
        let stream = SCStream(filter: filter, configuration: makeConfiguration(pointSize: size), delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        } catch {
            state = .idle
            onStopped?(windowID, error)
            return
        }
        self.stream = stream
        configuredPointSize = size
        stream.startCapture { error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.stream === stream else {
                        if error == nil { stream.stopCapture { _ in } } // replaced in the meantime: shut it down
                        return
                    }
                    if let error {
                        self.stream = nil
                        self.state = .idle
                        self.onStopped?(windowID, error)
                    } else {
                        self.state = .running(windowID)
                    }
                }
            }
        }
    }

    func stop() {
        startToken += 1
        if let stream {
            stream.stopCapture { _ in }
        }
        stream = nil
        state = .idle
        pendingLock.lock()
        pendingFrame = nil
        pendingLock.unlock()
    }

    /// The source window changed size: adjust the buffer size so the image stays sharp.
    func sourceSizeChanged(_ size: CGSize) {
        guard let stream, size.width > 1, size.height > 1 else { return }
        if abs(size.width - configuredPointSize.width) < 1, abs(size.height - configuredPointSize.height) < 1 { return }
        configuredPointSize = size
        stream.updateConfiguration(makeConfiguration(pointSize: size)) { _ in }
    }

    func fpsChanged() {
        guard let stream, configuredPointSize.width > 1 else { return }
        stream.updateConfiguration(makeConfiguration(pointSize: configuredPointSize)) { _ in }
    }

    private func makeConfiguration(pointSize: CGSize) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        var w = max(2, pointSize.width * pixelScale)
        var h = max(2, pointSize.height * pixelScale)
        let maxSide: CGFloat = 2560
        let k = min(1, maxSide / max(w, h))
        w = (w * k).rounded()
        h = (h * k).rounded()
        c.width = Int(w)
        c.height = Int(h)
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(120, fps))))
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.queueDepth = 5
        c.showsCursor = false
        c.capturesAudio = false
        c.scalesToFit = true
        c.preservesAspectRatio = true
        c.ignoreShadowsSingleWindow = true
        return c
    }

    // MARK: - SCStreamOutput / SCStreamDelegate (called off the main thread)

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let statusRaw = info[.status] as? Int,
              // .started = first frame after starting (matters when the image doesn't change), .complete = new frame
              let status = SCFrameStatus(rawValue: statusRaw), status == .complete || status == .started,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surfaceRef = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }

        let surface = unsafeBitCast(surfaceRef, to: IOSurface.self)
        let pixelSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        let (content, sourceSize) = Self.contentGeometry(info: info, pixelSize: pixelSize)
        let frame = CapturedFrame(surface: surface, pixelSize: pixelSize, contentPixelRect: content, sourcePointSize: sourceSize)
        let streamID = ObjectIdentifier(stream)

        pendingLock.lock()
        let alreadyScheduled = pendingFrame != nil
        pendingFrame = frame
        pendingLock.unlock()
        if alreadyScheduled { return } // the main thread will pick up the latest frame

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.pendingLock.lock()
                let latest = self.pendingFrame
                self.pendingFrame = nil
                self.pendingLock.unlock()
                guard let latest, let current = self.stream, ObjectIdentifier(current) == streamID else { return }
                self.onFrame?(latest)
            }
        }
    }

    /// Content geometry (measured): the valid pixels are contentRect × scaleFactor from the
    /// buffer's top-left corner (the rest is transparent), and contentScale is how much the window was scaled
    /// down to fit, so the real window size in pt = contentRect.size / contentScale.
    nonisolated static func contentGeometry(info: [SCStreamFrameInfo: Any], pixelSize: CGSize) -> (CGRect, CGSize?) {
        let full = CGRect(origin: .zero, size: pixelSize)
        guard let dict = info[.contentRect],
              let rect = CGRect(dictionaryRepresentation: dict as! CFDictionary),
              rect.width > 0, rect.height > 0 else { return (full, nil) }
        let scaleFactor = (info[.scaleFactor] as? CGFloat) ?? 1
        let contentScale = (info[.contentScale] as? CGFloat) ?? 1
        var px = CGRect(x: rect.minX * scaleFactor, y: rect.minY * scaleFactor,
                        width: rect.width * scaleFactor, height: rect.height * scaleFactor).intersection(full)
        if px.isNull || px.width < 2 || px.height < 2 { px = full }
        let source = contentScale > 0.01 ? CGSize(width: rect.width / contentScale, height: rect.height / contentScale) : nil
        return (px, source)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let streamID = ObjectIdentifier(stream)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let current = self.stream, ObjectIdentifier(current) == streamID else { return }
                let id = self.windowID
                self.stream = nil
                self.state = .idle
                if let id { self.onStopped?(id, error) }
            }
        }
    }
}

extension Error {
    /// The user stopped the capture from the system menu (the screen recording icon).
    var isUserStoppedCapture: Bool {
        let e = self as NSError
        return e.domain == SCStreamErrorDomain && e.code == SCStreamError.Code.userStopped.rawValue
    }
}
