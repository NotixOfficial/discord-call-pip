import AppKit
import ServiceManagement
import SwiftUI

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Discord PiP: login item \(on ? "register" : "unregister") failed: \(error.localizedDescription)")
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var screens = ScreenNames.all()

    var body: some View {
        Form {
            Section("Position and appearance") {
                Picker("Corner", selection: Binding(get: { settings.corner }, set: { corner in
                    settings.corner = corner // new corner: also reset the offset from it to the default
                    settings.offsetX = AppSettings.defaultMargin
                    settings.offsetY = AppSettings.defaultMargin
                })) {
                    ForEach(Corner.allCases) { Text($0.label).tag($0) }
                }
                Picker("Screen", selection: $settings.screenUUID) {
                    ForEach(screens, id: \.uuid) { Text($0.label).tag($0.uuid) }
                }
                slider(L("Width"), value: $settings.width, range: 160...1200, step: 10, unit: "pt")
                slider(L("Opacity"), value: $settings.opacity, range: 0.2...1, step: 0.05, percent: true)
                slider(L("Corner radius"), value: $settings.cornerRadius, range: 0...30, step: 1, unit: "pt")
                Button("Reset to top right") { settings.resetPosition() }
            }
            Section {
                slider(L("Top"), value: $settings.cropTop, range: 0...300, step: 1, unit: "pt")
                slider(L("Bottom"), value: $settings.cropBottom, range: 0...300, step: 1, unit: "pt")
                slider(L("Left"), value: $settings.cropLeft, range: 0...300, step: 1, unit: "pt")
                slider(L("Right"), value: $settings.cropRight, range: 0...300, step: 1, unit: "pt")
                Toggle("Hide Discord's controls (top and bottom bars)", isOn: $settings.hideDiscordControls)
                Button("No cropping") {
                    settings.cropTop = 0; settings.cropBottom = 0; settings.cropLeft = 0; settings.cropRight = 0
                }
            } header: {
                Text("Crop the Discord window's edges")
            } footer: {
                Text("Crop out the title bar, buttons or empty space around the cameras. Measured in points of the Discord window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Pop-out window", selection: $settings.parkMode) {
                    Text(ParkMode.edge.label).tag(ParkMode.edge)
                    Text(ParkMode.off.label).tag(ParkMode.off)
                }
                Picker("Parking screen", selection: $settings.parkScreenUUID) {
                    Text("Automatic (not the PiP screen)").tag("")
                    ForEach(screens, id: \.uuid) { s in
                        Text(s.label).tag(s.uuid.isEmpty ? (NSScreen.primary?.uuidString ?? "") : s.uuid)
                    }
                }
                .disabled(settings.parkMode != .edge)
            } header: {
                Text("Discord pop-out window")
            } footer: {
                Text("Discord only renders the pop-out while at least a sliver of it is visible on some screen. The screen edge (3 pt stay visible) works as long as that screen stays on the same desktop; turn on Stay On Top in the pop-out so other windows don't cover it. Requires the “Accessibility” permission.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Behavior") {
                Toggle("Clicks pass through the PiP (⌃⌥⌘L)", isOn: $settings.clickThrough)
                Toggle("While clicks pass through: nearly vanish when the mouse is over it", isOn: $settings.fadeOnHover)
                    .disabled(!settings.clickThrough)
                Toggle("⌘⇧M and the mouse “back” button over the PiP toggle the Discord mic", isOn: $settings.muteKeyOverPiP)
                Toggle("Above everything, even over full-screen video (also covers menus)", isOn: $settings.aboveEverything)
                Picker("Frames per second", selection: $settings.fps) {
                    Text("15").tag(15); Text("30").tag(30); Text("60").tag(60)
                }
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        guard on != LoginItem.isEnabled else { return } // ignore the echo of our own assignment below
                        LoginItem.set(on)
                        launchAtLogin = LoginItem.isEnabled
                    }
            }
            Section("Shortcuts") {
                LabeledContent("Show / hide PiP", value: "⌃⌥⌘P")
                LabeledContent("Click-through on / off", value: "⌃⌥⌘L")
                LabeledContent("Mouse", value: L("drag = move, edge = resize, scroll wheel = resize, double-click = 2×"))
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 700)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = ScreenNames.all()
        }
    }

    /// `title` must already be localized (wrap it in L()): a String variable given to Text is shown verbatim.
    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                        unit: String = "", percent: Bool = false) -> some View {
        LabeledContent {
            HStack {
                Slider(value: value, in: range, step: step)
                Text(verbatim: percent ? "\(Int((value.wrappedValue * 100).rounded())) %" : "\(Int(value.wrappedValue.rounded())) \(unit)")
                    .monospacedDigit()
                    .frame(width: 56, alignment: .trailing)
            }
        } label: {
            Text(title)
        }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(settings: .shared))
            hosting.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: hosting)
            w.title = L("Discord PiP Settings")
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}
