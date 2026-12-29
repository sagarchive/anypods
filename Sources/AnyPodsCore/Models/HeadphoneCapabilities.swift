import Foundation

public enum NoiseControlMode: String, Codable, CaseIterable, Sendable {
    case off
    case noiseCancellation
    case transparency
    case adaptive
    case windReduction
}

public enum HeadphoneFeature: String, Codable, CaseIterable, Sendable {
    case battery
    case perEarbudBattery
    case caseBattery
    case noiseControl
    case transparency
    case ambientLevel
    case ambientVoiceFocus
    case equalizerPresets
    case customEqualizer
    case spatialAudio
    case multipoint
    case playbackControls
    case microphoneControls
    case wearDetection
    case gestureConfiguration
    case findEarbuds
    case speakToChat
    case automaticPowerOff
    case firmwareInformation
    case firmwareUpdate
    case lowLatencyMode
    case deviceVolume
    case ultMode
    case buttonSoundEffects
    case autoPause
    case touchLock
    case touchSensitivity
    case voicePromptLanguage
    case safeListening
    case codecPriority
    case upscaling
    case sidetone
    case bassBoost
    case deviceName
    case parametricEqualizer
    case earTipFitTest
    case factoryReset

    /// Destructive operations (OTA flashing, factory reset) must never be auto-exposed in normal UI.
    public var isDestructive: Bool {
        self == .firmwareUpdate || self == .factoryReset
    }
}

public enum SupportConfidence: String, Codable, Sendable {
    /// Exercised against the named model and firmware on physical hardware.
    case hardwareVerified
    /// Protocol and command are known, but this exact model/firmware needs testing.
    case protocolKnown
    /// Inferred from a related model or incomplete captures. Hidden from normal controls.
    case experimental
    /// No implementation or reliable protocol evidence.
    case unsupported
}

public struct FeatureSupport: Codable, Hashable, Sendable {
    public let feature: HeadphoneFeature
    public let confidence: SupportConfidence
    public let notes: String?

    public init(_ feature: HeadphoneFeature, confidence: SupportConfidence, notes: String? = nil) {
        self.feature = feature
        self.confidence = confidence
        self.notes = notes
    }
}

public struct IntegerRange: Codable, Hashable, Sendable {
    public let minimum: Int
    public let maximum: Int

    public init(minimum: Int, maximum: Int) {
        self.minimum = minimum
        self.maximum = max(minimum, maximum)
    }
}

/// Sony's ULT sound modes (the ULT button on ULT WEAR-class headphones): off, ULT 1, ULT 2.
public enum UltMode: Int, Codable, CaseIterable, Sendable {
    case off = 0, ult1 = 1, ult2 = 2

    public var title: String {
        switch self {
        case .off: "Off"
        case .ult1: "ULT 1"
        case .ult2: "ULT 2"
        }
    }
}

/// One sound effect the ULT button can cycle through, and whether it is currently part of the cycle.
public struct SoundEffectSlot: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public var enabled: Bool
    public init(id: String, title: String, enabled: Bool) { self.id = id; self.title = title; self.enabled = enabled }
}

public struct EqualizerPreset: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}

/// What the headset's equalizer is set to right now. `bands` are in dB steps, first entry is bass when present.
public struct EqualizerState: Codable, Hashable, Sendable {
    public let preset: String
    public let bands: [Int]
    public let parametricBands: [PEQBand]?

    public init(
        preset: String,
        bands: [Int],
        parametricBands: [PEQBand]? = nil
    ) {
        self.preset = preset
        self.bands = bands
        self.parametricBands = parametricBands
    }
}

public struct HeadphoneCapabilities: Codable, Hashable, Sendable {
    public let features: [FeatureSupport]
    public let noiseModes: [NoiseControlMode]
    public let ambientLevelRange: IntegerRange?
    public let ancLevelRange: IntegerRange?
    public let supportsAdaptiveAnc: Bool
    public let supportsWindReduction: Bool
    public let equalizerBandCount: Int?
    public let equalizerPresets: [EqualizerPreset]
    public let equalizerBandLabels: [String]
    public let equalizerRange: IntegerRange?
    public let equalizerConfiguration: EqualizerConfiguration?
    public let buttonCapabilities: [ButtonCapability]
    public let supportsMultipointList: Bool
    /// Multipoint row actions the driver can perform; the UI shows only these buttons.
    public let multipointActions: Set<MultipointAction>
    public let bassBoostRange: IntegerRange?
    public let sidetoneLevels: [String]
    public let autoPowerOffOptions: [Int]
    public let voicePromptLanguages: [String]

    public init(
        features: [FeatureSupport],
        noiseModes: [NoiseControlMode] = [],
        ambientLevelRange: IntegerRange? = nil,
        ancLevelRange: IntegerRange? = nil,
        supportsAdaptiveAnc: Bool = false,
        supportsWindReduction: Bool = false,
        equalizerBandCount: Int? = nil,
        equalizerPresets: [EqualizerPreset] = [],
        equalizerBandLabels: [String] = [],
        equalizerRange: IntegerRange? = nil,
        equalizerConfiguration: EqualizerConfiguration? = nil,
        buttonCapabilities: [ButtonCapability] = [],
        supportsMultipointList: Bool = false,
        multipointActions: Set<MultipointAction> = [.connect, .disconnect, .forget, .switchSource],
        bassBoostRange: IntegerRange? = nil,
        sidetoneLevels: [String] = [],
        autoPowerOffOptions: [Int] = [],
        voicePromptLanguages: [String] = []
    ) {
        self.features = features
        self.noiseModes = noiseModes
        self.ambientLevelRange = ambientLevelRange
        self.ancLevelRange = ancLevelRange
        self.supportsAdaptiveAnc = supportsAdaptiveAnc
        self.supportsWindReduction = supportsWindReduction
        self.equalizerBandCount = equalizerBandCount
        self.equalizerPresets = equalizerPresets
        self.equalizerBandLabels = equalizerBandLabels
        self.equalizerRange = equalizerRange
        self.equalizerConfiguration = equalizerConfiguration
        self.buttonCapabilities = buttonCapabilities
        self.supportsMultipointList = supportsMultipointList
        self.multipointActions = multipointActions
        self.bassBoostRange = bassBoostRange
        self.sidetoneLevels = sidetoneLevels
        self.autoPowerOffOptions = autoPowerOffOptions
        self.voicePromptLanguages = voicePromptLanguages
    }

    /// Resolves the typed `EqualizerConfiguration`, falling back to legacy graphic/preset fields for existing drivers.
    public var resolvedEqualizerConfiguration: EqualizerConfiguration? {
        if let equalizerConfiguration { return equalizerConfiguration }
        if !equalizerBandLabels.isEmpty, let range = equalizerRange {
            return .graphic(bandLabels: equalizerBandLabels, range: range, step: 1.0, presets: equalizerPresets)
        }
        if !equalizerPresets.isEmpty {
            return .presetOnly(presets: equalizerPresets)
        }
        return nil
    }

    public func support(for feature: HeadphoneFeature) -> FeatureSupport? {
        features.first { $0.feature == feature }
    }

    /// Only verified or protocol-known non-destructive controls appear in the normal UI.
    public var userVisibleFeatures: [HeadphoneFeature] {
        features
            .filter { !$0.feature.isDestructive && ($0.confidence == .hardwareVerified || $0.confidence == .protocolKnown) }
            .map(\.feature)
    }
}
