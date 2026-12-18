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

    func commitParametricBands(_ bands: [PEQBand]) {
        let previous = deviceControls.parametricBands
        if isDemoMode {
            deviceControls.parametricBands = bands
            selectEqPreset("custom")
            return
        }
        runCommand(
            onSuccess: { self.deviceControls.parametricBands = bands },
            onFailure: { _ in self.deviceControls.parametricBands = previous }
        ) { driver in
            try await driver.perform(.setParametricEqualizer(bands))
        }
    }
}
#endif
