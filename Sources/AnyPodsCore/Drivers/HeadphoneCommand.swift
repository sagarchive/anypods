import Foundation

public enum HeadphoneCommand: Sendable, Equatable {
    case setNoiseMode(NoiseControlMode)
    case setAmbientLevel(Int)
    case setVoiceFocus(Bool)
    case setLowLatency(Bool)
    case setEqualizerPreset(String)
    case setEqualizerBands([Double])
    case setUltMode(UltMode)
    case setButtonSoundEffect(id: String, enabled: Bool)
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
    case timeout

    public var errorDescription: String? {
        switch self {
        case .unsupportedCommand(let value): "This headset does not expose: \(value)"
        case .notConnected: "The headset is not connected."
        case .transportUnavailable(let value): "Bluetooth transport unavailable: \(value)"
        case .malformedResponse(let value): "The headset returned an invalid response: \(value)"
        case .deviceRejected(let value): "The headset rejected the command: \(value)"
        case .timeout: "The headset did not respond before the timeout."
        }
    }
}
