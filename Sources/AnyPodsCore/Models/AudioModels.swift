import Foundation

/// Continuous floating-point range (Codable, Hashable, Sendable).
public struct DoubleRange: Codable, Hashable, Sendable {
    public let minimum: Double
    public let maximum: Double

    public init(minimum: Double, maximum: Double) {
        self.minimum = minimum
        self.maximum = max(minimum, maximum)
    }

    public func clamp(_ value: Double) -> Double {
        min(maximum, max(minimum, value))
    }
}

/// Biquad filter type used by parametric equalizers (Nothing 8-band, JBL 10-band).
public enum PEQFilterType: String, Codable, Hashable, Sendable, CaseIterable {
    case lowShelf
    case peaking
    case highShelf
    case lowPass
    case highPass

    public var title: String {
        switch self {
        case .lowShelf: "Low shelf"
        case .peaking: "Peaking"
        case .highShelf: "High shelf"
        case .lowPass: "Low pass"
        case .highPass: "High pass"
        }
    }
}

/// One parametric equalizer band: filter shape, centre frequency (Hz), gain (dB), and Q factor.
public struct PEQBand: Codable, Hashable, Sendable {
    public let filterType: PEQFilterType
    public let frequencyHz: Double
    public let gainDb: Double
    public let qFactor: Double

    public init(filterType: PEQFilterType, frequencyHz: Double, gainDb: Double, qFactor: Double) {
        self.filterType = filterType
        self.frequencyHz = frequencyHz
        self.gainDb = gainDb
        self.qFactor = qFactor
    }
}

/// Runtime equalizer archetype reported in `HeadphoneCapabilities`.
public enum EqualizerConfiguration: Codable, Hashable, Sendable {
    case graphic(bandLabels: [String], range: IntegerRange, step: Double, presets: [EqualizerPreset])
    case parametric(
        bandCount: Int,
        gainRange: DoubleRange,
        frequencyRangeHz: DoubleRange,
        qRange: DoubleRange,
        presets: [EqualizerPreset]
    )
    case presetOnly(presets: [EqualizerPreset])

    public var presets: [EqualizerPreset] {
        switch self {
        case .graphic(_, _, _, let presets): presets
        case .parametric(_, _, _, _, let presets): presets
        case .presetOnly(let presets): presets
        }
    }
}

/// Normalized noise control state aligned with all vendor RE specifications.
/// Converts cleanly to/from legacy `NoiseControlMode` so existing call sites stay intact.
public enum NoiseControlState: Codable, Hashable, Sendable {
    case off
    case anc(level: Int? = nil, adaptive: Bool? = nil, windReduction: Bool? = nil)
    case transparency(level: Int? = nil, voiceFocus: Bool? = nil)

    public var primaryMode: NoiseControlMode {
        switch self {
        case .off:
            return .off
        case .anc(_, let adaptive, let wind):
            if adaptive == true { return .adaptive }
            if wind == true { return .windReduction }
            return .noiseCancellation
        case .transparency:
            return .transparency
        }
    }

    public init(mode: NoiseControlMode, ambientLevel: Int? = nil, voiceFocus: Bool? = nil) {
        switch mode {
        case .off:
            self = .off
        case .noiseCancellation:
            self = .anc(level: nil, adaptive: false, windReduction: false)
        case .adaptive:
            self = .anc(level: nil, adaptive: true, windReduction: false)
        case .windReduction:
            self = .anc(level: nil, adaptive: false, windReduction: true)
        case .transparency:
            self = .transparency(level: ambientLevel, voiceFocus: voiceFocus)
        }
    }
}

/// Wear / in-ear detection state reported by a headset.
public enum WearStatus: String, Codable, Hashable, Sendable {
    case unknown
    case worn
    case notWorn
    case inCase
    case leftOnly
    case rightOnly

    public var isWorn: Bool {
        self == .worn || self == .leftOnly || self == .rightOnly
    }
}

/// Spatial audio / head-tracking mode.
public enum SpatialAudioMode: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    case fixed
    case headTracking

    public var title: String {
        switch self {
        case .off: "Off"
        case .fixed: "Fixed"
        case .headTracking: "Head Tracking"
        }
    }
}

/// Active Bluetooth audio codec and priority telemetry.
public struct CodecInfo: Codable, Hashable, Sendable {
    public let codecName: String
    public let sampleRateHz: Int?
    public let prioritizeQuality: Bool?

    public init(codecName: String, sampleRateHz: Int? = nil, prioritizeQuality: Bool? = nil) {
        self.codecName = codecName
        self.sampleRateHz = sampleRateHz
        self.prioritizeQuality = prioritizeQuality
    }
}

/// Hearing protection / volume limiter state.
public struct SafeListeningState: Codable, Hashable, Sendable {
    public let limitEnabled: Bool
    public let limitDb: Int?
    public let currentExposureDb: Int?

    public init(limitEnabled: Bool, limitDb: Int? = nil, currentExposureDb: Int? = nil) {
        self.limitEnabled = limitEnabled
        self.limitDb = limitDb
        self.currentExposureDb = currentExposureDb
    }
}
