#if os(macOS)
import Foundation
import AnyPodsCore

extension HeadphoneStore {

    var activeDeviceKey: String? {
        if let addr = activeAddress, !addr.isEmpty { return Self.normalize(addr) }
        if let id = selectedDeviceID, !id.isEmpty { return id }
        return nil
    }

    var activeScenes: [HeadphoneScene] {
        guard let key = activeDeviceKey else { return [] }
        return sceneStore.scenes(for: key)
    }

    var estimatedBatteryRemainingText: String? {
        guard let key = activeDeviceKey else { return nil }
        return batteryMonitor.estimatedRemainingText(for: key, snapshot: battery)
    }

    /// Captures the current headset state as a named scene for the active device.
    func saveCurrentScene(named rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let key = activeDeviceKey else { return }
        let snap = HeadphoneSnapshot(
            identity: DeviceIdentity(displayName: name, brand: activeDevice?.brand ?? .unknown),
            connected: phase == .ready,
            battery: battery,
            noiseMode: noiseMode,
            ambientLevel: supportsAmbientLevel ? ambientLevel : nil,
            voiceFocus: supportsVoiceFocus ? voiceFocus : nil,
            lowLatency: supportsLowLatency ? lowLatency : nil,
            equalizer: eqPreset.map { EqualizerState(preset: $0, bands: eqBands) },
            ultMode: supportsUltMode ? ultMode : nil
        )
        let scene = HeadphoneScene.capture(name: trimmed, deviceKey: key, from: snap)
        sceneStore.save(scene)
        trace("scene saved: '\(trimmed)' for \(key)")
    }

    func deleteScene(_ scene: HeadphoneScene) {
        sceneStore.delete(id: scene.id)
        trace("scene deleted: '\(scene.name)'")
    }

    /// Applies every capability-supported command in `scene` sequentially with read-back verification.
    func applyScene(_ scene: HeadphoneScene) {
        if isDemoMode {
            if let mode = scene.noiseMode, noiseModes.contains(mode) { select(mode) }
            if let lvl = scene.ambientLevel, supportsAmbientLevel { ambientLevel = lvl; commitAmbientLevel() }
            if let vf = scene.voiceFocus, supportsVoiceFocus { setVoiceFocus(vf) }
            if let preset = scene.equalizerPreset, eqPresets.contains(where: { $0.id == preset }) { selectEqPreset(preset) }
            if let ult = scene.ultMode, supportsUltMode { setUlt(ult) }
            if let ll = scene.lowLatency, supportsLowLatency { setLowLatency(ll) }
            if settings.showConnectionHUD {
                ConnectionMonitor.shared.showHUD(store: self, reason: .sceneApplied(name: scene.name), userInitiated: true)
            }
            return
        }

        guard let caps = currentCapabilities else { return }
        let commands = scene.commands(for: caps)
        guard !commands.isEmpty else { return }

        runCommand(
            onSuccess: {
                if self.settings.showConnectionHUD {
                    ConnectionMonitor.shared.showHUD(store: self, reason: .sceneApplied(name: scene.name), userInitiated: true)
                }
            },
            onFailure: { message in
                self.show("Scene failed: \(message)")
            }
        ) { driver in
            for cmd in commands {
                try await driver.perform(cmd)
            }
        }
    }
}
#endif
