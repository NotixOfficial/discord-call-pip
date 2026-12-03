# Discord PiP

**Picture-in-picture for Discord calls on macOS:** your call's cameras in a small floating window that stays on top while you work.

> [!NOTE]
> **Unofficial.** Discord PiP is an independent open-source app by Dragan Gavrić. It is not affiliated with, endorsed by, or sponsored by Discord Inc. "Discord" is a trademark of Discord Inc.

## Features

- **Floating camera window.** Mirrors Discord's call **Pop Out** into a small panel (top right by default) that floats above other windows, on every desktop (Space) and over full-screen apps. It never takes focus.
- **Automatic.** Appears when you open the Pop Out and disappears when you close it or leave the call.
- **Call controls on hover.** Mute, camera, screen share and hang up. Starting a share and hanging up need a second click, so they can't happen by accident.
- **Click forwarding.** Click a participant in the PiP to focus them in Discord, without moving your cursor or switching apps.
- **Mute over the PiP.** ⌘⇧M, or a mouse button mapped to it, toggles your mic while the pointer is over the PiP. Everywhere else the shortcut works as before. No keyboard monitoring.
- **Clean picture.** Discord's title bar and button bars are cropped out, and you can crop more in Settings.
- **Easy to move and resize.** Drag it (it snaps to corners), resize from an edge, the corner handle, the scroll wheel or a pinch, and double-click to toggle a larger size.
- **Discord stays one click away.** Switching to Discord from another app (its Dock icon, ⌘-Tab) or with the PiP's Discord button takes you to Discord's main window, on whatever desktop it is, not to the parked Pop Out.
- **Global shortcuts:** ⌃⌥⌘P shows or hides the PiP (it's shown again at every launch), ⌃⌥⌘L turns click-through on or off.
- **Native and local.** A Swift/AppKit menu bar app (universal binary) with no network access and no Discord account or token.

## How it works

Discord doesn't let other apps access call video, so Discord PiP works like a mirror:

1. **Mirror.** It finds Discord's call Pop Out window, captures it with Apple's **ScreenCaptureKit** and shows the frames in its own borderless panel. Discord itself is not modified.
2. **Keeping Discord painting.** Discord (an Electron app with background throttling) stops painting a window as soon as macOS considers it hidden: when it's on another desktop, fully covered (even by Discord's own main window) or minimized to the Dock. After about 30 seconds with no visible Discord window, Discord also stops receiving video. So Discord PiP turns on the Pop Out's **Stay On Top** and **parks** it at an *outer* screen edge (one that doesn't border another display), with only a 3 pt strip visible. macOS still treats the window as visible, Discord keeps painting it, and ScreenCaptureKit captures the whole window. Stay On Top is required because without it, the first window that overlaps the strip would cover it. When you hide the PiP or quit, the Pop Out goes back where it was. Because macOS counts the parked Pop Out as a visible Discord window, switching to Discord from another app (Dock icon, ⌘-Tab) would leave the focus in the parked Pop Out and stay on the current desktop, so Discord PiP then brings Discord's main window to the front, the way choosing it in Discord's Window menu does (which also switches to its desktop).
3. **Controls.** The call buttons, click forwarding and Stay On Top use the macOS **Accessibility API** to press Discord's *own* buttons in the Pop Out (Discord only; the app refuses to control any other app). This works even while the Pop Out is parked off-screen. Discord's accessibility tree costs Discord CPU time (5 to 13 percentage points in our tests), so Discord PiP turns it on only when needed and off after 20 seconds of inactivity.
4. **Local only.** There is no networking code, no Discord API, account or token, and no telemetry. Frames stay in memory, and nothing leaves your Mac.

In our tests Discord PiP itself uses about 3–5 % CPU and ~60 MB of memory.

## Requirements

- macOS 14 Sonoma or later, on Apple Silicon or Intel.
- The Discord desktop app (Stable, PTB or Canary). Discord in a web browser isn't supported.
- Discord set to **English** for the call buttons, automatic Stay On Top and hiding Discord's controls, because these find Discord's buttons by their English labels. Mirroring and parking work in any language.

## Installation

Build it from source; it takes about a minute. You need Xcode 16 or later, or just its Command Line Tools (`xcode-select --install`):

```sh
git clone https://github.com/NotixOfficial/discord-call-pip.git
cd discord-call-pip
make install    # build a universal app and copy it to /Applications
make run        # the same, then open it
```

Open **Discord PiP** from /Applications. A picture-in-picture icon appears in the menu bar (there is no Dock icon).

The build is signed with the first *Developer ID Application* identity in your keychain, or ad-hoc if there is none. macOS ties permissions to the signature, so with ad-hoc signing you have to grant them again after every rebuild (see [Troubleshooting](#troubleshooting)). There are no prebuilt downloads yet: an app that asks to control your Mac should come notarized, and only then will releases be published here.

## Permissions

Discord PiP needs two permissions, and it uses both only for Discord's windows.

| Permission | System Settings → Privacy & Security | Used for |
|---|---|---|
| **Screen Recording** | *Screen & System Audio Recording* (on macOS 14: *Screen Recording*) | Capturing Discord's Pop Out window. Without it, there is nothing to show. |
| **Accessibility** | macOS 26/27: *System & App Protection Override*. You can limit it to controlling only **Discord** ("At Any Time").<br>macOS 14/15: *Accessibility* | Parking the Pop Out, turning on Stay On Top, the call buttons, click forwarding, measuring Discord's control bars and bringing Discord's main window to the front when you switch to Discord |

- macOS asks for Screen Recording on first launch. If it offers **Quit & Reopen**, accept.
- When a permission is missing, the menu offers *Allow Screen Recording…* or (while parking is on) *Allow Discord PiP to control Discord…*. Each one opens the right settings pane.
- Without the second permission the mirror still works, but you have to keep the Pop Out visible yourself, and the call buttons and click forwarding are unavailable.
- The ⌃⌥⌘P, ⌃⌥⌘L and ⌘⇧M shortcuts don't need any permission (they are ordinary global shortcuts; nothing monitors the keyboard).

## Usage

1. Join a Discord call and click **Pop Out** (the arrow icon at the top right, above the video).
2. The PiP appears in the top-right corner of your main display. Discord PiP turns on the Pop Out's **Stay On Top** (the pin) and parks the Pop Out at a screen edge. If that doesn't work, the PiP shows a 📌 hint: click the pin in the Pop Out yourself.
3. When you close the Pop Out or leave the call, the PiP disappears.

### Mouse

| Action | Result |
|---|---|
| Drag | Moves the PiP. It snaps to the nearest corner, and you can drag it to another display. |
| Drag an edge or the corner handle | Resizes the PiP and keeps the aspect ratio. |
| Scroll wheel / trackpad pinch | Resizes the PiP. |
| Click | Sends the same click to Discord's Pop Out. For example, click a participant to focus them and click again to go back. The click is sent after the double-click interval (about half a second), so it isn't confused with a double-click. |
| Double-click | Toggles between your size and a larger one (2× by default). Resizing while the PiP is small changes your size, and resizing while it's enlarged changes only the large size. Both sizes are remembered. |
| ⌘⇧M with the pointer over the PiP | Toggles your Discord mic. This also works with any mouse button mapped to ⌘⇧M (for example in Logitech Options+), and the mouse's Back button does the same. The shortcut is registered only while the pointer is over the PiP, so outside it ⌘⇧M reaches the app you're using as usual. |

Hover over the PiP to show its buttons:

- **Top left:** hide the PiP · let clicks pass through · settings · open Discord.
- **Bottom center:** microphone · camera · screen share · end call. A red microphone or camera means it's off. Hanging up and starting a share need a second, separate click within 3 seconds (see [Screen sharing](#screen-sharing)). Each button appears only when Discord PiP finds Discord's matching button.

### Keyboard shortcuts

| Shortcut | Action |
|---|---|
| ⌃⌥⌘P | Show or hide the PiP. Hiding it also puts the Pop Out back on screen. A hidden PiP is shown again the next time Discord PiP starts. |
| ⌃⌥⌘L | Turn click-through on or off. While it's on, clicks go to the window below, the PiP almost disappears when the pointer is over it, and its buttons can't be used. |
| ⌘⇧M (pointer over the PiP) | Turn your Discord mic on or off. |

## Screen sharing

- **Respect other people's privacy.** The PiP shows other participants' camera video. If you share your entire screen, stream or record it, their video goes along. Ask them first; Discord's Terms and local law apply.
- The PiP is an ordinary window on your screen, so viewers see it when you share your **entire screen**. If you share only a window or an app, the PiP isn't in the stream.
- If you see your own stream inside the PiP (a picture in a picture in a picture…), stop watching your own stream in the call, or crop that part in Settings.
- Starting a share from the PiP takes **two separate clicks**, because in current Discord versions "Share Your Screen" in the Pop Out *immediately* shares the last screen or window you picked, without asking. The first click arms the button (it turns blue for 3 seconds), and the second click starts sharing. To pick a different source, start the share in Discord. While you're sharing, the button is red and one click stops it.
- Forwarded clicks never land on Discord's own control bars (the measured bars, or the top 15 % and bottom 25 % of the Pop Out while they aren't measured) and never press Discord's share, hang-up or unpin buttons, because Discord does those on a single click. Use the PiP's buttons for them.

## Menu and settings

Click the menu bar icon. The first line shows the status (live, waiting for the Pop Out, permission needed…). Below it are:

- **Show PiP** (⌃⌥⌘P) and **Clicks pass through the PiP** (⌃⌥⌘L).
- **Video source:** automatic (the call Pop Out) or any Discord window you pick. When there are several Pop Outs (say, a call and a stream), the largest one is used. A window you pick yourself is never moved.
- **Discord pop-out window:** the parking mode (*Park the pop-out at the screen edge*, which is the default, or *Don't move the pop-out*), *Park the pop-out now*, *Bring the pop-out back on screen*, *Parking screen* (with more than one display) and *Hide Discord's controls in the PiP*. If you bring the Pop Out back, or drag it onto the screen yourself, it stays there until you choose *Park the pop-out now* or the app restarts.
- **Corner**, **Size** (240 / 360 / 480 / 640 pt), **Screen** (with more than one display) and **Opacity**.
- **Settings…** (⌘,), **Help** and **Quit Discord PiP** (⌘Q).

The **Settings** window has:

- **Position and appearance:** corner, screen, width (160–1200 pt), opacity, corner radius and *Reset to top right*.
- **Crop the Discord window's edges:** top, bottom, left and right, in points of the Discord window, plus *No cropping*. The 24 pt title bar is cropped by default. **Hide Discord's controls (top and bottom bars)** measures Discord's top and bottom button bars and crops them out. It also makes the parked Pop Out taller (16:9 video plus the bars), so the bars fall on the black borders instead of covering the video.
- **Discord pop-out window:** the pop-out mode and the parking screen.
- **Behavior:** clicks pass through the PiP (and the PiP nearly vanishes while the pointer is over it), ⌘⇧M and the mouse Back button over the PiP, **Above everything** (also over full-screen video, but then the PiP covers menus too), 15/30/60 frames per second and launch at login. Launch at login can also be set from Terminal: `"/Applications/Discord PiP.app/Contents/MacOS/DiscordPiP" --enable-login-item` (or `--disable-login-item`).

## Limitations and known issues

- **The Pop Out has to stay visible on the current desktop of a display.** If you switch desktops on the display that holds the parked Pop Out, the PiP freezes on the last frame (⏸). A full-screen app on that display counts as a desktop switch. After about 30 seconds with no visible Discord window, Discord also stops receiving video. The picture comes back when the Pop Out is visible again. To avoid this, park it on a display where you don't switch desktops (*Discord pop-out window → Parking screen*), or put Discord on every desktop of that display: right-click Discord in the Dock → Options → Assign To → **All Desktops**. Discord's main window then appears on every desktop too.
- **Single display.** With one display, the Pop Out is parked on the same display as the PiP, so switching desktops pauses the picture. Use *Assign To → All Desktops*. Full-screen apps run in a desktop of their own, so they can still pause it.
- **Full-screen video can cover the PiP.** Turn on **Above everything** in Settings. The PiP then also covers menus.
- **Discord in other languages.** The call buttons, automatic Stay On Top and *Hide Discord's controls* rely on Discord's English labels. In other languages, mirroring and parking still work (turn on Stay On Top yourself and crop the bars in Settings), but the call buttons don't appear. Clicks inside the picture are still never passed to Discord's control bars (top 15 % and bottom 25 % of the Pop Out).
- **Discord updates** can rename buttons or change how they behave (for example, "Share Your Screen" sharing immediately). The label-based features may then need an update.
- **No virtual display, by design.** Parking the Pop Out on an invisible virtual display would avoid desktop switches, but adding a display can make macOS reset the resolution and arrangement of the real monitors, so it isn't used.
- **Content protection.** If Discord hides its windows from screen capture (Streamer Mode with content protection), the PiP stays black.
- **Going to Discord's main window** works when you switch to Discord from another app. If Discord is already the active app, clicking its Dock icon again doesn't tell Discord PiP anything; use the PiP's Discord button. It also needs Discord's main window to be open (on any desktop) or minimized. When macOS brings Discord back to the front by itself (after you unlock the screen, or when the app in front quits or is hidden), the main window is left as it was, and so it is when you ⌥-click Discord in the Dock, switch to it from a Discord PiP window (such as Settings), or switch to it within a second of changing desktops.
- **Mission Control shows the parked Pop Out.** While Mission Control (or App Exposé) is open, the parked Pop Out appears in it as a smaller window on screen, and it goes back to its spot when Mission Control closes. Discord PiP leaves it alone meanwhile, and the PiP keeps its picture size (with *Video source* set to *Automatic*). If Mission Control stays open for more than 10 seconds, the Pop Out counts as taken out until it's back in its spot.

## Privacy and security

- **No network access.** The app contains no networking code, collects no data, and doesn't use any Discord account, token or API. Frames are kept in memory and never saved.
- **Screen Recording** is used only to capture Discord windows: the Pop Out, or the window you pick in *Video source*. Only video is captured, never audio. While capture runs, macOS shows its screen-recording indicator in the menu bar.
- **Accessibility / System & App Protection Override** is used only on Discord: to read and press the Pop Out's buttons, forward clicks, measure Discord's control bars, move and resize the Pop Out, and bring Discord's main window to the front when you switch to Discord (by pressing that window's entry in Discord's Window menu). To see Discord's buttons, Discord PiP turns on Discord's accessibility tree (`AXManualAccessibility`, the switch Electron apps provide for assistive tools) only while needed. It turns the tree off after 20 seconds of inactivity and when the app quits.
- **The Pop Out is always put back.** Discord PiP restores the parked Pop Out when you hide the PiP or quit, including a quit via `SIGTERM` (`pkill`, logout); one you've moved onto the screen yourself stays where you put it. If that isn't possible at that moment, it retries, and the restore finishes at the next launch.
- **No keyboard monitoring.** ⌘⇧M is an ordinary global shortcut (the same mechanism as ⌃⌥⌘P) that is registered only while the pointer is over the visible PiP and removed as soon as it leaves. The app never sees any other key press.
- **Discord only.** Every capture and Accessibility action is limited to Discord's processes in code; window titles of other apps are never read.
- **Settings** are stored locally, in the app's macOS preferences (`com.dragangavric.discordpip`). Nothing is logged that could identify call participants.
- **One private macOS function.** The code uses `_AXUIElementGetWindow` (also used by Rectangle, yabai and Hammerspoon) to match Accessibility windows to window IDs.

## Troubleshooting

- **The PiP doesn't appear.** Check the status line at the top of the menu. Grant Screen Recording if it asks for it, open **Pop Out** in the call, or start Discord. If the PiP is hidden, press ⌃⌥⌘P. The PiP also hides itself if you stop the capture from the macOS screen-recording indicator.
- **The PiP is black.** Discord's Streamer Mode with content protection stops macOS from capturing Discord windows.
- **The picture is frozen (⏸).** Read the badge on the PiP. *Not on screen* means the Pop Out is on another desktop or minimized. *Covered* means a window is over it, so turn on its Stay On Top. See [Limitations](#limitations-and-known-issues).
- **The PiP shows 📌 (Stay On Top).** Click the pin in the Pop Out. Parking starts right after that.
- **You can't find the Pop Out.** In the menu, choose Discord pop-out window → *Bring the pop-out back on screen*, or quit Discord PiP, which puts the Pop Out back. If it was left at a screen edge after a crash or a force quit, open Discord PiP and use *Bring the pop-out back on screen*.
- **There are no call buttons, or you hear a beep.** Discord must be in English, and Discord PiP needs the Accessibility / System & App Protection Override permission. Keep the pointer over the PiP for a moment so it can read Discord's buttons. A beep means it couldn't find Discord's button.
- **⌘⇧M still goes to the app you're using.** Check that the setting is on, that click-through is off and that the pointer is over the PiP. Another app may already have ⌘⇧M registered as a global shortcut.
- **The permissions are on but don't work (after building it yourself).** Ad-hoc signed builds get a new identity with every build. Remove Discord PiP from the list (–) and add it again, or run `tccutil reset ScreenCapture com.dragangavric.discordpip` and `tccutil reset Accessibility com.dragangavric.discordpip`, then reopen the app.
- **There's a screen-recording icon in the menu bar.** That's normal: macOS shows it while Discord PiP captures the Discord window.

## Uninstall

1. If you turned on *Launch at login*, turn it off in Settings first.
2. Quit from the menu (*Quit Discord PiP*). This also puts the Pop Out back.
3. Delete `/Applications/Discord PiP.app`.
4. Optionally, remove the settings with `defaults delete com.dragangavric.discordpip` and the permissions in Privacy & Security.

## Development

```sh
make            # build/Discord PiP.app (universal: Apple Silicon + Intel)
make install    # copy to /Applications (stops a running copy first)
make run        # install + open
make test       # end-to-end test with a test window (no Discord needed)
make release    # build/Discord-PiP-<version>.zip, signed with a secure timestamp
make notarize   # notarize + staple the release (NOTARY_PROFILE=<notarytool keychain profile>)
make icon       # regenerate Resources/AppIcon.icns
make clean
```

You can override `SIGN_ID="<identity>"` (`SIGN_ID=-` signs ad-hoc), `ARCHS=arm64` for a single-architecture build, and `INSTALL_DIR="$HOME/Applications"`.

**Tests.** `make test` builds the app and the test tools, then runs `tests/e2e.sh`, which tests against a generated window with a known color pattern instead of Discord. It checks that the PiP is shown at launch, cropping, the aspect ratio after a resize, parking (it waits for Stay On Top and leaves a 3 pt strip), bringing the main window to the front when you switch to the app (and leaving it alone when the app comes back to the front by itself), a parked window shown elsewhere as a smaller copy of itself for a while, as Mission Control does (briefly: it stays parked and the capture keeps its size; longer: it's left alone until it returns to its spot), leaving a window the user dragged out (or dragged out and resized) alone, and restoring it on quit. The test runs a separate copy of the app (*Discord PiP Test*, `com.dragangavric.discordpip.e2e`), so your installed app and its settings aren't touched. The terminal you run it from (Terminal, iTerm, VS Code…) needs **Screen Recording** and **Accessibility** permission, plus **Automation** permission for System Events (the test switches apps with it). The test reads the test app's log with `log show`, which needs an admin account, and the screen must be unlocked. For about 2 minutes, test windows and a second PiP appear on screen, and the focus moves between the test windows a few times and then back.

The test build accepts `-debugSourceTitle "<part of a window title>"` so that a non-Discord window can act as the source. This only works in the test copy (bundle identifier ending in `.e2e`); the real app always ignores it.

**Project layout**

```
Sources/
  main.swift                 entry point: menu bar app, SIGTERM → clean quit
  AppDelegate.swift          menu bar menu, 1-second main loop, wiring
  WindowScanner.swift        finds Discord windows and picks the call Pop Out
  CaptureController.swift    ScreenCaptureKit capture of one window
  PiPPanel.swift             floating panel and view: frames, hover buttons, mouse
  PiPController.swift        position, size, corner snapping, opacity, click-through
  PopoutParker.swift         parks and restores the Pop Out (Accessibility)
  DiscordCallControls.swift  Discord's buttons, click forwarding, control bar measurement
  HotKeys.swift              global shortcuts incl. hover-only ⌘⇧M (Carbon, no permission needed)
  Settings.swift             settings model (UserDefaults)
  SettingsWindow.swift       SwiftUI settings window, launch at login
  Screens.swift              display UUIDs and readable names
  Localization.swift         L() / LF() helpers
  Private.h                  bridging header for the private _AXUIElementGetWindow
Resources/                   app icon, en.lproj/Help.html (in-app help)
tests/                       e2e.sh and small helper tools
tools/make_icon.swift        draws the app icon
```

**Localization.** The code contains the English text, either through `L("English text")` and `LF("Live: %@", value)` or as plain SwiftUI string literals. That English text is the key in `Resources/<lang>.lproj/Localizable.strings`. To add a language, add that file (and, optionally, a translated `Help.html`) and list the language in `CFBundleLocalizations` in `Info.plist`. macOS picks the language from your preferred languages, and you can also set it per app in System Settings → General → Language & Region.

## License

[MIT](LICENSE) © 2026 Dragan Gavrić. Provided "as is", without warranty; use at your own risk.

Discord is a trademark of Discord Inc. This project is not affiliated with or endorsed by Discord Inc.
