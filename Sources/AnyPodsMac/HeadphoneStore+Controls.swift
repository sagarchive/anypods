#if os(macOS)
import Foundation
import AnyPodsCore

extension HeadphoneStore {

    // MARK: - Buttons & Touch Remapping

    func currentPresetID(for capability: ButtonCapability) -> String {
        guard let keyID = capability.keyID else { return capability.defaultPresetID ?? "" }
        return deviceControls.buttonPresets[keyID] ?? capability.defaultPresetID ?? capability.presets?.first?.id ?? ""
    }

    func presetWriteState(for keyID: String) -> ControlWriteState {
        deviceControls.buttonWriteStates["preset:\(keyID)"] ?? .idle
    }

    func setButtonPreset(_ presetID: String, for capability: ButtonCapability) {
        guard let keyID = capability.keyID else { return }
        let stateKey = "preset:\(keyID)"
        guard capability.allowsPreset(presetID) else {
            deviceControls.setButtonWriteState(.rejected("Preset not allowed"), for: stateKey)
            return
        }
        let previous = deviceControls.buttonPresets[keyID]
        if isDemoMode {
            deviceControls.setButtonPreset(presetID, for: keyID)
            deviceControls.setButtonWriteState(.confirmed, for: stateKey)
            return
        }
        deviceControls.setButtonWriteState(.applying, for: stateKey)
        runCommand(
            onSuccess: {
                self.deviceControls.setButtonPreset(presetID, for: keyID)
                self.deviceControls.setButtonWriteState(.confirmed, for: stateKey)
            },
            onFailure: { message in
                self.deviceControls.restoreButtonPreset(previous, for: keyID)
                self.deviceControls.setButtonWriteState(.rejected(message), for: stateKey)
            }
        ) { driver in
            try await driver.perform(.setButtonPreset(keyID: keyID, presetID: presetID))
        }
    }

    func currentAction(for side: ControlSide, input: ControlInput, gesture: ControlGesture) -> ButtonAction {
        let key = ButtonBinding(side: side, input: input, gesture: gesture, action: .none).id
        if let existing = deviceControls.binding(for: key) {
            return existing.action
        }
        if let cap = deviceControls.buttonCapabilities.first(where: { $0.side == side && $0.input == input }),
           let def = cap.defaultAction(for: gesture) {
            return def
        }
        return .none
    }

    func buttonWriteState(for side: ControlSide, input: ControlInput, gesture: ControlGesture) -> ControlWriteState {
        let key = ButtonBinding(side: side, input: input, gesture: gesture, action: .none).id
        return deviceControls.buttonWriteStates[key] ?? .idle
    }

    /// Assigns a button/touch action with inline applying -> confirmed / rejected read-back state.
    /// Rejects actions not in the headset/profile `allowedActions` list before touching hardware.
    func setButtonAction(_ action: ButtonAction, side: ControlSide, input: ControlInput, gesture: ControlGesture) {
        let binding = ButtonBinding(side: side, input: input, gesture: gesture, action: action)
        let key = binding.id
        guard let cap = deviceControls.buttonCapabilities.first(where: { $0.side == side && $0.input == input }),
              cap.allows(action) else {
            deviceControls.setButtonWriteState(.rejected("Action not allowed"), for: key)
            return
        }

        let previousRow = deviceControls.binding(for: key)

        if isDemoMode {
            deviceControls.setButtonWriteState(.applying, for: key)
            deviceControls.upsertButtonBinding(binding)
            deviceControls.setButtonWriteState(.confirmed, for: key)
            return
        }

        deviceControls.setButtonWriteState(.applying, for: key)
        runCommand(
            onSuccess: {
                self.deviceControls.upsertButtonBinding(binding)
                self.deviceControls.setButtonWriteState(.confirmed, for: key)
            },
            onFailure: { message in
                self.deviceControls.restoreButtonBinding(previousRow, key: key)
                self.deviceControls.setButtonWriteState(.rejected(message), for: key)
            }
        ) { driver in
            try await driver.perform(.setButtonBinding(binding))
        }
    }

    func resetButtonBinding(side: ControlSide, input: ControlInput, gesture: ControlGesture) {
        guard let cap = deviceControls.buttonCapabilities.first(where: { $0.side == side && $0.input == input }),
              let defaultAction = cap.defaultAction(for: gesture) else { return }

        let binding = ButtonBinding(side: side, input: input, gesture: gesture, action: defaultAction)
        let key = binding.id
        let previousRow = deviceControls.binding(for: key)

        if isDemoMode {
            deviceControls.upsertButtonBinding(binding)
            deviceControls.setButtonWriteState(.confirmed, for: key)
            return
        }

        deviceControls.setButtonWriteState(.applying, for: key)
        runCommand(
            onSuccess: {
                self.deviceControls.upsertButtonBinding(binding)
                self.deviceControls.setButtonWriteState(.confirmed, for: key)
            },
            onFailure: { message in
                self.deviceControls.restoreButtonBinding(previousRow, key: key)
                self.deviceControls.setButtonWriteState(.rejected(message), for: key)
            }
        ) { driver in
            try await driver.perform(.resetButtonBinding(side: side, input: input, gesture: gesture))
        }
    }

    // MARK: - Multipoint Management

    func setMultipointEnabled(_ enabled: Bool) {
        guard let current = deviceControls.multipointState, current.enabled != enabled else { return }
        let previous = current
        if isDemoMode {
            deviceControls.setMultipointState(
                MultipointState(enabled: enabled, maxConnected: current.maxConnected, devices: current.devices)
            )
            deviceControls.setMultipointWriteState(.confirmed)
            return
        }
        deviceControls.setMultipointWriteState(.applying)
        runCommand(
            onSuccess: { self.deviceControls.setMultipointWriteState(.confirmed) },
            onFailure: { message in
                self.deviceControls.setMultipointState(previous)
                self.deviceControls.setMultipointWriteState(.rejected(message))
            }
        ) { driver in
            try await driver.perform(.setMultipointEnabled(enabled))
        }
    }

    func performMultipoint(_ action: MultipointAction, on device: MultipointDevice) {
        guard let current = deviceControls.multipointState else { return }
        let previous = current

        if isDemoMode {
            var updated = current.devices
            switch action {
            case .connect:
                if let idx = updated.firstIndex(where: { $0.id == device.id }) {
                    updated[idx] = MultipointDevice(id: device.id, name: device.name, connected: true, isCurrentSource: device.isCurrentSource)
                }
            case .disconnect:
                if let idx = updated.firstIndex(where: { $0.id == device.id }) {
                    updated[idx] = MultipointDevice(id: device.id, name: device.name, connected: false, isCurrentSource: false)
                }
            case .switchSource:
                updated = updated.map {
                    MultipointDevice(id: $0.id, name: $0.name, connected: $0.id == device.id ? true : $0.connected, isCurrentSource: $0.id == device.id)
                }
            case .forget:
                updated.removeAll { $0.id == device.id }
            }
            deviceControls.setMultipointState(
                MultipointState(enabled: current.enabled, maxConnected: current.maxConnected, devices: updated)
            )
            deviceControls.setMultipointWriteState(.confirmed)
            return
        }

        deviceControls.setMultipointWriteState(.applying)
        runCommand(
            onSuccess: { self.deviceControls.setMultipointWriteState(.confirmed) },
            onFailure: { message in
                self.deviceControls.setMultipointState(previous)
                self.deviceControls.setMultipointWriteState(.rejected(message))
            }
        ) { driver in
            try await driver.perform(.multipointAction(action, deviceID: device.id))
        }
    }

    // MARK: - Generic Sound Controls (Bass Boost & Parametric EQ)

    func setBassBoostLevel(_ level: Int) {
        guard let range = deviceControls.bassBoostRange else { return }
        let clamped = min(max(level, range.lowerBound), range.upperBound)
        let previous = deviceControls.bassBoostLevel
        if isDemoMode {
            deviceControls.bassBoostLevel = clamped
            return
        }
        runCommand(
            onSuccess: { self.deviceControls.bassBoostLevel = clamped },
            onFailure: { _ in self.deviceControls.bassBoostLevel = previous }
        ) { driver in
            try await driver.perform(.setBassBoostLevel(clamped))
        }
    }

    // MARK: - Noise cancelling strength, wind noise, spatial audio, high quality audio

    /// Mild / Moderate / Max style strength for noise cancelling, written and read back by the driver.
    func setAncLevel(_ level: Int) {
        let previous = deviceControls.noiseState
        var wind: Bool?
        if case .anc(_, _, let w)? = previous { wind = w }
        deviceControls.setNoiseState(.anc(level: level, adaptive: nil, windReduction: wind))
        if isDemoMode { return }
        runCommand(onSuccess: {}, onFailure: { _ in self.deviceControls.setNoiseState(previous) }) { driver in
            try await driver.perform(.setNoiseState(.anc(level: level)))
        }
    }

    func setWindReduction(_ enabled: Bool) {
        let previous = deviceControls.noiseState
        var level: Int?
        if case .anc(let l, _, _)? = previous { level = l }
        deviceControls.setNoiseState(.anc(level: level, adaptive: nil, windReduction: enabled))
        if isDemoMode { return }
        runCommand(onSuccess: {}, onFailure: { _ in self.deviceControls.setNoiseState(previous) }) { driver in
            try await driver.perform(.setNoiseState(.anc(level: nil, adaptive: nil, windReduction: enabled)))
        }
    }

    func setSpatialAudio(_ enabled: Bool) {
        let previous = deviceControls.spatialAudioOn
        deviceControls.spatialAudioOn = enabled
        if isDemoMode { return }
        runCommand(onSuccess: {}, onFailure: { _ in self.deviceControls.spatialAudioOn = previous }) { driver in
            try await driver.perform(.setSpatialAudio(enabled ? .fixed : .off))
        }
    }

    func setHighQualityAudio(_ enabled: Bool) {
        let previous = deviceControls.highQualityAudio
        deviceControls.highQualityAudio = enabled
        if isDemoMode { return }
        runCommand(onSuccess: {}, onFailure: { _ in self.deviceControls.highQualityAudio = previous }) { driver in
            try await driver.perform(.setCodecPriority(prioritizeQuality: enabled))
        }
    }

    func commitParametricBands(_ bands: [PEQBand]) {
        let previous = deviceControls.parametricBands
        if isDemoMode {
            deviceControls.parametricBands = bands
            selectEqPreset("custom")
            return
        }
        deviceControls.parametricBands = bands   // the graph moves now; a refused write puts it back
        runCommand(
            onSuccess: { self.deviceControls.parametricBands = bands },
            onFailure: { _ in self.deviceControls.parametricBands = previous }
        ) { driver in
            try await driver.perform(.setParametricEqualizer(bands))
        }
    }

    // MARK: Universal sound profiles

    /// This device's bands as (frequencies, gains, range, step), whatever kind of EQ it has. `nil` when the curve cannot be shaped.
    private var curveBands: (freqs: [Double], gains: [Double], range: ClosedRange<Double>, step: Double)? {
        if case .parametric(_, let gain, _, _, _) = deviceControls.equalizerConfiguration, !deviceControls.parametricBands.isEmpty {
            let bands = deviceControls.parametricBands
            return (bands.map(\.frequencyHz), bands.map(\.gainDb), gain.minimum...gain.maximum, 0.1)
        }
        guard !eqBands.isEmpty, eqBands.count == eqBandLabels.count else { return nil }
        return (ProEqualizerCard.frequencies(for: eqBandLabels), eqBands.map(Double.init),
                Double(eqRange.lowerBound)...Double(eqRange.upperBound), 1)
    }

    /// Writes gains to whichever kind of EQ the device has.
    private func writeCurve(_ gains: [Double]) {
        if case .parametric = deviceControls.equalizerConfiguration, !deviceControls.parametricBands.isEmpty {
            commitParametricBands(zip(deviceControls.parametricBands, gains).map {
                PEQBand(filterType: $0.filterType, frequencyHz: $0.frequencyHz, gainDb: $1, qFactor: $0.qFactor)
            })
        } else {
            eqBands = gains.map { Int($0.rounded()) }
            eqPreset = "custom"
            commitEqBands()
        }
    }

    /// Applies one of the universal profiles, read at this device's own bands (see `SoundProfile`). Same names on every device.
    func applyProfile(_ profile: SoundProfile) {
        guard let bands = curveBands else { return }
        writeCurve(profile.gains(at: bands.freqs, range: bands.range, step: bands.step))
    }

    /// The profile the current curve matches. `nil` = Custom (or a built-in preset is in use, which no profile matches).
    func activeProfile() -> SoundProfile? {
        guard let bands = curveBands, usesOwnCurve else { return nil }
        return SoundProfile.matching(bands.gains, at: bands.freqs, range: bands.range, step: bands.step)
    }

    /// True unless one of the headphone's built-in presets is in charge of the sound.
    var usesOwnCurve: Bool { eqPreset == nil || eqPreset == "custom" || eqPresets.isEmpty }

    /// The user's own curve for this device, saved whenever an edit leaves every profile (so Custom can bring it back).
    var savedCustomCurve: [Double]? {
        guard let key = customCurveKey, let curve = UserDefaults.standard.array(forKey: key) as? [Double],
              curve.count == curveBands?.gains.count else { return nil }
        return curve
    }

    func applySavedCustomCurve() {
        if let curve = savedCustomCurve { writeCurve(curve) }
    }

    /// Called after a hand edit is committed: keeps the curve as this device's Custom unless it equals a profile.
    func rememberCustomCurveIfNeeded() {
        guard let key = customCurveKey, let bands = curveBands, usesOwnCurve,
              SoundProfile.matching(bands.gains, at: bands.freqs, range: bands.range, step: bands.step) == nil else { return }
        UserDefaults.standard.set(bands.gains, forKey: key)
    }

    private var customCurveKey: String? { (activeDevice?.name).map { "hh.customCurve.\($0)" } }
}
#endif
