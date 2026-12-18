#if os(macOS)
import Foundation
import Observation
import AnyPodsCore

/// Focused state holder for capability-gated Stage 0+ controls (Buttons, Multipoint, Parametric EQ, Bass Boost).
/// Keeps `HeadphoneStore` small and preserves `private(set)` encapsulation.
@MainActor
@Observable
final class DeviceControlsState {
    var activeSection: String = "sound" // "sound", "buttons", "multipoint"

    private(set) var capabilities: HeadphoneCapabilities?
    private(set) var noiseState: NoiseControlState?
    private(set) var ancLevelRange: ClosedRange<Int>?
    private(set) var equalizerConfiguration: EqualizerConfiguration?
    var parametricBands: [PEQBand] = []
    private(set) var bassBoostRange: ClosedRange<Int>?
    var bassBoostLevel: Int?

    private(set) var buttonCapabilities: [ButtonCapability] = []
    private(set) var buttonBindings: [ButtonBinding] = []
    private(set) var buttonPresets: [String: String] = [:]
    private(set) var buttonWriteStates: [String: ControlWriteState] = [:]
    private(set) var wearStatus: WearStatus?

    private(set) var multipointState: MultipointState?
    private(set) var multipointWriteState: ControlWriteState = .idle

    var ncAmbToggleCapability: ButtonCapability? {
        buttonCapabilities.first { $0.keyID == SonyButtons.ncAmbToggleKeyID }
    }
    var remappableButtonCapabilities: [ButtonCapability] {
        buttonCapabilities.filter { $0.keyID != SonyButtons.ncAmbToggleKeyID }
    }
    var supportsButtons: Bool { !remappableButtonCapabilities.isEmpty }
    var supportsMultipoint: Bool {
        capabilities?.userVisibleFeatures.contains(.multipoint) == true && multipointState != nil
    }

    func apply(capabilities caps: HeadphoneCapabilities) {
        capabilities = caps
        let visible = Set(caps.userVisibleFeatures)
        ancLevelRange = caps.ancLevelRange.map { $0.minimum...$0.maximum }
        equalizerConfiguration = caps.resolvedEqualizerConfiguration
        buttonCapabilities = visible.contains(.gestureConfiguration) ? caps.buttonCapabilities : []
        bassBoostRange = visible.contains(.bassBoost) ? caps.bassBoostRange.map { $0.minimum...$0.maximum } : nil
    }

    func apply(snapshot: HeadphoneSnapshot, acceptNoise: Bool) {
        if acceptNoise { noiseState = snapshot.noiseState }
        if let peq = snapshot.equalizer?.parametricBands { parametricBands = peq }
        if let bindings = snapshot.buttonBindings { buttonBindings = bindings }
        if let presets = snapshot.buttonPresets { buttonPresets = presets }
        if let mp = snapshot.multipoint { multipointState = mp }
        if let bass = snapshot.bassBoostLevel { bassBoostLevel = bass }
        if let wear = snapshot.wearStatus {
            wearStatus = wear
            MediaPlaybackController.shared.handleWearStatus(wear)
        }
    }

    func reset() {
        capabilities = nil
        noiseState = nil
        ancLevelRange = nil
        equalizerConfiguration = nil
        parametricBands = []
        bassBoostRange = nil
        bassBoostLevel = nil
        buttonCapabilities = []
        buttonBindings = []
        buttonPresets = [:]
        buttonWriteStates = [:]
        wearStatus = nil
        MediaPlaybackController.shared.reset()
        multipointState = nil
        multipointWriteState = .idle
        activeSection = "sound"
    }

    func binding(for key: String) -> ButtonBinding? {
        buttonBindings.first { $0.id == key }
    }

    func upsertButtonBinding(_ binding: ButtonBinding) {
        if let idx = buttonBindings.firstIndex(where: { $0.id == binding.id }) {
            buttonBindings[idx] = binding
        } else {
            buttonBindings.append(binding)
        }
    }

    func restoreButtonBinding(_ previous: ButtonBinding?, key: String) {
        if let previous {
            upsertButtonBinding(previous)
        } else {
            buttonBindings.removeAll { $0.id == key }
        }
    }

    func setButtonPreset(_ presetID: String, for keyID: String) {
        buttonPresets[keyID] = presetID
    }

    func restoreButtonPreset(_ previous: String?, for keyID: String) {
        if let previous { buttonPresets[keyID] = previous } else { buttonPresets.removeValue(forKey: keyID) }
    }

    func setButtonWriteState(_ state: ControlWriteState, for key: String) {
        buttonWriteStates[key] = state
    }

    func setMultipointState(_ state: MultipointState) {
        multipointState = state
    }

    func setMultipointWriteState(_ state: ControlWriteState) {
        multipointWriteState = state
    }

    func setNoiseState(_ state: NoiseControlState?) {
        noiseState = state
    }

    func setDemoData(bindings: [ButtonBinding], multipoint: MultipointState, bassBoost: Int?) {
        buttonBindings = bindings
        multipointState = multipoint
        bassBoostLevel = bassBoost
    }
}
#endif
