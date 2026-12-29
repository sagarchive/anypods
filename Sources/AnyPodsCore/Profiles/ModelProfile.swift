import Foundation

/// Transport declaration inside a declarative brand profile JSON.
public struct ProfileTransport: Codable, Hashable, Sendable {
    public let kind: String
    public let serviceUUID: String
    public let writeCharacteristicUUID: String?
    public let notifyCharacteristicUUID: String?
    public let priority: Int

    public init(
        kind: String,
        serviceUUID: String,
        writeCharacteristicUUID: String? = nil,
        notifyCharacteristicUUID: String? = nil,
        priority: Int = 1
    ) {
        self.kind = kind
        self.serviceUUID = serviceUUID
        self.writeCharacteristicUUID = writeCharacteristicUUID
        self.notifyCharacteristicUUID = notifyCharacteristicUUID
        self.priority = priority
    }
}

/// Static equalizer parameters for a model when the wire protocol does not advertise them dynamically.
public struct ProfileEQConfig: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case graphic
        case parametric
        case presetOnly
    }

    public let kind: Kind
    public let bandLabels: [String]
    public let gainMin: Double
    public let gainMax: Double
    public let step: Double
    public let parametricBandCount: Int?

    public init(
        kind: Kind,
        bandLabels: [String] = [],
        gainMin: Double = -6,
        gainMax: Double = 6,
        step: Double = 1,
        parametricBandCount: Int? = nil
    ) {
        self.kind = kind
        self.bandLabels = bandLabels
        self.gainMin = gainMin
        self.gainMax = gainMax
        self.step = step
        self.parametricBandCount = parametricBandCount
    }
}

/// Static gesture constraint rule for models whose allowed actions are defined in app metadata rather than on-device.
public struct ProfileGestureRule: Codable, Hashable, Sendable {
    public let side: ControlSide
    public let input: ControlInput
    public let gesture: ControlGesture
    public let defaultActionID: String?
    public let allowedActionIDs: [String]

    public init(
        side: ControlSide,
        input: ControlInput,
        gesture: ControlGesture,
        defaultActionID: String? = nil,
        allowedActionIDs: [String]
    ) {
        self.side = side
        self.input = input
        self.gesture = gesture
        self.defaultActionID = defaultActionID
        self.allowedActionIDs = allowedActionIDs
    }
}

/// Declarative per-model facts loaded from `AnyPodsCore/Resources/*.json`.
/// Code owns the wire protocol; JSON owns per-model names, IDs, band frequencies, limits, and gesture constraints.
public struct ModelProfile: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let formFactor: DeviceFormFactor
    public let productIDs: [String]
    public let fastPairIDs: [String]
    public let rfcommChannelHint: Int?
    public let equalizer: ProfileEQConfig?
    public let gestures: [ProfileGestureRule]
    public let notes: String?
    /// Wire protocol version used by this model: `"3"` for Protocol 3 (`0xAA`), `"4"` for Protocol 4 (`0xDD00`).
    /// Defaults to `"4"` when absent. Source: jbl-control / FajkPes/JBL-Headphones-App facts; unverified on our side.
    public let wireProtocol: String?

    enum CodingKeys: String, CodingKey {
        case id, name, formFactor, productIDs, fastPairIDs, rfcommChannelHint, equalizer, gestures, notes
        case wireProtocol = "protocol"
    }

    /// Effective wire protocol: `"3"` for Protocol 3, `"4"` for Protocol 4 (default).
    public var effectiveProtocol: String { wireProtocol ?? "4" }

    public init(
        id: String,
        name: String,
        formFactor: DeviceFormFactor,
        productIDs: [String] = [],
        fastPairIDs: [String] = [],
        rfcommChannelHint: Int? = nil,
        equalizer: ProfileEQConfig? = nil,
        gestures: [ProfileGestureRule] = [],
        notes: String? = nil,
        wireProtocol: String? = nil
    ) {
        self.id = id
        self.name = name
        self.formFactor = formFactor
        self.productIDs = productIDs
        self.fastPairIDs = fastPairIDs
        self.rfcommChannelHint = rfcommChannelHint
        self.equalizer = equalizer
        self.gestures = gestures
        self.notes = notes
        self.wireProtocol = wireProtocol
    }
}

/// Top-level per-brand JSON bundle with provenance tracking (`source` points to `docs/re/<brand>.md`).
public struct BrandProfileBundle: Codable, Hashable, Sendable {
    public let brand: HeadphoneBrand
    public let source: String
    public let protocolName: String
    public let runtimeDiscovery: Bool
    public let transports: [ProfileTransport]
    public let models: [ModelProfile]

    public init(
        brand: HeadphoneBrand,
        source: String,
        protocolName: String,
        runtimeDiscovery: Bool,
        transports: [ProfileTransport],
        models: [ModelProfile]
    ) {
        self.brand = brand
        self.source = source
        self.protocolName = protocolName
        self.runtimeDiscovery = runtimeDiscovery
        self.transports = transports
        self.models = models
    }
}

public enum ModelProfileError: Error, LocalizedError, Equatable, Sendable {
    case resourceMissing(String)
    case invalidSource(String)
    case duplicateModelID(String)
    case invalidModelField(modelID: String, reason: String)
    case invalidEqualizer(modelID: String, reason: String)
    case invalidGestureRule(modelID: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .resourceMissing(let name): "Bundled profile resource missing: \(name)"
        case .invalidSource(let brand): "Profile bundle for \(brand) is missing a valid RE source reference."
        case .duplicateModelID(let id): "Duplicate model ID in profile bundle: \(id)"
        case .invalidModelField(let id, let reason): "Invalid model '\(id)': \(reason)"
        case .invalidEqualizer(let id, let reason): "Invalid equalizer config on '\(id)': \(reason)"
        case .invalidGestureRule(let id, let reason): "Invalid gesture rule on '\(id)': \(reason)"
        }
    }
}
