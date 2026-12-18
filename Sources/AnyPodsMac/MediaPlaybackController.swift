#if os(macOS)
import Foundation
import AppKit
import IOKit.hidsystem
import AnyPodsCore

/// Pauses and resumes macOS media playback on headset wear changes using the public HID Play/Pause media key.
///
/// Behavior:
/// - Controlled by `AppSettings.shared.autoPauseOnHeadsetRemoved` (default OFF).
/// - Pauses when wear status transitions from worn -> removed.
/// - Resumes when worn again ONLY if AnyPods was the one that paused playback.
/// - Never alters CoreAudio output/input routing.
@MainActor
final class MediaPlaybackController {
    static let shared = MediaPlaybackController()

    private var machine = AutoPauseStateMachine()

    func handleWearStatus(_ status: WearStatus) {
        let enabled = AppSettings.shared.autoPauseOnHeadsetRemoved
        let action = machine.handle(status: status, enabled: enabled)
        switch action {
        case .pause:
            trace("wear detection: headset removed -> sending play/pause media key")
            sendPlayPauseMediaKey()
        case .resume:
            trace("wear detection: headset worn again -> resuming playback")
            sendPlayPauseMediaKey()
        case .none:
            break
        }
    }

    func reset() {
        machine.reset()
    }

    private func sendPlayPauseMediaKey() {
        postMediaKey(keyCode: Int32(NX_KEYTYPE_PLAY), keyDown: true)
        postMediaKey(keyCode: Int32(NX_KEYTYPE_PLAY), keyDown: false)
    }

    private func postMediaKey(keyCode: Int32, keyDown: Bool) {
        let flags = NSEvent.ModifierFlags(rawValue: keyDown ? 0xA00 : 0xB00)
        let data1 = Int((keyCode << 16) | ((keyDown ? 0xA : 0xB) << 8))
        guard let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        ), let cgEvent = event.cgEvent else { return }
        cgEvent.post(tap: .cghidEventTap)
    }
}
#endif
