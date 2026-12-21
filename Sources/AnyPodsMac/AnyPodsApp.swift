#if os(macOS)
import SwiftUI
import AppKit
import AnyPodsCore

/// Menu-bar utility behaviour: no Dock icon and no window at launch. The notch notification and the menu bar panel are
/// the everyday surface; the Control Centre window opens on request and the app shows in the Dock/Cmd-Tab only while
/// that window is open.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            for window in NSApp.windows where Self.isContentWindow(window) && window.isVisible { window.orderOut(nil) }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { note in
            if let window = note.object as? NSWindow, Self.isContentWindow(window) { NSApp.setActivationPolicy(.regular) }
        }
        if let delay = ProcessInfo.processInfo.environment["ANYPODS_OPENWINDOW"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { ControlCentre.open() }
            if let path = ProcessInfo.processInfo.environment["ANYPODS_WINSNAP"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 2) { ControlCentre.debugSnapshot(to: path) }
            }
        }
        if let delay = ProcessInfo.processInfo.environment["ANYPODS_SHOWHUD"].flatMap(Double.init) { // debug: pill after N s
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if let store = ControlCentre.store { ConnectionMonitor.shared.showHUD(store: store, reason: .manual) }
            }
        }
        // Debug aid: ANYPODS_LIDREPLAY=<s> replays a lid-open (case advert, connect, mode read) to check it makes ONE card.
        if let delay = ProcessInfo.processInfo.environment["ANYPODS_LIDREPLAY"].flatMap(Double.init) {
            let name = ProcessInfo.processInfo.environment["ANYPODS_LIDREPLAY_NAME"] ?? "realme Buds Air 5 Pro"
            func fire(_ after: Double, _ reason: ConnectionMonitor.HUDReason) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + after) {
                    guard let store = ControlCentre.store else { return }
                    trace("replay: \(reason)")
                    ConnectionMonitor.shared.showHUD(store: store, reason: reason)
                }
            }
            fire(0, .caseOpened(name: name, battery: BatterySnapshot(left: 100, right: 90, caseLevel: 100)))
            fire(1.5, .connected(name: name, formFactor: .earbuds))
            fire(2.5, .modeChanged(.transparency))
            fire(3.0, .ultChanged(.ult1))
        }
        // Debug aid: ANYPODS_OPENPANEL=<seconds> opens the menu panel after that delay and logs its size.
        if let delay = ProcessInfo.processInfo.environment["ANYPODS_OPENPANEL"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                StatusItemController.shared?.simulateClick()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    for w in NSApp.windows where w.isVisible {
                        trace("debug: window \(type(of: w)) frame \(w.frame)")
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { trace("debug: popover still open: \(StatusItemController.shared?.isOpen ?? false)") }
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.async {
                if !NSApp.windows.contains(where: { Self.isContentWindow($0) && $0.isVisible }) { NSApp.setActivationPolicy(.accessory) }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ControlCentre.open()
        return false
    }

    private static func isContentWindow(_ window: NSWindow) -> Bool { !(window is NSPanel) && window.canBecomeMain }
}

@main
struct AnyPodsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let store = HeadphoneStore()

    init() {
        store.start()
        ControlCentre.store = store
        let store = store
        DispatchQueue.main.async { StatusItemController.shared = StatusItemController(store: store) }
        SnapshotRunner.runIfRequested(store: store)
        IconRenderer.runIfRequested()
    }

    var body: some Scene {
        // The window and the menu bar item are AppKit objects (see StatusItem.swift); a scene is still required.
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .newItem) { }
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { ControlCentre.open(tab: "preferences") }.keyboardShortcut(",")
                }
            }
    }
}

// MARK: - Main Control Centre Window

struct DashboardView: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            VStack(spacing: 0) {
                TopBar()
                Rectangle().fill(Theme.hairline).frame(height: 0.75)
                Group {
                    switch store.activeSidebarTab {
                    case "preferences":
                        PreferencesStage()
                    case "diagnostics":
                        DiagnosticsStage()
                    default:
                        if let device = store.shownDevice {
                            DeviceDetailStage(device: device)
                        } else {
                            EmptyState()
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(.container, edges: .top) // the bar shares the traffic lights' line; the title bar is transparent
        }
        .overlay(alignment: .bottom) {
            if let notice = store.notice {
                NoticeBanner(text: notice)
                    .padding(20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth, value: store.phase)
        .animation(.smooth, value: store.notice)
        .frame(width: 880)
    }
}

// MARK: - Preferences Stage

private struct PreferencesStage: View {
    @Environment(HeadphoneStore.self) private var store

    private func flag(_ keyPath: ReferenceWritableKeyPath<AppSettings, Bool>) -> Binding<Bool> {
        Binding(get: { store.settings[keyPath: keyPath] }, set: { store.settings[keyPath: keyPath] = $0 })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                Text("Preferences").font(.hhTitle)

                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        SectionLabel(text: "Connection pop-up")
                        SwitchRow(title: "Hide AnyPods when nothing is connected",
                                  detail: "No menu bar icon and no device in the window until a headphone connects. Pop-ups for nearby earbuds still appear.",
                                  isOn: flag(\.hideWhenDisconnected))
                        SwitchRow(title: "Show a pop-up when headphones connect",
                                  detail: "Battery and quick controls appear under the notch.",
                                  isOn: flag(\.showConnectionHUD))
                        HStack {
                            Text("Position").font(.hhBody)
                            Spacer()
                            Picker("Position", selection: Binding(
                                get: { store.settings.hudPosition },
                                set: { store.settings.hudPosition = $0 }
                            )) {
                                ForEach(HUDPosition.allCases) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 180)
                        }
                        .frame(minHeight: Theme.pillCompact)
                        Button {
                            ConnectionMonitor.shared.showHUD(store: store, reason: .manual)
                        } label: {
                            Label("Preview pop-up", systemImage: "sparkles.rectangle.stack")
                        }
                        .buttonStyle(NeutralPillStyle(compact: true))
                    }
                }

                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        SectionLabel(text: "Audio")
                        SwitchRow(title: "Stereo audio lock",
                                  detail: "Keeps Bluetooth headsets out of low-quality mono when an app uses the microphone.",
                                  isOn: Binding(get: { store.settings.preserveStereoAudio }, set: { _ in store.toggleStereoProtection() }))
                        SwitchRow(title: "Switch output on connect",
                                  detail: "Sends Mac audio to a headphone as soon as it connects.",
                                  isOn: flag(\.autoSwitchAudioOutput))
                        SwitchRow(title: "Pause media when removed",
                                  detail: "Pauses Mac playback when wearing detection reports the headset was taken off, and resumes when put back on.",
                                  isOn: flag(\.autoPauseOnHeadsetRemoved))
                    }
                }

                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        SectionLabel(text: "Menu bar and alerts")
                        SwitchRow(title: "Show battery in the menu bar", isOn: flag(\.showBatteryInMenuBar))
                        SwitchRow(title: "Low battery alert", detail: "Shows the pop-up when the battery drops to the level below.",
                                  isOn: flag(\.lowBatteryAlerts))
                        if store.settings.lowBatteryAlerts {
                            VStack(alignment: .leading, spacing: Space.sm) {
                                HStack {
                                    Text("Alert at").font(.hhCaption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(store.settings.lowBatteryThreshold)%").font(.hhCaption).monospacedDigit().foregroundStyle(.secondary)
                                }
                                DotSlider(
                                    value: Binding(get: { Double(store.settings.lowBatteryThreshold) },
                                                   set: { store.settings.lowBatteryThreshold = Int($0.rounded()) }),
                                    range: 10...35, step: 5, label: "Low battery level",
                                    valueText: { "\(Int($0)) percent" }
                                )
                            }
                            .transition(.opacity)
                        }
                    }
                    .animation(.smooth(duration: 0.25), value: store.settings.lowBatteryAlerts)
                }

                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        SectionLabel(text: "Shortcuts and startup")
                        SwitchRow(title: "Global shortcuts",
                                  detail: "⌃⌥N cycles noise control. ⌃⌥H shows the status pop-up from any app.",
                                  isOn: flag(\.globalHotkeysEnabled))
                        SwitchRow(title: "Open at login", isOn: flag(\.launchAtLogin))
                    }
                }
            }
            .frame(maxWidth: 520)
            .padding(Space.xl)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }
}

// MARK: - Diagnostics Inspector Stage

private struct DiagnosticsStage: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                HStack(spacing: Space.sm) {
                    Text("Diagnostics").font(.hhTitle)
                    Spacer()
                    Button {
                        store.retryControlChannel()
                    } label: {
                        Label("Re-scan SDP", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(NeutralPillStyle(compact: true))

                    Button {
                        let summary = "Device: \(store.name.isEmpty ? "none" : store.name) | Driver: \(store.activeDriverName ?? "none") | RFCOMM: \(store.activeRFCOMMChannel.map(String.init) ?? "-")"
                        let report = store.diagnostics.exportText(deviceSummary: summary)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        store.show("Copied redacted diagnostics report")
                    } label: {
                        Label("Copy redacted report", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(ProminentPillStyle(compact: true))
                }

                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        SectionLabel(text: "Active session")
                        LabeledRow(label: "Headset", value: store.name.isEmpty ? "None" : store.name)
                        LabeledRow(label: "Phase", value: String(describing: store.phase))
                        LabeledRow(label: "Driver", value: store.activeDriverName ?? "None (Audio Only)")
                        LabeledRow(label: "Transport", value: store.activeTransportKind == .bleGatt ? "BLE GATT" : (store.activeRFCOMMChannel.map { "RFCOMM Channel \($0)" } ?? "—"))
                        LabeledRow(label: "Active Audio Output", value: store.audio.defaultOutput?.name ?? "—")
                        LabeledRow(label: "Active Audio Input", value: store.audio.defaultInput?.name ?? "—")
                    }
                }

                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        SectionLabel(text: "Discovered SDP services (\(store.discoveredServices.count))")
                        if store.discoveredServices.isEmpty {
                            Text("Connect a headset or click Re-scan SDP to inspect its Bluetooth service records.")
                                .font(.hhCaption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(store.discoveredServices) { svc in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(svc.name)
                                            .font(.hhBody)
                                        Spacer()
                                        if let ch = svc.rfcommChannel {
                                            Text("RFCOMM \(ch)")
                                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                                .padding(.horizontal, Space.sm)
                                                .padding(.vertical, 2)
                                                .background(Theme.well, in: Capsule())
                                        }
                                    }
                                    ForEach(svc.uuids, id: \.self) { uuid in
                                        Text(uuid)
                                            .font(.system(.subheadline, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, Space.xs)
                                Divider().opacity(0.4)
                            }
                        }
                    }
                }

                Card {
                    VStack(alignment: .leading, spacing: Space.md) {
                        HStack {
                            SectionLabel(text: "Live trace log")
                            Spacer()
                            Button("Clear") { store.diagnostics.clear() }
                                .buttonStyle(QuietButtonStyle())
                                .font(.hhMicro)
                                .foregroundStyle(.secondary)
                        }

                        if store.diagnostics.entries.isEmpty {
                            Text("No trace entries yet.")
                                .font(.hhCaption)
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: Space.xs) {
                                ForEach(store.diagnostics.entries.suffix(40).reversed()) { entry in
                                    HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                                        Text(entry.timestamp, style: .time)
                                            .font(.system(.subheadline, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Text(entry.message)
                                            .font(.system(.subheadline, design: .monospaced))
                                            .foregroundStyle(.primary.opacity(0.88))
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 520)
            .padding(Space.xl)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }
}

private struct LabeledRow: View {
    let label: String
    let value: String
    var body: some View {
        HStack {
            Text(label)
                .font(.hhCaption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.hhCaption.weight(.medium))
        }
    }
}

private struct EmptyState: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        VStack(spacing: Space.md) {
            Image(systemName: "headphones")
                .font(.system(size: 72, weight: .ultraLight))
                .foregroundStyle(.secondary)
            Text("Connect your headphones")
                .font(.title.weight(.semibold))
            Text("Turn your headphones on, or open the case. Once they connect, their controls show up here. You can pair new ones in macOS System Settings.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            Button {
                store.nearby.scanNow()
            } label: {
                Label(store.nearby.status == .scanning ? "Looking…" : "Find nearby headphones",
                      systemImage: "dot.radiowaves.left.and.right")
            }
            .buttonStyle(ProminentPillStyle())
            .disabled(store.nearby.status == .scanning)
            .padding(.top, Space.sm)

            if case .failed(let why) = store.nearby.status {
                Text(why).font(.hhMicro).foregroundStyle(.secondary)
            } else {
                Text("Put your headset in pairing mode first. It shows up in the notch with a Pair button.")
                    .font(.hhMicro).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#else
import Foundation
@main
enum AnyPodsMacOnly {
    static func main() {
        print("AnyPods is a macOS app. Build it on macOS with Xcode 16 or later.")
    }
}
#endif
