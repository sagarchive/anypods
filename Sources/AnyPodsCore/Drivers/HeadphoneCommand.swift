import Foundation

public enum HeadphoneCommand: Sendable, Equatable {
    case setNoiseMode(NoiseControlMode)
    case setNoiseState(NoiseControlState)
    case setAmbientLevel(Int)
    case setVoiceFocus(Bool)
    case setLowLatency(Bool)
    case setEqualizerPreset(String)
    case setEqualizerBands([Double])
    case setParametricEqualizer([PEQBand])
    case setUltMode(UltMode)
    case setButtonSoundEffect(id: String, enabled: Bool)
    case setButtonPreset(keyID: String, presetID: String)
    case setButtonBinding(ButtonBinding)
    case resetButtonBinding(side: ControlSide, input: ControlInput, gesture: ControlGesture)
    case setMultipointEnabled(Bool)
    case multipointAction(MultipointAction, deviceID: String)
    case setWearDetection(Bool)
    case setAutoPause(Bool)
    case setTouchLock(Bool)
    case setTouchSensitivity(Int)
    case setVoicePromptLanguage(String)
    case setSpeakToChat(Bool)
    case setSafeListeningLimit(enabled: Bool, limitDb: Int?)
    case setCodecPriority(prioritizeQuality: Bool)
    case setUpscaling(Bool)
    case setSidetoneLevel(Int)
    case setSpatialAudio(SpatialAudioMode)
    case setBassBoostLevel(Int)
    case setDeviceName(String)
    case setFeature(HeadphoneFeature, enabled: Bool)
    case findEarbuds(side: EarbudSide)
    case setAutomaticPowerOff(minutes: Int?)
}

public enum EarbudSide: String, Codable, Sendable {
    case left, right, both
}

public enum DriverError: Error, LocalizedError, Sendable {
    case unsupportedCommand(String)
    case notConnected
    case transportUnavailable(String)
    case malformedResponse(String)
    case deviceRejected(String)
    /// The earbuds refused because they are not being worn (realme answers status 0x0E while the buds are in the case).
    case notWorn
    case timeout

    public var errorDescription: String? {
        switch self {
        case .unsupportedCommand(let value): "This headset does not expose: \(value)"
        case .notConnected: "The headset is not connected."
        case .transportUnavailable(let value): "Bluetooth transport unavailable: \(value)"
        case .malformedResponse(let value): "The headset returned an invalid response: \(value)"
        case .deviceRejected(let value): "The headset rejected the command: \(value)"
        case .notWorn: "Wear the earbuds to change this"
        case .timeout: "The headset did not respond before the timeout."
        }
    }
}
