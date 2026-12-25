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

    public init(
        id: String,
        name: String,
        formFactor: DeviceFormFactor,
        productIDs: [String] = [],
        fastPairIDs: [String] = [],
        rfcommChannelHint: Int? = nil,
        equalizer: ProfileEQConfig? = nil,
        gestures: [ProfileGestureRule] = [],
        notes: String? = nil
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

/// Loads and validates declarative model profile JSON bundles packaged with `AnyPodsCore`.
public enum ModelProfileLoader {

    public static let bundledBrandFiles = [
        "sony", "nothing", "realme", "bose", "sennheiser", "jbl", "samsung"
    ]

    public static func loadBundled(named name: String) throws -> BrandProfileBundle {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json") else {
            throw ModelProfileError.resourceMissing("\(name).json")
        }
        let data = try Data(contentsOf: url)
        return try decodeAndValidate(data)
    }

    public static func loadAllBundled() throws -> [BrandProfileBundle] {
        try bundledBrandFiles.map { try loadBundled(named: $0) }
    }

    /// The model behind a 3-byte Google Fast Pair model ID, if a bundled profile lists it. Lets a pairing card carry the
    /// right name from the first packet, before the headset has been found over classic Bluetooth.
    public static func modelName(fastPairID: UInt32) -> String? {
        namesByFastPairID[String(format: "%06X", fastPairID)]
    }

    private static let namesByFastPairID: [String: String] = {
        let models = bundledBrandFiles.compactMap { try? loadBundled(named: $0) }.flatMap(\.models)
        return Dictionary(models.flatMap { model in model.fastPairIDs.map { ($0.uppercased(), model.name) } },
                          uniquingKeysWith: { first, _ in first })
    }()

    /// Whether a name read over classic Bluetooth belongs to the model on the pairing card. Ignores case, spaces and
    /// punctuation, and a brand prefix on either side ("Buds Air 5 Pro" is "realme Buds Air 5 Pro").
    public static func isSameModel(_ a: String?, _ b: String?) -> Bool {
        func plain(_ s: String?) -> String { (s ?? "").lowercased().filter { $0.isLetter || $0.isNumber } }
        let a = plain(a), b = plain(b)
        guard a.count >= 4, b.count >= 4 else { return a == b && !a.isEmpty }
        return a.hasSuffix(b) || b.hasSuffix(a)
    }

    public static func decodeAndValidate(_ data: Data) throws -> BrandProfileBundle {
        let bundle = try JSONDecoder().decode(BrandProfileBundle.self, from: data)
        try validate(bundle)
        return bundle
    }

    public static func validate(_ bundle: BrandProfileBundle) throws {
        guard !bundle.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelProfileError.invalidSource(bundle.brand.rawValue)
        }

        var seenIDs: Set<String> = []
        for model in bundle.models {
            guard !model.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ModelProfileError.invalidModelField(modelID: model.id, reason: "empty id")
            }
            guard !model.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ModelProfileError.invalidModelField(modelID: model.id, reason: "empty name")
            }
            guard seenIDs.insert(model.id).inserted else {
                throw ModelProfileError.duplicateModelID(model.id)
            }
            if let ch = model.rfcommChannelHint, !(1...30).contains(ch) {
                throw ModelProfileError.invalidModelField(modelID: model.id, reason: "RFCOMM channel out of 1..30")
            }
            if let eq = model.equalizer {
                guard eq.gainMin <= eq.gainMax else {
                    throw ModelProfileError.invalidEqualizer(modelID: model.id, reason: "gainMin > gainMax")
                }
                guard eq.step > 0 else {
                    throw ModelProfileError.invalidEqualizer(modelID: model.id, reason: "step must be > 0")
                }
                if eq.kind == .graphic && eq.bandLabels.isEmpty {
                    throw ModelProfileError.invalidEqualizer(modelID: model.id, reason: "graphic EQ requires bandLabels")
                }
                if eq.kind == .parametric && (eq.parametricBandCount ?? 0) <= 0 {
                    throw ModelProfileError.invalidEqualizer(modelID: model.id, reason: "parametric EQ requires parametricBandCount > 0")
                }
            }
            for rule in model.gestures {
                guard !rule.allowedActionIDs.isEmpty else {
                    throw ModelProfileError.invalidGestureRule(modelID: model.id, reason: "allowedActionIDs must not be empty")
                }
                if let def = rule.defaultActionID, !rule.allowedActionIDs.contains(def) {
                    throw ModelProfileError.invalidGestureRule(modelID: model.id, reason: "defaultActionID '\(def)' not in allowedActionIDs")
                }
            }
        }
    }
}
