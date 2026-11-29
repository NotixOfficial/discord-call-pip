import AppKit
import ServiceManagement

// Command-line helpers (no UI): register / unregister the app as a login item, then exit.
//   "/Applications/Discord PiP.app/Contents/MacOS/DiscordPiP" --enable-login-item
//   "/Applications/Discord PiP.app/Contents/MacOS/DiscordPiP" --disable-login-item
let cliArguments = CommandLine.arguments
if cliArguments.contains("--enable-login-item") || cliArguments.contains("--disable-login-item") {
    let enable = cliArguments.contains("--enable-login-item")
    do {
        if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    } catch {
        print("login item: \(error.localizedDescription)")
    }
    let status = SMAppService.mainApp.status
    print(status == .enabled ? "login item: enabled" : status == .requiresApproval
          ? "login item: needs approval in System Settings → General → Login Items" : "login item: disabled")
    exit(0)
}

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
