import Foundation

/// Dynamic Sony MDR v2 Equalizer & ULT Power Sound protocol (`docs/re/sony.md` Direct Answers & Section C.1).
///
/// Band count, gain step range (`offset = (levelSteps - 1) / 2`), band labels (`5A 03`), and custom preset IDs
/// (`51 03`) are all taken directly from the headset rather than hard-coded.
public enum SonyEqualizer {
    public static let typePresetEq: UInt8 = 0x00
    public static let typePresetEqAndUlt: UInt8 = 0x03
    public static let typeUltButtonAssign: UInt8 = 0x40

    public struct Capability: Equatable, Sendable {
        public let inquiredType: UInt8
        public let bandCount: Int
        public let levelSteps: Int
        public let ultLevelCount: Int
        public let presets: [PresetEntry]

        public struct PresetEntry: Equatable, Sendable {
            public let byte: UInt8
            public let name: String

            public init(byte: UInt8, name: String) {
                self.byte = byte
                self.name = name
            }
        }

        public var offset: Int { max(0, (levelSteps - 1) / 2) }
        public var gainRange: IntegerRange { IntegerRange(minimum: -offset, maximum: offset) }

        /// Selects the custom preset ID advertised in the headset's own `51 03`/`51 00` preset list
        /// (preferring `0xA0` CUSTOM, then `0xA1..0xA5` USER_SETTING1..5). Never uses an unadvertised constant.
        public var customPresetByte: UInt8? {
            let candidates: [UInt8] = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5]
            return candidates.first { candidate in presets.contains { $0.byte == candidate } }
        }
    }

    public struct UltParamState: Equatable, Sendable {
        public let presetByte: UInt8
        public let ultMode: UltMode
        public let rawBands: [UInt8]

        public func gains(levelSteps: Int) -> [Int] {
            let offset = max(0, (levelSteps - 1) / 2)
            return rawBands.map { Int($0) - offset }
        }
    }

    public struct UltButtonCapability: Equatable, Sendable {
        public let minSelect: Int
        public let maxSelect: Int
    }

    // MARK: - Command Builders (Table 1)

    public static func getCapability(type: UInt8) -> SonyCommand<SonyTable1> {
        SonyCommand([0x50, type])
    }

    public static func getBandLabels(type: UInt8) -> SonyCommand<SonyTable1> {
        SonyCommand([0x5A, type])
    }

    public static func getParam(type: UInt8) -> SonyCommand<SonyTable1> {
        SonyCommand([0x56, type])
    }

    /// Preset or ULT change without changing custom bands (`Lj20/h;->s`): `58 03 <preset> <ult> 00`.
    public static func setUltPreset(presetByte: UInt8, mode: UltMode) -> SonyCommand<SonyTable1> {
        SonyCommand([0x58, typePresetEqAndUlt, presetByte, UInt8(mode.rawValue), 0x00])
    }

    /// Custom EQ bands + ULT mode (`Lj20/h;->z`): `58 03 <preset> <ult> <bandCount> <wireBands...>`.
    public static func setUltCustom(
        presetByte: UInt8,
        mode: UltMode,
        gains: [Int],
        bandCount: Int,
        levelSteps: Int
    ) -> SonyCommand<SonyTable1> {
        let encoded = encodeBands(gains: gains, bandCount: bandCount, levelSteps: levelSteps)
        return SonyCommand([0x58, typePresetEqAndUlt, presetByte, UInt8(mode.rawValue), UInt8(encoded.count)] + encoded)
    }

    /// Plain EQ preset selection (`58 00 <preset> 00`).
    public static func setPlainPreset(presetByte: UInt8) -> SonyCommand<SonyTable1> {
        SonyCommand([0x58, typePresetEq, presetByte, 0x00])
    }

    /// Plain EQ custom bands (`58 00 <preset> <bandCount> <wireBands...>`).
    public static func setPlainCustom(
        presetByte: UInt8,
        gains: [Int],
        bandCount: Int,
        levelSteps: Int
    ) -> SonyCommand<SonyTable1> {
        let encoded = encodeBands(gains: gains, bandCount: bandCount, levelSteps: levelSteps)
        return SonyCommand([0x58, typePresetEq, presetByte, UInt8(encoded.count)] + encoded)
    }

    /// ULT button cycle capability (`50 40`), gated on Table 1 FunctionType `0x58`.
    public static let getUltButtonCapability = SonyCommand<SonyTable1>([0x50, typeUltButtonAssign])
    public static let getUltButtonAssign = SonyCommand<SonyTable1>([0x56, typeUltButtonAssign])

    public static func setUltButtonAssign(_ slots: [SoundEffectSlot]) -> SonyCommand<SonyTable1> {
        let pairs = slots.compactMap { slot -> [UInt8]? in
            guard let byte = SonyV2.soundEffectTable.first(where: { $0.id == slot.id })?.byte else { return nil }
            return [byte, SonyBool.encode(slot.enabled)]
        }
        return SonyCommand([0x58, typeUltButtonAssign, UInt8(pairs.count)] + pairs.flatMap { $0 })
    }

    // MARK: - Parsers

    /// Parses `51 03 <bandCnt> <levelSteps> <ultCnt> <presetCnt> (<id> <len> <utf8>)...`
    /// and `51 00 <bandCnt> <levelSteps> <presetCnt> (<id> <len> <utf8>)...`.
    public static func parseCapability(_ p: [UInt8]) -> Capability? {
        guard p.count >= 5, p[0] == 0x51 else { return nil }
        let type = p[1]
        let bandCount = Int(p[2])
        let levelSteps = Int(p[3])
        guard bandCount > 0, levelSteps > 0 else { return nil }

        let ultCount: Int
        let presetCount: Int
        var i: Int

        if type == typePresetEqAndUlt {
            guard p.count >= 6 else { return nil }
            ultCount = Int(p[4])
            presetCount = Int(p[5])
            i = 6
        } else if type == typePresetEq {
            ultCount = 0
            presetCount = Int(p[4])
            i = 5
        } else {
            return nil
        }

        var presets: [Capability.PresetEntry] = []
        for _ in 0..<presetCount {
            guard i + 2 <= p.count else { return nil }
            let id = p[i]
            let len = Int(p[i + 1])
            guard i + 2 + len <= p.count else { return nil }
            let name = String(decoding: p[(i + 2)..<(i + 2 + len)], as: UTF8.self)
            presets.append(.init(byte: id, name: name))
            i += 2 + len
        }
        return Capability(
            inquiredType: type,
            bandCount: bandCount,
            levelSteps: levelSteps,
            ultLevelCount: ultCount,
            presets: presets
        )
    }

    /// Parses `5B <type> <cnt> (<infoType:u8> <val:u16 BE>)...` (Extended Info band labels).
    /// Real WH-ULT900N capture: `10 00 01` = Clear Bass, `01 <Hz>`, `02 <kHz>`.
    public static func parseBandLabels(_ p: [UInt8]) -> [String]? {
        guard p.count >= 3, p[0] == 0x5B else { return nil }
        let count = Int(p[2])
        guard count > 0, p.count >= 3 + count * 3 else { return nil }
        var labels: [String] = []
        for idx in 0..<count {
            let base = 3 + idx * 3
            let infoType = p[base]
            let val = (UInt16(p[base + 1]) << 8) | UInt16(p[base + 2])
            switch infoType {
            case 0x10 where val == 0x0001:
                labels.append("Clear Bass")
            case 0x01:
                labels.append(formatHz(Int(val)))
            case 0x02:
                labels.append("\(val) kHz")
            default:
                labels.append("Band \(idx + 1)")
            }
        }
        return labels
    }

    /// Parses `57 03` or `59 03` (`<preset> <ultMode> <cnt> <rawBands...>`).
    public static func parseUltParam(_ p: [UInt8]) -> UltParamState? {
        guard p.count >= 5, (p[0] == 0x57 || p[0] == 0x59), p[1] == typePresetEqAndUlt,
              let mode = UltMode(rawValue: Int(p[3])) else { return nil }
        let count = Int(p[4])
        guard p.count >= 5 + count else { return nil }
        return UltParamState(presetByte: p[2], ultMode: mode, rawBands: Array(p[5..<(5 + count)]))
    }

    /// Parses `57 00` or `59 00` plain EQ state using dynamic `levelSteps`.
    public static func parsePlainParam(_ p: [UInt8], levelSteps: Int = 21) -> EqualizerState? {
        guard p.count >= 4, (p[0] == 0x57 || p[0] == 0x59), p[1] == typePresetEq else { return nil }
        let offset = max(0, (levelSteps - 1) / 2)
        let presetID = presetIdentifier(for: p[2])
        let count = Int(p[3])
        // Handle WH-ULT900N quirk where 56 00 answers in ULT layout `<preset> <ult> <count> <bands>`.
        if p.count >= 5, p.count == 5 + Int(p[4]), p.count != 4 + count {
            let ultCount = Int(p[4])
            let bands = p[5..<(5 + ultCount)].map { Int($0) - offset }
            return EqualizerState(preset: presetID, bands: bands)
        }
        guard count > 0, p.count >= 4 + count else { return nil }
        return EqualizerState(preset: presetID, bands: p[4..<(4 + count)].map { Int($0) - offset })
    }

    /// Parses `51 40 <minSelect> <maxSelect>`.
    public static func parseUltButtonCapability(_ p: [UInt8]) -> UltButtonCapability? {
        guard p.count >= 4, p[0] == 0x51, p[1] == typeUltButtonAssign else { return nil }
        return UltButtonCapability(minSelect: Int(p[2]), maxSelect: Int(p[3]))
    }

    /// Parses `57 40` or `59 40` ULT button cycle slots using `SonyBool`.
    public static func parseUltButtonAssign(_ p: [UInt8]) -> [SoundEffectSlot]? {
        guard p.count >= 3, (p[0] == 0x57 || p[0] == 0x59), p[1] == typeUltButtonAssign else { return nil }
        let count = Int(p[2])
        guard p.count >= 3 + count * 2 else { return nil }
        return (0..<count).compactMap { i in
            let fx = p[3 + i * 2]
            guard let enabled = SonyBool.decode(p[4 + i * 2]),
                  let known = SonyV2.soundEffectTable.first(where: { $0.byte == fx }) else { return nil }
            return SoundEffectSlot(id: known.id, title: known.title, enabled: enabled)
        }
    }

    // MARK: - Helpers

    public static func encodeBands(gains: [Int], bandCount: Int, levelSteps: Int) -> [UInt8] {
        let offset = max(0, (levelSteps - 1) / 2)
        let maxWire = max(0, levelSteps - 1)
        return (0..<bandCount).map { i in
            let gain = i < gains.count ? gains[i] : 0
            let clamped = min(max(gain, -offset), offset)
            return UInt8(min(max(clamped + offset, 0), maxWire))
        }
    }

    public static func presetIdentifier(for byte: UInt8) -> String {
        SonyV2.eqPresetTable.first { $0.byte == byte }?.id ?? String(format: "0x%02x", byte)
    }

    public static func presetTitle(for entry: Capability.PresetEntry) -> String {
        if let known = SonyV2.eqPresetTable.first(where: { $0.byte == entry.byte }) {
            return known.title
        }
        return entry.name.isEmpty ? String(format: "Preset 0x%02X", entry.byte) : entry.name
    }

    public static func equalizerState(from ult: UltParamState, levelSteps: Int) -> EqualizerState {
        EqualizerState(preset: presetIdentifier(for: ult.presetByte), bands: ult.gains(levelSteps: levelSteps))
    }

    private static func formatHz(_ hz: Int) -> String {
        if hz >= 1000 {
            if hz % 1000 == 0 { return "\(hz / 1000) kHz" }
            let khz = Double(hz) / 1000.0
            return String(format: "%.1f kHz", khz)
        }
        return "\(hz) Hz"
    }
}
