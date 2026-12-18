import Foundation

/// Sony MDR v2 command payloads and reply parsers (command table 1).
/// Layouts follow Gadgetbridge / SonyHeadphonesClient / SonyBridge, hardware-verified there on WF-1000XM5 and
/// WH-CH720N. The WH-ULT900N is reported as a v2 device but this exact layout is not yet verified on it.
public enum SonyV2 {
    public static let initRequest: [UInt8] = [0x00, 0x00]
    public static let initReply: UInt8 = 0x01

    public static let batteryGet: [UInt8] = [0x22, 0x00]   // reply: 23 00 <level> <charging>
    public static let batteryReply: UInt8 = 0x23

    public static let noiseGet: [UInt8] = [0x66, 0x17]     // reply: 67 17 01 <on> <ambient> <voice> <level>
    public static let noiseReply: UInt8 = 0x67
    public static let noiseType: UInt8 = 0x17

    public static let maxAmbientLevel = 20

    // MARK: Equalizer (EQEBB, inquired type 0 = preset EQ)
    // Preset ids and 0xA0 = custom come from Sony's own app (EqPresetId enum). Layout: GET 56 00 -> RET 57 00 <preset>
    // <band count> <bass+10> <b1+10> ... ; SET 58 00 <preset> 00, or 58 00 A0 06 <bass+10> <b1..b5 +10>.
    // Which presets a given model accepts is not reported here; the headset confirms or rejects each write.
    public static let eqGet: [UInt8] = [0x56, 0x00]
    public static let eqReply: UInt8 = 0x57
    public static let eqCustomByte: UInt8 = 0xA0
    public static let eqBandCount = 6
    public static let eqRange = -10...10
    public static let eqBandLabels = ["Bass", "400 Hz", "1 kHz", "2.5 kHz", "6.3 kHz", "16 kHz"]

    /// The headset lists 12 presets (Off, 8 named, and three custom slots A0-A2). The app shows nine, which reads as a 3x3
    /// grid: it keeps one custom curve and leaves out "Relaxed", the near-twin of "Mellow".
    public static let eqHiddenPresetIds: Set<String> = ["relaxed", "0xa1", "0xa2"]

    public static let eqPresetTable: [(id: String, title: String, byte: UInt8)] = [
        ("off", "Off", 0x00), ("bright", "Bright", 0x10), ("excited", "Excited", 0x11), ("mellow", "Mellow", 0x12),
        ("relaxed", "Relaxed", 0x13), ("vocal", "Vocal", 0x14), ("treble", "Treble Boost", 0x15),
        ("bass", "Bass Boost", 0x16), ("speech", "Speech", 0x17), ("custom", "Custom", 0xA0),
    ]

    // MARK: ULT mode and ULT button (decoded from Sony's own app)
    // Extended info, inquired type 3 = "preset EQ and ULT mode":
    //   GET 5A 03  ->  RET 5B 03 <preset> <ult 0 off | 1 ULT1 | 2 ULT2> <band count> <band bytes...>
    //   SET 58 03 <preset> <ult> <band count> <band bytes...>   (bands are raw steps 0...255; echo back what was read)
    // ULT button cycle, inquired type 0x40:
    //   GET 56 40  ->  RET 57 40 <count> (<sound effect> <status 0 on | 1 off>)...
    //   SET 58 40 <count> (<sound effect> <status>)...
    public static let ultGet: [UInt8] = [0x56, 0x03]
    public static let ultReply: UInt8 = 0x57
    /// Unsolicited "a parameter changed" (button press on the headset): same body as the 0x57 reply to `56 <type>`.
    public static let parameterNotify: UInt8 = 0x59
    /// The app knows this type under two codes (12 and 64); which one a model answers is found by asking.
    public static let ultAssignTypes: [UInt8] = [0x40, 0x0C]
    public static func ultAssignGet(type: UInt8) -> [UInt8] { [0x56, type] }

    public static let soundEffectTable: [(id: String, title: String, byte: UInt8)] = [
        ("off", "Off", 0), ("ult", "ULT", 1), ("ult1", "ULT 1", 2), ("ult2", "ULT 2", 3),
        ("custom", "Custom", 4), ("flat", "Flat", 5), ("live", "Live", 6),
    ]

    public struct UltState: Equatable, Sendable {
        public let presetByte: UInt8
        public let mode: UltMode
        public let bands: [UInt8]   // raw, as the headset reported them
    }

    public static func parseUlt(_ payload: [UInt8]) -> UltState? {
        guard payload.count >= 5, payload[0] == ultReply, payload[1] == 0x03,
              let mode = UltMode(rawValue: Int(payload[3])) else { return nil }
        let count = Int(payload[4])
        guard payload.count >= 5 + count else { return nil }
        return UltState(presetByte: payload[2], mode: mode, bands: Array(payload[5..<(5 + count)]))
    }

    public static func ultSet(preset: UInt8, mode: UltMode, bands: [UInt8]) -> [UInt8] {
        [0x58, 0x03, preset, UInt8(mode.rawValue), UInt8(bands.count)] + bands
    }

    public static func parseUltAssign(_ payload: [UInt8]) -> [SoundEffectSlot]? {
        guard payload.count >= 3, payload[0] == eqReply, ultAssignTypes.contains(payload[1]) else { return nil }
        let count = Int(payload[2])
        guard payload.count >= 3 + count * 2 else { return nil }
        return (0..<count).compactMap { i in
            let effect = payload[3 + i * 2], status = payload[4 + i * 2]
            guard status <= 1, let known = soundEffectTable.first(where: { $0.byte == effect }) else { return nil }
            return SoundEffectSlot(id: known.id, title: known.title, enabled: status == 0)
        }
    }

    public static func ultAssignSet(_ slots: [SoundEffectSlot], type: UInt8 = 0x40) -> [UInt8] {
        let pairs = slots.compactMap { slot -> [UInt8]? in
            guard let byte = soundEffectTable.first(where: { $0.id == slot.id })?.byte else { return nil }
            return [byte, slot.enabled ? 0 : 1]
        }
        return [0x58, type, UInt8(pairs.count)] + pairs.flatMap { $0 }
    }

    public static func eqSetPreset(byte: UInt8) -> [UInt8] { [0x58, 0x00, byte, 0x00] }

    public static func eqSetCustom(bands: [Int]) -> [UInt8] {
        let six = (0..<eqBandCount).map { i in UInt8(min(max(i < bands.count ? bands[i] : 0, eqRange.lowerBound), eqRange.upperBound) + 10) }
        return [0x58, 0x00, eqCustomByte, UInt8(eqBandCount)] + six
    }

    // What the headset itself supports: GET 50 03 -> RET 51 03 <band count> <level steps> <ULT levels> <preset count>
    // then per preset <id> <name length> <utf-8 name>. The preset list is the headset's own, in its own order.
    public static let eqCapabilityGet: [UInt8] = [0x50, 0x03]
    public static let eqCapabilityReply: UInt8 = 0x51

    public struct EqCapability: Equatable, Sendable {
        public let bandCount: Int
        public let levelSteps: Int
        public let presets: [(byte: UInt8, name: String)]
        public static func == (a: EqCapability, b: EqCapability) -> Bool {
            a.bandCount == b.bandCount && a.levelSteps == b.levelSteps
                && a.presets.map(\.byte) == b.presets.map(\.byte) && a.presets.map(\.name) == b.presets.map(\.name)
        }
    }

    public static func parseEqCapability(_ p: [UInt8]) -> EqCapability? {
        guard p.count >= 6, p[0] == eqCapabilityReply, p[1] == 0x03 else { return nil }
        var presets: [(UInt8, String)] = []
        var i = 6
        for _ in 0..<Int(p[5]) {
            guard i + 2 <= p.count else { return nil }
            let id = p[i], length = Int(p[i + 1])
            guard i + 2 + length <= p.count else { return nil }
            presets.append((id, String(decoding: p[(i + 2)..<(i + 2 + length)], as: UTF8.self)))
            i += 2 + length
        }
        return EqCapability(bandCount: Int(p[2]), levelSteps: Int(p[3]), presets: presets.map { (byte: $0.0, name: $0.1) })
    }

    /// Two layouts answer `56 00`. The documented one is `<preset> <count> <bands>`; a WH-ULT900N answers in the ULT
    /// layout `<preset> <ult> <count> <bands>`. The declared count has to match the length, which tells them apart.
    public static func parseEq(_ payload: [UInt8]) -> EqualizerState? {
        guard payload.count >= 5, payload[0] == eqReply, payload[1] == 0x00 || payload[1] == 0x03 else { return nil }
        let id = eqPresetTable.first { $0.byte == payload[2] }?.id ?? String(format: "0x%02x", payload[2])
        func bands(count: Int, at start: Int) -> EqualizerState? {
            guard count > 0, payload.count >= start + count else { return nil }
            return EqualizerState(preset: id, bands: payload[start..<(start + count)].map { Int($0) - 10 })
        }
        let plain = Int(payload[3]), ult = Int(payload[4])
        if payload[1] == 0x00, payload.count == 4 + plain, let state = bands(count: plain, at: 4) { return state }
        if payload.count == 5 + ult, let state = bands(count: ult, at: 5) { return state }
        return payload[1] == 0x00 ? bands(count: plain, at: 4) : nil // longer-than-documented plain reply
    }

    /// The same state, read from a type-3 reply.
    public static func equalizer(from ult: UltState) -> EqualizerState {
        let id = eqPresetTable.first { $0.byte == ult.presetByte }?.id ?? String(format: "0x%02x", ult.presetByte)
        return EqualizerState(preset: id, bands: ult.bands.map { Int($0) - 10 })
    }

    public static func noiseSet(mode: NoiseControlMode, level: Int, voiceFocus: Bool = false) -> [UInt8] {
        let on: UInt8 = mode == .off ? 0 : 1
        let ambient: UInt8 = mode == .transparency ? 1 : 0
        let level = UInt8(min(max(level, 0), maxAmbientLevel))
        return [0x68, noiseType, 0x01, on, ambient, voiceFocus ? 1 : 0, mode == .transparency ? level : 0]
    }

    public static func parseBattery(_ payload: [UInt8]) -> BatterySnapshot? {
        guard payload.count >= 4, payload[0] == batteryReply, payload[1] == 0x00 else { return nil }
        return BatterySnapshot(device: Int(payload[2]), isCharging: payload[3] != 0)
    }

    public struct NoiseState: Equatable, Sendable {
        public let mode: NoiseControlMode
        public let level: Int
        public let voiceFocus: Bool
    }

    /// Byte [2] is always 01 in a real reply; some models answer all zeros, which is not state.
    public static func parseNoise(_ payload: [UInt8]) -> NoiseState? {
        guard payload.count >= 7, payload[0] == noiseReply, payload[1] == noiseType, payload[2] == 0x01 else { return nil }
        let mode: NoiseControlMode = payload[3] == 0 ? .off : (payload[4] != 0 ? .transparency : .noiseCancellation)
        return NoiseState(mode: mode, level: Int(payload[6]), voiceFocus: payload[5] != 0)
    }
}
