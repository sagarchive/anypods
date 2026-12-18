import Foundation

public struct BatterySnapshot: Codable, Hashable, Sendable {
    public let left: Int?
    public let right: Int?
    public let caseLevel: Int?
    public let device: Int?
    public let isCharging: Bool?
    public let isLeftCharging: Bool?
    public let isRightCharging: Bool?
    public let isCaseCharging: Bool?

    public init(left: Int? = nil, right: Int? = nil, caseLevel: Int? = nil,
                device: Int? = nil, isCharging: Bool? = nil,
                isLeftCharging: Bool? = nil, isRightCharging: Bool? = nil, isCaseCharging: Bool? = nil) {
        self.left = Self.clamp(left)
        self.right = Self.clamp(right)
        self.caseLevel = Self.clamp(caseLevel)
        self.device = Self.clamp(device)
        self.isCharging = isCharging
        self.isLeftCharging = isLeftCharging
        self.isRightCharging = isRightCharging
        self.isCaseCharging = isCaseCharging
    }

    public var hasPerEarbudLevels: Bool { left != nil || right != nil }

    public var primaryLevel: Int? {
        if let device { return device }
        let buds = [left, right].compactMap { $0 }
        if !buds.isEmpty { return buds.min() }
        return caseLevel
    }

    public var anyCharging: Bool {
        (isCharging ?? false) || (isLeftCharging ?? false) || (isRightCharging ?? false) || (isCaseCharging ?? false)
    }

    public var isEmpty: Bool {
        device == nil && left == nil && right == nil && caseLevel == nil
    }

    private static func clamp(_ value: Int?) -> Int? {
        guard let value else { return nil }
        return min(100, max(0, value))
    }
}

public struct HeadphoneSnapshot: Codable, Hashable, Sendable {
    public let identity: DeviceIdentity
    public let connected: Bool
    public let battery: BatterySnapshot?
    public let noiseMode: NoiseControlMode?
    public let ambientLevel: Int?
    public let voiceFocus: Bool?
    public let lowLatency: Bool?
    public let equalizer: EqualizerState?
    public let ultMode: UltMode?
    public let ultButton: [SoundEffectSlot]?
    public let firmwareVersion: String?
    public let updatedAt: Date

    public init(identity: DeviceIdentity, connected: Bool, battery: BatterySnapshot? = nil,
                noiseMode: NoiseControlMode? = nil, ambientLevel: Int? = nil,
                voiceFocus: Bool? = nil, lowLatency: Bool? = nil, equalizer: EqualizerState? = nil,
                ultMode: UltMode? = nil, ultButton: [SoundEffectSlot]? = nil,
                firmwareVersion: String? = nil, updatedAt: Date = .now) {
        self.equalizer = equalizer
        self.ultMode = ultMode
        self.ultButton = ultButton
        self.identity = identity
        self.connected = connected
        self.battery = battery
        self.noiseMode = noiseMode
        self.ambientLevel = ambientLevel
        self.voiceFocus = voiceFocus
        self.lowLatency = lowLatency
        self.firmwareVersion = firmwareVersion
        self.updatedAt = updatedAt
    }
}
