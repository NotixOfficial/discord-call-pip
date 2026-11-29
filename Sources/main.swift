import AppKit

// Menu bar app (LSUIElement): no Dock icon, never steals focus.
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)

// SIGTERM (pkill, make install, logout) → clean exit, so the Discord pop-out is moved back on screen.
signal(SIGTERM, SIG_IGN)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler {
    MainActor.assumeIsolated { NSApp.terminate(nil) }
}
sigtermSource.resume()

app.run()
