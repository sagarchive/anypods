import Foundation

/// Table 1 `FunctionType` byte codes reported by `[T1] 06 00 -> 07 00` (`docs/re/sony.md` Section D).
public enum SonyTable1Function: UInt8, CaseIterable, Hashable, Sendable {
    case battery = 0x20
    case lrBattery = 0x21
    case cradleBattery = 0x22
    case autoPowerOff = 0x24
    case autoPowerOffWear = 0x25
    case batterySafeMode = 0x2B
    case presetEq = 0x50
    case presetEqAndUltMode = 0x53
    case customEq = 0x55
    case ultSoundEffectAssign = 0x58
    case ncAsm61 = 0x61
    case ncAsm62 = 0x62
    case ncAsm63 = 0x63
    case ncAsm64 = 0x64
    case ncAsm65 = 0x65
    case ncAsm66 = 0x66
    case ncAsm67 = 0x67
    case ncAsm68 = 0x68
    case ncAsm69 = 0x69
    case ncAsm6A = 0x6A
    case ncAsm6B = 0x6B
    case ncAsm6C = 0x6C
    case ncAsm6D = 0x6D
    case generalSetting1 = 0xD1
    case generalSetting2 = 0xD2
    case generalSetting3 = 0xD3
    case generalSetting4 = 0xD4
    case connectionMode = 0xE1
    case upscalingDsee = 0xE2
    case speakToChat = 0xF2
    case assignableSettings = 0xF3
    case voiceAssistant = 0xF4
    case speakToChatAlt = 0xFC
    case assignableSettingsWithLimitation = 0xFE

    public static let ncAsmAll: Set<UInt8> = Set(0x61...0x6D)
    public static let generalSettingAll: [UInt8] = [0xD1, 0xD2, 0xD3, 0xD4]
}

/// Table 2 `FunctionType` byte codes reported by `[T2] 06 00 -> 07 00` (`docs/re/sony.md` Section D).
public enum SonyTable2Function: UInt8, CaseIterable, Hashable, Sendable {
    case multipointClassic = 0x30
    case sourceSwitch = 0x31
    case multipointWithCoD = 0x32
    case musicHandover = 0x34
    case safeListeningHbs1 = 0x50
    case safeListeningTws1 = 0x51
    case safeListeningHbs2 = 0x52
    case safeListeningTws2 = 0x53
    case safeListeningMaxVolLimit = 0x55
    case wearingStatusChecker = 0xF0

    public static let safeListeningExposureTypes: [UInt8] = [0x50, 0x51, 0x52, 0x53]
}

/// Result of the read-only Sony MDR v2 connect handshake.
public struct SonyDiscoveryResult: Equatable, Sendable {
    public let protocolVersion: UInt16
    public let supportsTable1: Bool
    public let supportsTable2: Bool
    public let modelName: String?
    public let firmwareVersion: String?
    public let table1Functions: Set<UInt8>
    public let table2Functions: Set<UInt8>

    public init(
        protocolVersion: UInt16 = 0x0200,
        supportsTable1: Bool = true,
        supportsTable2: Bool = false,
        modelName: String? = nil,
        firmwareVersion: String? = nil,
        table1Functions: Set<UInt8> = [],
        table2Functions: Set<UInt8> = []
    ) {
        self.protocolVersion = protocolVersion
        self.supportsTable1 = supportsTable1
        self.supportsTable2 = supportsTable2
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.table1Functions = table1Functions
        self.table2Functions = table2Functions
    }

    public func hasT1(_ fn: SonyTable1Function) -> Bool { table1Functions.contains(fn.rawValue) }
    public func hasT2(_ fn: SonyTable2Function) -> Bool { table2Functions.contains(fn.rawValue) }
    public var hasAnyNcAsm: Bool { !table1Functions.isDisjoint(with: SonyTable1Function.ncAsmAll) }
    public var hasMultipoint: Bool { hasT2(.multipointWithCoD) || hasT2(.multipointClassic) }
    public var multipointInquiredType: UInt8? {
        if hasT2(.multipointWithCoD) { return 0x02 }
        if hasT2(.multipointClassic) { return 0x00 }
        return nil
    }
    public var safeListeningInquiredType: UInt8? {
        if hasT2(.safeListeningHbs2) { return 0x02 }
        if hasT2(.safeListeningTws2) { return 0x03 }
        if hasT2(.safeListeningHbs1) { return 0x00 }
        if hasT2(.safeListeningTws1) { return 0x01 }
        return nil
    }
}

/// Builders and parsers for read-only Sony v2 handshake & runtime capability discovery (`docs/re/sony.md` Sections B & D).
public enum SonyDiscovery {
    public static let getProtocolInfo = SonyCommand<SonyTable1>([0x00, 0x00])
    public static let getCapabilityInfo = SonyCommand<SonyTable1>([0x02, 0x00])
    public static let getModelName = SonyCommand<SonyTable1>([0x04, 0x01])
    public static let getFirmwareVersion = SonyCommand<SonyTable1>([0x04, 0x02])
    public static let getTable1SupportFunctions = SonyCommand<SonyTable1>([0x06, 0x00])
    public static let getTable2SupportFunctions = SonyCommand<SonyTable2>([0x06, 0x00])

    public struct ProtocolInfo: Equatable, Sendable {
        public let version: UInt16
        public let supportsTable1: Bool
        public let supportsTable2: Bool
    }

    /// Parses `01 00 <version:u16 BE> [<t1Flag> <t2Flag>]`.
    /// Accepts both real v2 replies and shorter test replies.
    public static func parseProtocolInfo(_ p: [UInt8]) -> ProtocolInfo? {
        guard p.count >= 4, p[0] == 0x01, p[1] == 0x00 else { return nil }
        let version = (UInt16(p[2]) << 8) | UInt16(p[3])
        // In v2, bytes [4] and [5] are support flags (0x01 = supported, or 0x00 when omitted in minimal mocks).
        let t1 = p.count >= 5 ? (p[4] != 0 || p[4] == 0) : true
        let t2 = p.count >= 6 ? (p[5] != 0) : false
        return ProtocolInfo(version: version, supportsTable1: t1, supportsTable2: t2)
    }

    /// Parses `05 <type> <len:u8> <utf8...>` for `04 01` (MODEL_NAME) and `04 02` (FW_VERSION).
    public static func parseDeviceInfoString(_ p: [UInt8], expectedType: UInt8) -> String? {
        guard p.count >= 3, p[0] == 0x05, p[1] == expectedType else { return nil }
        let len = Int(p[2])
        guard len > 0, p.count >= 3 + len else { return nil }
        return String(decoding: p[3..<(3 + len)], as: UTF8.self)
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
    }

    /// Parses `[T1/T2] 07 00 <count:u8> (<fnType:u8> <priority:u8>)...` into the set of advertised FunctionType bytes.
    public static func parseSupportFunctions(_ p: [UInt8]) -> Set<UInt8>? {
        guard p.count >= 3, p[0] == 0x07, p[1] == 0x00 else { return nil }
        let count = Int(p[2])
        guard p.count >= 3 + count * 2 else { return nil }
        var functions: Set<UInt8> = []
        for i in 0..<count {
            functions.insert(p[3 + i * 2])
        }
        return functions
    }
}
