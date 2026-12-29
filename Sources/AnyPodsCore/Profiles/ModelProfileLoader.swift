import Foundation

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

    /// Looks up the declared wire protocol (`"3"` or `"4"`) for a JBL model by name,
    /// from the bundled `jbl.json`. Returns `"4"` (default) when the model is not listed
    /// or has no `wireProtocol` field. Source: jbl.json; unverified on our side.
    public static func protocolForJBLModel(named modelName: String) -> String {
        guard let bundle = try? loadBundled(named: "jbl") else { return "4" }
        return bundle.models.first { $0.name.caseInsensitiveCompare(modelName) == .orderedSame }?.effectiveProtocol ?? "4"
    }
}