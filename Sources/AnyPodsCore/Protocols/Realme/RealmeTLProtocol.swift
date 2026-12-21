import Foundation

/// Safety guard for realme / HeyTap TL commands (`docs/re/realme.md` Risks).
/// Blocks firmware debug dumps (`0x0F00..0x0F02`) and after-sales hardware self-test (`0x012A`).
public enum RealmeSafetyGuard {
    public static let blockedCommands: Set<UInt16> = [
        0x012A, // After-sales hardware diagnostic test
        0x0F00, // Firmware debug log switch
        0x0F01, // Firmware debug log chunks
        0x0F02, // Firmware debug log stop
    ]

    public static func isBlocked(_ command: UInt16) -> Bool {
        blockedCommands.contains(command)
    }

    public static func assertAllowed(_ command: UInt16) throws {
        if isBlocked(command) {
            throw DriverError.deviceRejected("Blocked unsafe realme TL opcode 0x\(String(format: "%04X", command))")
        }
    }
}

/// Pure encoders and parsers for realme / HeyTap / Oplus TL features confirmed in `docs/re/realme.md`.
public enum RealmeTLProtocol {
    public enum Cmd {
        public static let protocolVersion: UInt16 = 0x0100
        public static let mtu: UInt16 = 0x0101
        public static let vendor: UInt16 = 0x0102
        public static let product: UInt16 = 0x0103
        public static let capability: UInt16 = 0x0104
        public static let firmwareVersion: UInt16 = 0x0105
        public static let battery: UInt16 = 0x0106
        public static let wearStatus: UInt16 = 0x0107
        public static let getGestures: UInt16 = 0x0108
        public static let getNoise: UInt16 = 0x010C
        /// Query byte for `getNoise`. Without it a real Buds Air 5 Pro always answers value 0x00; with `01` it returns the
        /// live mode (`00 01 01 08` while noise cancelling was on). Measured on hardware 2026-12-21.
        public static let noiseQuery: [UInt8] = [0x01]
        public static let getSwitches: UInt16 = 0x010D
        public static let getEqPreset: UInt16 = 0x010F
        public static let getAutoPowerOff: UInt16 = 0x0111
        public static let getMultipointList: UInt16 = 0x0112
        public static let getCustomEq: UInt16 = 0x0122
        public static let getDynamicBass: UInt16 = 0x0124

        public static let setGestures: UInt16 = 0x0401
        public static let setSwitch: UInt16 = 0x0403
        public static let setNoise: UInt16 = 0x0404
        public static let setEqPreset: UInt16 = 0x0406
        public static let setAutoPowerOff: UInt16 = 0x040A
        public static let setMultipointAction: UInt16 = 0x040B
        public static let setCustomEq: UInt16 = 0x0418
        public static let setDynamicBass: UInt16 = 0x041B
        public static let setSpatialAudioMode: UInt16 = 0x041E
    }

    public enum FeatureSwitch: UInt8, CaseIterable, Sendable {
        case gameMode = 0x08
        case dualConnection = 0x11
        case highQualityAudio = 0x18 // LDAC / LHDC
        case windNoiseReduction = 0x1A
        case spatialAudio3D = 0x1B
        case dynamicBass = 0x1D
    }

    /// Confirmed from `DualConnectionActivity.G9/E9/F9` (`docs/re/realme.md`).
    public enum MultipointHostAction: UInt8, Sendable {
        case disconnect = 0x00
        case connect = 0x01
        case delete = 0x02
    }

    // MARK: - EQ Presets (`0x010F` / `0x0406`)

    public static let eqPresets: [(id: UInt8, preset: EqualizerPreset)] = [
        (0x00, EqualizerPreset(id: "serenade", title: "Serenade")),
        (0x01, EqualizerPreset(id: "original", title: "Original")),
        (0x02, EqualizerPreset(id: "deep_bass", title: "Deep Bass")),
        (0x03, EqualizerPreset(id: "pure_bass", title: "Pure Bass")),
    ]

    public static func parseEqPreset(_ data: [UInt8]) -> String? {
        guard data.count >= 2, data[0] == 0 else { return nil }
        let raw = data[1]
        // The vendor app (`TLHeadsetConnectionImp.T5`) knows only these four built-ins; any other id is a saved custom profile
        // (a real Buds Air 5 Pro read back 04 with our custom profile, id 04, selected).
        return eqPresets.first(where: { $0.id == raw })?.preset.id ?? "custom"
    }

    public static func eqPresetWireID(for id: String) -> UInt8? {
        if let match = eqPresets.first(where: { $0.preset.id == id }) { return match.id }
        if id.hasPrefix("preset_"), let raw = UInt8(id.dropFirst(7)) { return raw }
        return nil
    }

    // MARK: - 6-Band Custom EQ (`0x0122` / `0x0418`)

    public struct CustomEQProfile: Equatable, Sendable {
        public let isSelected: Bool
        public let minDb: Int
        public let maxDb: Int
        public let eqID: UInt8
        public let name: String
        public let frequenciesHz: [UInt16]
        public let gainsDb: [Int]

        public init(
            isSelected: Bool,
            minDb: Int,
            maxDb: Int,
            eqID: UInt8,
            name: String,
            frequenciesHz: [UInt16],
            gainsDb: [Int]
        ) {
            self.isSelected = isSelected
            self.minDb = minDb
            self.maxDb = maxDb
            self.eqID = eqID
            self.name = name
            self.frequenciesHz = frequenciesHz
            self.gainsDb = gainsDb
        }
    }

    public static let defaultCustomFrequenciesHz: [UInt16] = [62, 250, 1000, 4000, 8000, 16000]

    public static func parseCustomEq(_ data: [UInt8]) -> [CustomEQProfile]? {
        guard data.count >= 2, data[0] == 0 else { return nil }
        let profileCount = Int(data[1])
        guard profileCount > 0 else { return nil }
        var idx = 2
        var profiles: [CustomEQProfile] = []
        for _ in 0..<profileCount {
            guard idx + 5 <= data.count else { return nil }
            let isSelected = data[idx] != 0
            let minDb = Int(Int8(bitPattern: data[idx + 1]))
            let maxDb = Int(Int8(bitPattern: data[idx + 2]))
            let eqID = data[idx + 3]
            let nameLen = Int(data[idx + 4])
            idx += 5
            guard idx + nameLen + 1 <= data.count else { return nil }
            let name = String(bytes: data[idx..<(idx + nameLen)], encoding: .utf8) ?? "Custom"
            idx += nameLen
            let bandCount = Int(data[idx])
            idx += 1
            guard bandCount > 0, idx + bandCount * 3 <= data.count else { return nil }
            var freqs: [UInt16] = []
            var gains: [Int] = []
            for _ in 0..<bandCount {
                let freq = UInt16(data[idx]) | (UInt16(data[idx + 1]) << 8)
                let gain = Int(Int8(bitPattern: data[idx + 2]))
                freqs.append(freq)
                gains.append(gain)
                idx += 3
            }
            profiles.append(CustomEQProfile(
                isSelected: isSelected,
                minDb: minDb,
                maxDb: maxDb,
                eqID: eqID,
                name: name,
                frequenciesHz: freqs,
                gainsDb: gains
            ))
        }
        return profiles
    }

    public static func encodeSetCustomEq(
        action: UInt8 = 0x02,
        profile: CustomEQProfile
    ) -> [UInt8] {
        let nameBytes = Array(profile.name.utf8.prefix(32))
        var out: [UInt8] = [
            action,
            UInt8(bitPattern: Int8(clamping: profile.minDb)),
            UInt8(bitPattern: Int8(clamping: profile.maxDb)),
            profile.eqID,
            UInt8(nameBytes.count),
        ]
        out.append(contentsOf: nameBytes)
        out.append(UInt8(profile.frequenciesHz.count))
        for (freq, gain) in zip(profile.frequenciesHz, profile.gainsDb) {
            let clamped = min(profile.maxDb, max(profile.minDb, gain))
            out.append(UInt8(freq & 0xFF))
            out.append(UInt8(freq >> 8))
            out.append(UInt8(bitPattern: Int8(clamping: clamped)))
        }
        return out
    }

    // MARK: - Dynamic Bass (`0x0124` / `0x041B`)

    public struct DynamicBassState: Equatable, Sendable {
        public let minValue: Int
        public let maxValue: Int
        public let currentValue: Int
    }

    public static func parseDynamicBass(_ data: [UInt8]) -> DynamicBassState? {
        guard data.count >= 4, data[0] == 0 else { return nil }
        let minV = Int(Int8(bitPattern: data[1]))
        let maxV = Int(Int8(bitPattern: data[2]))
        let curV = Int(Int8(bitPattern: data[3]))
        guard minV <= maxV else { return nil }
        return DynamicBassState(minValue: minV, maxValue: maxV, currentValue: curV)
    }

    public static func encodeDynamicBass(_ state: DynamicBassState) -> [UInt8] {
        let clamped = min(state.maxValue, max(state.minValue, state.currentValue))
        return [
            UInt8(bitPattern: Int8(clamping: state.minValue)),
            UInt8(bitPattern: Int8(clamping: state.maxValue)),
            UInt8(bitPattern: Int8(clamping: clamped)),
        ]
    }

    // MARK: - Gestures (`0x0108` / `0x0401`)

    public static let defaultGestureQueryPayload: [UInt8] = [
        0x0E, 0x01, 0x03, 0x04, 0x05, 0x06, 0x0B, 0x0C, 0x08, 0x0D, 0x11, 0x1F, 0x1A, 0x1B, 0x00,
    ]

    public struct RawKeyFunction: Equatable, Sendable {
        public let side: UInt8
        public let button: UInt8
        public let gesture: UInt8
        public let function: UInt8
    }

    public static func parseGestures(_ data: [UInt8]) -> [RawKeyFunction]? {
        guard data.count >= 2, data[0] == 0 else { return nil }
        let count = Int(data[1])
        guard count > 0, data.count >= 2 + count * 4 else { return nil }
        return (0..<count).map { i in
            let base = 2 + i * 4
            return RawKeyFunction(
                side: data[base],
                button: data[base + 1],
                gesture: data[base + 2],
                function: data[base + 3]
            )
        }
    }

    public static func encodeSetGesture(_ entry: RawKeyFunction) -> [UInt8] {
        [0x01, entry.side, entry.button, entry.gesture, entry.function]
    }

    public static func toButtonBinding(_ entry: RawKeyFunction) -> ButtonBinding? {
        guard let side = mapSide(entry.side),
              let input = mapInput(entry.button),
              let gesture = mapGesture(entry.gesture) else { return nil }
        return ButtonBinding(side: side, input: input, gesture: gesture, action: mapAction(entry.function))
    }

    public static func toRawKeyFunction(_ binding: ButtonBinding) -> RawKeyFunction? {
        guard let side = wireSide(binding.side),
              let button = wireInput(binding.input),
              let gesture = wireGesture(binding.gesture),
              let fn = wireAction(binding.action) else { return nil }
        return RawKeyFunction(side: side, button: button, gesture: gesture, function: fn)
    }

    public static let standardAllowedActions: [ButtonAction] = [
        .none, .playPause, .voiceAssistant, .previousTrack, .nextTrack,
        .noiseControlCycle, .volumeUp, .volumeDown, .lowLatencyToggle,
    ]

    private static func mapSide(_ byte: UInt8) -> ControlSide? {
        switch byte {
        case 0x01: .left
        case 0x02: .right
        case 0x04: .both
        default: nil
        }
    }

    private static func wireSide(_ side: ControlSide) -> UInt8? {
        switch side {
        case .left: 0x01
        case .right: 0x02
        case .both: 0x04
        default: nil
        }
    }

    private static func mapInput(_ byte: UInt8) -> ControlInput? {
        switch byte {
        case 0x01: .touchSurface
        case 0x04: .button
        default: nil
        }
    }

    private static func wireInput(_ input: ControlInput) -> UInt8? {
        switch input {
        case .touchSurface, .pinchStem: 0x01
        case .button: 0x04
        default: nil
        }
    }

    private static func mapGesture(_ byte: UInt8) -> ControlGesture? {
        switch byte {
        case 0x01: .singleTap
        case 0x02: .doubleTap
        case 0x03: .tripleTap
        case 0x04: .hold
        case 0x05: .doubleTapHold
        case 0x06: .swipeUp
        default: nil
        }
    }

    private static func wireGesture(_ gesture: ControlGesture) -> UInt8? {
        switch gesture {
        case .singleTap: 0x01
        case .doubleTap: 0x02
        case .tripleTap: 0x03
        case .hold, .longPress: 0x04
        case .doubleTapHold: 0x05
        case .swipeUp, .swipeDown: 0x06
        default: nil
        }
    }

    public static func mapAction(_ byte: UInt8) -> ButtonAction {
        switch byte {
        case 0x00: .none
        case 0x01: .playPause
        case 0x03, 0x04: .voiceAssistant
        case 0x05: .previousTrack
        case 0x06: .nextTrack
        case 0x08: .noiseControlCycle
        case 0x0B: .volumeUp
        case 0x0C: .volumeDown
        case 0x0D: .lowLatencyToggle
        default: .custom(id: String(format: "0x%02X", byte), title: "Action 0x\(String(format: "%02X", byte))")
        }
    }

    public static func wireAction(_ action: ButtonAction) -> UInt8? {
        switch action {
        case .none: return 0x00
        case .playPause: return 0x01
        case .voiceAssistant: return 0x03
        case .previousTrack: return 0x05
        case .nextTrack: return 0x06
        case .noiseControlCycle, .ambientSoundControl: return 0x08
        case .volumeUp: return 0x0B
        case .volumeDown: return 0x0C
        case .lowLatencyToggle: return 0x0D
        case .custom(let id, _):
            if id.lowercased().hasPrefix("0x") { return UInt8(id.dropFirst(2), radix: 16) }
            return UInt8(id)
        default: return nil
        }
    }

    // MARK: - Feature Switches (`0x010D` / `0x0403`)

    public static func encodeGetSwitches(_ switches: [FeatureSwitch]) -> [UInt8] {
        [UInt8(switches.count)] + switches.map(\.rawValue)
    }

    public static func parseSwitches(_ data: [UInt8]) -> [FeatureSwitch: Bool]? {
        guard data.count >= 2, data[0] == 0 else { return nil }
        let count = Int(data[1])
        guard count > 0, data.count >= 2 + count * 2 else { return nil }
        var result: [FeatureSwitch: Bool] = [:]
        for i in 0..<count {
            if let sw = FeatureSwitch(rawValue: data[2 + i * 2]) {
                result[sw] = (data[3 + i * 2] != 0)
            }
        }
        return result.isEmpty ? nil : result
    }

    // MARK: - Multipoint (`0x0112` & `0x040B`) — MAC BYTES ARE REVERSED!

    public static func parseMultipointList(_ data: [UInt8]) -> [MultipointDevice]? {
        guard data.count >= 2, data[0] == 0 else { return nil }
        let count = Int(data[1])
        var idx = 2
        var devices: [MultipointDevice] = []
        for _ in 0..<count {
            // <mac:6B REVERSED> <entryLen:1B> <connState:1B> <flag:1B> <nameLen:1B> <nameUTF8>
            guard idx + 10 <= data.count else { break }
            let reversedMac = Array(data[idx..<(idx + 6)])
            let mac = reversedMac.reversed().map { String(format: "%02X", $0) }.joined(separator: ":")
            let connState = data[idx + 7]
            let flag = data[idx + 8]
            let nameLen = Int(data[idx + 9])
            guard idx + 10 + nameLen <= data.count else { break }
            let name = String(bytes: data[(idx + 10)..<(idx + 10 + nameLen)], encoding: .utf8) ?? "Bluetooth Device"
            devices.append(MultipointDevice(
                id: mac,
                name: name,
                connected: connState != 0,
                isCurrentSource: (flag & 0x01) != 0 || connState == 2
            ))
            idx += 10 + nameLen
        }
        return devices
    }

    /// Encodes `0x040B` (`setMultiConnectAction`): `01 <6B REVERSED MAC> <00=Disc | 01=Conn | 02=Delete>`.
    public static func encodeMultipointAction(mac: String, action: MultipointHostAction) -> [UInt8]? {
        guard let forwardMac = NothingProtocol.parseMAC(mac) else { return nil }
        return [0x01] + Array(forwardMac.reversed()) + [action.rawValue]
    }
}
