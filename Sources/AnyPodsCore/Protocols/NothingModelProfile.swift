import Foundation

/// Model-specific NT Link connection facts. A channel is selected from SDP when possible;
/// the values below are fallbacks for the models with published hardware evidence.
public struct NothingModelProfile: Equatable, Sendable {
    public let normalizedModelName: String
    public let rfcommChannelCandidates: [UInt8]
    public let supportsLowLatency: Bool
    public let supportsContinuousAmbientLevel: Bool

    public init(normalizedModelName: String, rfcommChannelCandidates: [UInt8],
                supportsLowLatency: Bool, supportsContinuousAmbientLevel: Bool) {
        self.normalizedModelName = normalizedModelName
        self.rfcommChannelCandidates = rfcommChannelCandidates
        self.supportsLowLatency = supportsLowLatency
        self.supportsContinuousAmbientLevel = supportsContinuousAmbientLevel
    }

    public static func resolve(reportedName: String) -> NothingModelProfile {
        let name = reportedName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "nothing ", with: "")

        if name == "cmf headphone pro" {
            return .init(normalizedModelName: "CMF Headphone Pro",
                         rfcommChannelCandidates: [28],
                         supportsLowLatency: true,
                         supportsContinuousAmbientLevel: false)
        }
        if name == "cmf buds 2" {
            return .init(normalizedModelName: "CMF Buds 2",
                         rfcommChannelCandidates: [16],
                         supportsLowLatency: true,
                         supportsContinuousAmbientLevel: false)
        }
        if ["ear (a)", "ear (2)", "ear", "ear (stick)", "headphone (1)"].contains(name) {
            return .init(normalizedModelName: reportedName,
                         rfcommChannelCandidates: [15],
                         supportsLowLatency: true,
                         supportsContinuousAmbientLevel: false)
        }

        // Unknown models must be probed, not assigned a channel based on brand alone.
        return .init(normalizedModelName: reportedName,
                     rfcommChannelCandidates: [15, 28],
                     supportsLowLatency: false,
                     supportsContinuousAmbientLevel: false)
    }
}
