#if os(macOS)
import Foundation
import Observation
import ServiceManagement
import Carbon

enum HUDPosition: String, CaseIterable, Identifiable {
    case topCenter = "topCenter"
    case topRight = "topRight"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .topCenter: "Top Center (Dynamic)"
        case .topRight: "Top Right (Notification)"
        }
    }
}

/// Persistent user preferences for AnyPods.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    var showConnectionHUD: Bool {
        didSet {
            defaults.set(showConnectionHUD, forKey: "hh.showConnectionHUD")
            onPopupsChanged?()   // pop-ups off = nothing to listen for
        }
    }
    @ObservationIgnored var onPopupsChanged: (() -> Void)?
    /// Nothing about a headset shows (menu bar icon, window device) while none is connected.
    var hideWhenDisconnected: Bool {
        didSet { defaults.set(hideWhenDisconnected, forKey: "hh.hideWhenDisconnected") }
    }
    var hudPosition: HUDPosition {
        didSet { defaults.set(hudPosition.rawValue, forKey: "hh.hudPosition") }
    }
    var preserveStereoAudio: Bool {
        didSet { defaults.set(preserveStereoAudio, forKey: "hh.preserveStereoAudio") }
    }
    var autoSwitchAudioOutput: Bool {
        didSet { defaults.set(autoSwitchAudioOutput, forKey: "hh.autoSwitchAudioOutput") }
    }
    var autoPauseOnHeadsetRemoved: Bool {
        didSet { defaults.set(autoPauseOnHeadsetRemoved, forKey: "hh.autoPauseOnHeadsetRemoved") }
    }
    var showBatteryInMenuBar: Bool {
        didSet { defaults.set(showBatteryInMenuBar, forKey: "hh.showBatteryInMenuBar.v2") }
    }
    var lowBatteryAlerts: Bool {
        didSet { defaults.set(lowBatteryAlerts, forKey: "hh.lowBatteryAlerts") }
    }
    var lowBatteryThreshold: Int {
        didSet { defaults.set(lowBatteryThreshold, forKey: "hh.lowBatteryThreshold") }
    }
    var globalHotkeysEnabled: Bool {
        didSet {
            defaults.set(globalHotkeysEnabled, forKey: "hh.globalHotkeysEnabled")
            HotkeyManager.shared.setEnabled(globalHotkeysEnabled)
        }
    }
    var launchAtLogin: Bool {
        didSet { updateLaunchAtLogin(launchAtLogin) }
    }

    private init() {
        defaults.register(defaults: [
            "hh.showConnectionHUD": true,
            "hh.hudPosition": HUDPosition.topCenter.rawValue,
            "hh.hideWhenDisconnected": true,
            "hh.preserveStereoAudio": false,
            "hh.autoSwitchAudioOutput": false,
            "hh.autoPauseOnHeadsetRemoved": false,
            "hh.showBatteryInMenuBar.v2": true,
            "hh.lowBatteryAlerts": true,
            "hh.lowBatteryThreshold": 20,
            "hh.globalHotkeysEnabled": true,
        ])
        self.showConnectionHUD = defaults.bool(forKey: "hh.showConnectionHUD")
        self.hideWhenDisconnected = defaults.bool(forKey: "hh.hideWhenDisconnected")
        self.hudPosition = HUDPosition(rawValue: defaults.string(forKey: "hh.hudPosition") ?? "") ?? .topCenter
        self.preserveStereoAudio = defaults.bool(forKey: "hh.preserveStereoAudio")
        self.autoSwitchAudioOutput = defaults.bool(forKey: "hh.autoSwitchAudioOutput")
        self.autoPauseOnHeadsetRemoved = defaults.bool(forKey: "hh.autoPauseOnHeadsetRemoved")
        self.showBatteryInMenuBar = defaults.bool(forKey: "hh.showBatteryInMenuBar.v2")
        self.lowBatteryAlerts = defaults.bool(forKey: "hh.lowBatteryAlerts")
        self.lowBatteryThreshold = max(5, min(50, defaults.integer(forKey: "hh.lowBatteryThreshold")))
        self.globalHotkeysEnabled = defaults.bool(forKey: "hh.globalHotkeysEnabled")
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            trace("launch-at-login requires bundled .app (\(error.localizedDescription))")
        }
    }
}

/// System-wide keyboard shortcuts using Carbon HotKey APIs (no Accessibility permission required):
/// - `⌃⌥N`: Cycle Noise Control mode on active headset
/// - `⌃⌥H`: Show floating AirPods-style Status HUD
@MainActor
final class HotkeyManager {
    static let shared = HotkeyManager()

    var onCycleNoiseMode: (() -> Void)?
    var onShowHUD: (() -> Void)?

    private var eventHandler: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let signature: OSType = 0x48485542 // 'HHUB'

    func setEnabled(_ enabled: Bool) {
        unregisterAll()
        guard enabled else { return }
        installHandlerIfNeeded()
        // ⌃⌥N (kVK_ANSI_N = 0x2D)
        register(id: 1, keyCode: UInt32(kVK_ANSI_N), modifiers: UInt32(controlKey | optionKey))
        // ⌃⌥H (kVK_ANSI_H = 0x04)
        register(id: 2, keyCode: UInt32(kVK_ANSI_H), modifiers: UInt32(controlKey | optionKey))
    }

    private func installHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ in
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard status == noErr else { return noErr }
            let id = hkID.id
            Task { @MainActor in
                switch id {
                case 1: HotkeyManager.shared.onCycleNoiseMode?()
                case 2: HotkeyManager.shared.onShowHUD?()
                default: break
                }
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, nil, &eventHandler)
    }

    private func register(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: signature, id: id)
        if RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
            hotKeyRefs.append(ref)
        }
    }

    private func unregisterAll() {
        for ref in hotKeyRefs { UnregisterEventHotKey(ref) }
        hotKeyRefs.removeAll()
    }
}
#endif
