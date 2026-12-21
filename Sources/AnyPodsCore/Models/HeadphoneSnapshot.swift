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

    /// Keeps every part of this reading and fills each missing part from `previous`, so a partial update never
    /// erases a part the earbuds reported before. Callers must only pass a `previous` from the same source.
    public func merged(over previous: BatterySnapshot?) -> BatterySnapshot {
        guard let previous else { return self }
        return BatterySnapshot(
            left: left ?? previous.left,
            right: right ?? previous.right,
            caseLevel: caseLevel ?? previous.caseLevel,
            device: device ?? previous.device,
            isCharging: isCharging ?? previous.isCharging,
            isLeftCharging: isLeftCharging ?? previous.isLeftCharging,
            isRightCharging: isRightCharging ?? previous.isRightCharging,
            isCaseCharging: isCaseCharging ?? previous.isCaseCharging
        )
    }

    /// macOS reports a case it cannot see as 0; that is unknown, not 0%.
    public func treatingZeroCaseAsUnknown() -> BatterySnapshot {
        guard caseLevel == 0 else { return self }
        return BatterySnapshot(
            left: left, right: right, device: device, isCharging: isCharging,
            isLeftCharging: isLeftCharging, isRightCharging: isRightCharging, isCaseCharging: isCaseCharging
        )
    }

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
    public let noiseState: NoiseControlState?
    public let ambientLevel: Int?
    public let voiceFocus: Bool?
    public let lowLatency: Bool?
    public let equalizer: EqualizerState?
    public let ultMode: UltMode?
    public let ultButton: [SoundEffectSlot]?
    public let buttonBindings: [ButtonBinding]?
    /// Active key -> preset ID map for preset-per-key headsets (e.g., Sony `F7/F9 03`).
    public let buttonPresets: [String: String]?
    public let multipoint: MultipointState?
    public let wearStatus: WearStatus?
    public let autoPause: Bool?
    public let touchLocked: Bool?
    public let touchSensitivity: Int?
    public let autoPowerOffMinutes: Int?
    public let voicePromptLanguage: String?
    public let speakToChat: Bool?
    public let safeListening: SafeListeningState?
    public let codecInfo: CodecInfo?
    public let upscalingEnabled: Bool?
    public let sidetoneLevel: Int?
    public let spatialAudio: SpatialAudioMode?
    public let bassBoostLevel: Int?
    public let deviceName: String?
    public let firmwareVersion: String?
    public let updatedAt: Date

    public init(
        identity: DeviceIdentity,
        connected: Bool,
        battery: BatterySnapshot? = nil,
        noiseMode: NoiseControlMode? = nil,
        noiseState: NoiseControlState? = nil,
        ambientLevel: Int? = nil,
        voiceFocus: Bool? = nil,
        lowLatency: Bool? = nil,
        equalizer: EqualizerState? = nil,
        ultMode: UltMode? = nil,
        ultButton: [SoundEffectSlot]? = nil,
        buttonBindings: [ButtonBinding]? = nil,
        buttonPresets: [String: String]? = nil,
        multipoint: MultipointState? = nil,
        wearStatus: WearStatus? = nil,
        autoPause: Bool? = nil,
        touchLocked: Bool? = nil,
        touchSensitivity: Int? = nil,
        autoPowerOffMinutes: Int? = nil,
        voicePromptLanguage: String? = nil,
        speakToChat: Bool? = nil,
        safeListening: SafeListeningState? = nil,
        codecInfo: CodecInfo? = nil,
        upscalingEnabled: Bool? = nil,
        sidetoneLevel: Int? = nil,
        spatialAudio: SpatialAudioMode? = nil,
        bassBoostLevel: Int? = nil,
        deviceName: String? = nil,
        firmwareVersion: String? = nil,
        updatedAt: Date = .now
    ) {
        self.identity = identity
        self.connected = connected
        self.battery = battery
        self.noiseMode = noiseMode ?? noiseState?.primaryMode
        self.noiseState = noiseState ?? noiseMode.map {
            NoiseControlState(mode: $0, ambientLevel: ambientLevel, voiceFocus: voiceFocus)
        }
        self.ambientLevel = ambientLevel
        self.voiceFocus = voiceFocus
        self.lowLatency = lowLatency
        self.equalizer = equalizer
        self.ultMode = ultMode
        self.ultButton = ultButton
        self.buttonBindings = buttonBindings
        self.buttonPresets = buttonPresets
        self.multipoint = multipoint
        self.wearStatus = wearStatus
        self.autoPause = autoPause
        self.touchLocked = touchLocked
        self.touchSensitivity = touchSensitivity
        self.autoPowerOffMinutes = autoPowerOffMinutes
        self.voicePromptLanguage = voicePromptLanguage
        self.speakToChat = speakToChat
        self.safeListening = safeListening
        self.codecInfo = codecInfo
        self.upscalingEnabled = upscalingEnabled
        self.sidetoneLevel = sidetoneLevel
        self.spatialAudio = spatialAudio
        self.bassBoostLevel = bassBoostLevel
        self.deviceName = deviceName
        self.firmwareVersion = firmwareVersion
        self.updatedAt = updatedAt
    }
}
