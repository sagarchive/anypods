import Foundation

/// A saved per-device preset ("Commute", "Focus", "Gaming", etc.) that replays
/// multiple capability-gated headset settings in one action.
public struct HeadphoneScene: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    /// Device key (Bluetooth address when available, otherwise normalized display name).
    public let deviceKey: String
    public let noiseMode: NoiseControlMode?
    public let ambientLevel: Int?
    public let voiceFocus: Bool?
    public let equalizerPreset: String?
    public let equalizerBands: [Double]?
    public let ultMode: UltMode?
    public let lowLatency: Bool?
    public let spatialAudio: SpatialAudioMode?
    public let speakToChat: Bool?

    public init(
        id: UUID = UUID(),
        name: String,
        deviceKey: String,
        noiseMode: NoiseControlMode? = nil,
        ambientLevel: Int? = nil,
        voiceFocus: Bool? = nil,
        equalizerPreset: String? = nil,
        equalizerBands: [Double]? = nil,
        ultMode: UltMode? = nil,
        lowLatency: Bool? = nil,
        spatialAudio: SpatialAudioMode? = nil,
        speakToChat: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.deviceKey = deviceKey
        self.noiseMode = noiseMode
        self.ambientLevel = ambientLevel
        self.voiceFocus = voiceFocus
        self.equalizerPreset = equalizerPreset
        self.equalizerBands = equalizerBands
        self.ultMode = ultMode
        self.lowLatency = lowLatency
        self.spatialAudio = spatialAudio
        self.speakToChat = speakToChat
    }

    /// Captures the current user-configurable state from a live `HeadphoneSnapshot`.
    public static func capture(
        name: String,
        deviceKey: String,
        from snapshot: HeadphoneSnapshot
    ) -> HeadphoneScene {
        HeadphoneScene(
            name: name,
            deviceKey: deviceKey,
            noiseMode: snapshot.noiseMode,
            ambientLevel: snapshot.ambientLevel,
            voiceFocus: snapshot.voiceFocus,
            equalizerPreset: snapshot.equalizer?.preset,
            equalizerBands: snapshot.equalizer.flatMap { $0.bands.isEmpty ? nil : $0.bands.map(Double.init) },
            ultMode: snapshot.ultMode,
            lowLatency: snapshot.lowLatency,
            spatialAudio: snapshot.spatialAudio,
            speakToChat: snapshot.speakToChat
        )
    }

    /// Generates only the `HeadphoneCommand`s supported by `capabilities` at runtime.
    /// Unsupported or unadvertised controls are skipped safely.
    public func commands(for capabilities: HeadphoneCapabilities) -> [HeadphoneCommand] {
        var out: [HeadphoneCommand] = []
        let visible = Set(capabilities.userVisibleFeatures)

        if let noiseMode, visible.contains(.noiseControl), capabilities.noiseModes.contains(noiseMode) {
            out.append(.setNoiseMode(noiseMode))
        }
        if let ambientLevel, visible.contains(.ambientLevel), let range = capabilities.ambientLevelRange {
            let clamped = min(range.maximum, max(range.minimum, ambientLevel))
            out.append(.setAmbientLevel(clamped))
        }
        if let voiceFocus, visible.contains(.ambientVoiceFocus) {
            out.append(.setVoiceFocus(voiceFocus))
        }
        if let equalizerPreset, visible.contains(.equalizerPresets),
           capabilities.equalizerPresets.contains(where: { $0.id == equalizerPreset }) {
            out.append(.setEqualizerPreset(equalizerPreset))
        }
        if let equalizerBands, !equalizerBands.isEmpty, visible.contains(.customEqualizer) {
            out.append(.setEqualizerBands(equalizerBands))
        }
        if let ultMode, visible.contains(.ultMode) {
            out.append(.setUltMode(ultMode))
        }
        if let lowLatency, visible.contains(.lowLatencyMode) {
            out.append(.setLowLatency(lowLatency))
        }
        if let spatialAudio, visible.contains(.spatialAudio) {
            out.append(.setSpatialAudio(spatialAudio))
        }
        if let speakToChat, visible.contains(.speakToChat) {
            out.append(.setSpeakToChat(speakToChat))
        }
        return out
    }
}

/// Immutable value container for saved per-device scenes.
public struct SceneLibrary: Codable, Equatable, Sendable {
    public private(set) var scenes: [HeadphoneScene]

    public init(scenes: [HeadphoneScene] = []) {
        self.scenes = scenes
    }

    public func scenes(forDevice key: String) -> [HeadphoneScene] {
        scenes.filter { $0.deviceKey == key }
    }

    public func saving(_ scene: HeadphoneScene) -> SceneLibrary {
        var next = scenes
        if let idx = next.firstIndex(where: { $0.id == scene.id }) {
            next[idx] = scene
        } else {
            next.append(scene)
        }
        return SceneLibrary(scenes: next)
    }

    public func deleting(id: UUID) -> SceneLibrary {
        SceneLibrary(scenes: scenes.filter { $0.id != id })
    }
}
