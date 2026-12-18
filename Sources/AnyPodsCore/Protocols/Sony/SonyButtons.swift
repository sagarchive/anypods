import Foundation

/// Sony MDR v2 Touch & Button Assignment (`[T1] F0/F1/F6/F7/F8/F9/FA/FB/FC/FD 03` or `0E`).
/// Reference: `docs/re/sony.md` Section C.2.
///
/// Sony assigns a **Preset** per physical key (`F8 03 <keyCnt> <preset_key0>...`), always writing ALL keys
/// in capability order. Per-gesture overrides (`FA 03`/`FC 03`) apply only to `CUSTOM1` (`0x71`) / `CUSTOM2` (`0x72`).
public enum SonyButtons {
    public static let typeStandard: UInt8 = 0x03
    public static let typeLimited: UInt8 = 0x0E

    public static let customPreset1Byte: UInt8 = 0x71
    public static let customPreset2Byte: UInt8 = 0x72

    // MARK: - Wire Capability Structures

    public struct KeyCapability: Equatable, Sendable {
        public let keyByte: UInt8
        public let hwTypeByte: UInt8
        public let defaultPresetByte: UInt8
        public let presets: [PresetSpec]

        public var keyID: String { SonyButtons.keyIdentifier(for: keyByte) }
    }

    public struct PresetSpec: Equatable, Sendable {
        public let presetByte: UInt8
        public let fixedActions: [(actionByte: UInt8, functionByte: UInt8)]
        public let customActions: [CustomActionSpec]

        public static func == (lhs: PresetSpec, rhs: PresetSpec) -> Bool {
            lhs.presetByte == rhs.presetByte
                && lhs.fixedActions.count == rhs.fixedActions.count
                && zip(lhs.fixedActions, rhs.fixedActions).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
                && lhs.customActions == rhs.customActions
        }
    }

    public struct CustomActionSpec: Equatable, Sendable {
        public let actionByte: UInt8
        public let defaultFunctionByte: UInt8
        public let allowedFunctionBytes: [UInt8]
    }

    public struct CustomGestureOverride: Equatable, Sendable {
        public let presetByte: UInt8
        public let actions: [(actionByte: UInt8, functionByte: UInt8)]

        public static func == (lhs: CustomGestureOverride, rhs: CustomGestureOverride) -> Bool {
            lhs.presetByte == rhs.presetByte
                && lhs.actions.count == rhs.actions.count
                && zip(lhs.actions, rhs.actions).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        }
    }

    // MARK: - Command Builders (Table 1)

    public static func getCapability(type: UInt8 = typeStandard) -> SonyCommand<SonyTable1> {
        SonyCommand([0xF0, type])
    }

    public static func getPresets(type: UInt8 = typeStandard) -> SonyCommand<SonyTable1> {
        SonyCommand([0xF6, type])
    }

    /// Writes ALL keys in capability order: `F8 <type> <keyCnt> <preset_key0> ... <preset_keyN-1>`.
    public static func setPresets(_ presetBytes: [UInt8], type: UInt8 = typeStandard) -> SonyCommand<SonyTable1> {
        SonyCommand([0xF8, type, UInt8(presetBytes.count)] + presetBytes)
    }

    public static func getCustomActions(type: UInt8 = typeStandard) -> SonyCommand<SonyTable1> {
        SonyCommand([0xFA, type])
    }

    /// Writes custom per-gesture overrides (`FC <type> <keyCnt> [ <presetId> <actionCnt> (<action> <fn>)... ]...`).
    public static func setCustomActions(_ overrides: [CustomGestureOverride], type: UInt8 = typeStandard) -> SonyCommand<SonyTable1> {
        var bytes: [UInt8] = [0xFC, type, UInt8(overrides.count)]
        for entry in overrides {
            bytes.append(entry.presetByte)
            bytes.append(UInt8(entry.actions.count))
            for pair in entry.actions {
                bytes.append(pair.actionByte)
                bytes.append(pair.functionByte)
            }
        }
        return SonyCommand(bytes)
    }

    // MARK: - Parsers

    /// Parses `F1 <type> <keyCnt> [ <key> <hwType> <defaultPreset> <presetCnt> [ <presetId> <fixedCnt> <customCnt> (<action> <fn>)×fixed (<action> <defaultFn> <allowedCnt> <allowedFn>×allowed)×custom ]×presetCnt ]×keyCnt`.
    public static func parseCapability(_ p: [UInt8]) -> [KeyCapability]? {
        guard p.count >= 3, p[0] == 0xF1, (p[1] == typeStandard || p[1] == typeLimited) else { return nil }
        let keyCount = Int(p[2])
        guard keyCount > 0 else { return [] }
        var i = 3
        var keys: [KeyCapability] = []

        for _ in 0..<keyCount {
            guard i + 4 <= p.count else { return nil }
            let keyByte = p[i]
            let hwType = p[i + 1]
            let defaultPreset = p[i + 2]
            let presetCount = Int(p[i + 3])
            i += 4

            var presets: [PresetSpec] = []
            for _ in 0..<presetCount {
                guard i + 3 <= p.count else { return nil }
                let presetByte = p[i]
                let fixedCount = Int(p[i + 1])
                let customCount = Int(p[i + 2])
                i += 3

                guard i + fixedCount * 2 <= p.count else { return nil }
                var fixed: [(UInt8, UInt8)] = []
                for _ in 0..<fixedCount {
                    fixed.append((p[i], p[i + 1]))
                    i += 2
                }

                var custom: [CustomActionSpec] = []
                for _ in 0..<customCount {
                    guard i + 3 <= p.count else { return nil }
                    let actionByte = p[i]
                    let defaultFn = p[i + 1]
                    let allowedCount = Int(p[i + 2])
                    i += 3
                    guard i + allowedCount <= p.count else { return nil }
                    let allowed = Array(p[i..<(i + allowedCount)])
                    i += allowedCount
                    custom.append(CustomActionSpec(actionByte: actionByte, defaultFunctionByte: defaultFn, allowedFunctionBytes: allowed))
                }

                presets.append(PresetSpec(presetByte: presetByte, fixedActions: fixed, customActions: custom))
            }

            keys.append(KeyCapability(keyByte: keyByte, hwTypeByte: hwType, defaultPresetByte: defaultPreset, presets: presets))
        }
        return keys
    }

    /// Parses `F7 <type>` or `F9 <type> <keyCnt> <preset_key0> ... <preset_keyN-1>`.
    public static func parseAssignedPresets(_ p: [UInt8]) -> [UInt8]? {
        guard p.count >= 3, (p[0] == 0xF7 || p[0] == 0xF9), (p[1] == typeStandard || p[1] == typeLimited) else { return nil }
        let count = Int(p[2])
        guard p.count >= 3 + count else { return nil }
        return Array(p[3..<(3 + count)])
    }

    /// Parses `FB <type>` or `FD <type> <keyCnt> [ <presetId> <actionCnt> (<action> <fn>)×actionCnt ]...`.
    public static func parseCustomActions(_ p: [UInt8]) -> [CustomGestureOverride]? {
        guard p.count >= 3, (p[0] == 0xFB || p[0] == 0xFD), (p[1] == typeStandard || p[1] == typeLimited) else { return nil }
        let keyCount = Int(p[2])
        var i = 3
        var out: [CustomGestureOverride] = []
        for _ in 0..<keyCount {
            guard i + 2 <= p.count else { return nil }
            let presetByte = p[i]
            let actionCount = Int(p[i + 1])
            i += 2
            guard i + actionCount * 2 <= p.count else { return nil }
            var pairs: [(UInt8, UInt8)] = []
            for _ in 0..<actionCount {
                pairs.append((p[i], p[i + 1]))
                i += 2
            }
            out.append(CustomGestureOverride(presetByte: presetByte, actions: pairs))
        }
        return out
    }

    // MARK: - Mapping to Stage 0 Core Model

    public static func toButtonCapabilities(_ keys: [KeyCapability]) -> [ButtonCapability] {
        keys.map { key in
            let side = mapSide(key.keyByte)
            let input = mapInput(key.hwTypeByte)
            let presetOptions: [ButtonPresetOption] = key.presets.map { spec in
                var fixedMap: [ControlGesture: ButtonAction] = [:]
                for (act, fn) in spec.fixedActions {
                    fixedMap[mapGesture(act)] = mapAction(fn)
                }
                let customConstraints: [ButtonGestureConstraint] = spec.customActions.map { c in
                    ButtonGestureConstraint(
                        gesture: mapGesture(c.actionByte),
                        defaultAction: mapAction(c.defaultFunctionByte),
                        allowedActions: c.allowedFunctionBytes.map(mapAction)
                    )
                }
                return ButtonPresetOption(
                    id: presetIdentifier(for: spec.presetByte),
                    title: presetTitle(for: spec.presetByte),
                    fixedBindings: fixedMap,
                    customizableGestures: customConstraints
                )
            }
            let allGestures = Array(Set(presetOptions.flatMap { Array($0.fixedBindings.keys) + $0.customizableGestures.map(\.gesture) }))
                .sorted { $0.rawValue < $1.rawValue }
            let allAllowed = Array(Set(presetOptions.flatMap { $0.customizableGestures.flatMap(\.allowedActions) }))
            return ButtonCapability(
                keyID: key.keyID,
                side: side,
                input: input,
                gestures: allGestures,
                allowedActions: allAllowed,
                defaultActions: [:],
                presets: presetOptions,
                defaultPresetID: presetIdentifier(for: key.defaultPresetByte),
                isFromDevice: true
            )
        }
    }

    public static func isCustomPreset(_ presetByte: UInt8) -> Bool {
        presetByte == customPreset1Byte || presetByte == customPreset2Byte
    }

    // MARK: - ID & Enum Tables (`docs/re/sony.md` Section C.2)

    public static func keyIdentifier(for byte: UInt8) -> String {
        switch byte {
        case 0x00: "left_side"
        case 0x01: "right_side"
        case 0x02: "custom_key"
        case 0x03: "c_key"
        case 0x04: "nc_amb_key"
        case 0x05: "nc_ambient_key"
        default: String(format: "key_0x%02x", byte)
        }
    }

    public static func mapSide(_ keyByte: UInt8) -> ControlSide {
        switch keyByte {
        case 0x00: .left
        case 0x01: .right
        default: .headset
        }
    }

    public static func mapInput(_ hwType: UInt8) -> ControlInput {
        switch hwType {
        case 0x01: .button
        default: .touchSurface // 0x00 TOUCH_SENSOR, 0x02 FACE_TAP
        }
    }

    public static func mapGesture(_ actionByte: UInt8) -> ControlGesture {
        switch actionByte {
        case 0x00: .singleTap
        case 0x01: .doubleTap
        case 0x02: .tripleTap
        case 0x03: .repeatTap
        case 0x10: .hold
        case 0x11: .doubleTapHold
        case 0x21: .longPress
        case 0x22: .hold
        default: .singleTap
        }
    }

    public static func actionByte(for gesture: ControlGesture) -> UInt8? {
        switch gesture {
        case .singleTap: 0x00
        case .doubleTap: 0x01
        case .tripleTap: 0x02
        case .repeatTap: 0x03
        case .hold: 0x10
        case .doubleTapHold: 0x11
        case .longPress: 0x21
        default: nil
        }
    }

    private static let presetTable: [(byte: UInt8, id: String, title: String)] = [
        (0x00, "ambient_sound_control", "Ambient Sound Control"),
        (0x10, "volume_control", "Volume Control"),
        (0x20, "playback_control", "Playback Control"),
        (0x21, "track_control", "Track Control"),
        (0x30, "voice_recognition", "Voice Recognition"),
        (0x31, "google_assist", "Google Assistant"),
        (0x32, "amazon_alexa", "Amazon Alexa"),
        (0x35, "ambient_quick_access", "Ambient & Quick Access"),
        (0x36, "quick_access", "Quick Access"),
        (0x38, "teams", "Microsoft Teams"),
        (0x45, "ambient_mic", "Ambient & Mic"),
        (0x47, "ambient_listening_mode", "Ambient & Listening Mode"),
        (0x70, "chat_mix", "Chat Mix"),
        (0x71, "custom1", "Custom 1"),
        (0x72, "custom2", "Custom 2"),
        (0xFF, "no_function", "Not Assigned"),
    ]

    public static func presetIdentifier(for byte: UInt8) -> String {
        presetTable.first { $0.byte == byte }?.id ?? String(format: "0x%02x", byte)
    }

    public static func presetTitle(for byte: UInt8) -> String {
        presetTable.first { $0.byte == byte }?.title ?? String(format: "Preset 0x%02X", byte)
    }

    public static func presetByte(for identifier: String) -> UInt8? {
        if let known = presetTable.first(where: { $0.id == identifier }) { return known.byte }
        if identifier.lowercased().hasPrefix("0x") {
            return UInt8(identifier.dropFirst(2), radix: 16)
        }
        return nil
    }

    /// Maps Sony Assignable `Function` byte to `ButtonAction`. Unknown IDs ALWAYS become `.custom(id:title:)`, never dropped.
    public static func mapAction(_ fnByte: UInt8) -> ButtonAction {
        switch fnByte {
        case 0x00: .none
        case 0x01: .noiseControlCycle
        case 0x02: .custom(id: "sony_fn_0x02", title: "NC / Ambient")
        case 0x03: .custom(id: "sony_fn_0x03", title: "NC / Off")
        case 0x04: .custom(id: "sony_fn_0x04", title: "Ambient / Off")
        case 0x10: .custom(id: "sony_fn_0x10", title: "Quick Attention")
        case 0x11: .custom(id: "sony_fn_0x11", title: "NC Optimizer")
        case 0x20: .playPause
        case 0x21: .nextTrack
        case 0x22: .previousTrack
        case 0x23: .volumeUp
        case 0x24: .volumeDown
        case 0x30: .voiceAssistant
        case 0x42: .custom(id: "sony_fn_0x42", title: "Spotify Tap")
        case 0x43: .quickAccess
        case 0x44: .custom(id: "sony_fn_0x44", title: "Quick Access 2")
        case 0x50: .custom(id: "sony_fn_0x50", title: "NC / Ambient / Off")
        case 0x57: .ambientSoundControl
        case 0x70: .muteMicrophone
        default: .custom(id: String(format: "sony_fn_0x%02x", fnByte), title: String(format: "Function 0x%02X", fnByte))
        }
    }

    public static func functionByte(for action: ButtonAction) -> UInt8? {
        switch action {
        case .none: 0x00
        case .noiseControlCycle: 0x01
        case .playPause: 0x20
        case .nextTrack: 0x21
        case .previousTrack: 0x22
        case .volumeUp: 0x23
        case .volumeDown: 0x24
        case .voiceAssistant: 0x30
        case .quickAccess: 0x43
        case .ambientSoundControl: 0x57
        case .muteMicrophone: 0x70
        case .custom(let id, _) where id.hasPrefix("sony_fn_0x"):
            UInt8(id.dropFirst("sony_fn_0x".count), radix: 16)
        default:
            nil
        }
    }

    // MARK: - NC/AMB Physical Button Cycle (`FunctionType 0x69` -> `[T1] 66/67/68/69 30`)
    // Confirmed from Sony Sound Connect `classes4.dex`: `Ltn0/g1$b` (sender), `Ltn0/b0$b` & `Lvn0/j;->b` (validator).

    public static let typeNcAmbToggle: UInt8 = 0x30
    public static let ncAmbToggleKeyID = "nc_amb_button"

    public static let ncAmbToggleOptions: [(byte: UInt8, id: String, title: String)] = [
        (0x01, "nc_asm_off", "Noise Cancel · Transparency · Off"),
        (0x02, "nc_asm", "Noise Cancel · Transparency"),
        (0x03, "nc_off", "Noise Cancel · Off"),
        (0x04, "asm_off", "Transparency · Off"),
    ]

    public static let getNcAmbToggle = SonyCommand<SonyTable1>([0x66, typeNcAmbToggle])

    public static func setNcAmbToggle(_ fnByte: UInt8) -> SonyCommand<SonyTable1>? {
        guard ncAmbToggleOptions.contains(where: { $0.byte == fnByte }) else { return nil }
        return SonyCommand([0x68, typeNcAmbToggle, fnByte])
    }

    public static func parseNcAmbToggle(_ p: [UInt8]) -> UInt8? {
        guard p.count >= 3, (p[0] == 0x67 || p[0] == 0x69), p[1] == typeNcAmbToggle,
              ncAmbToggleOptions.contains(where: { $0.byte == p[2] }) else { return nil }
        return p[2]
    }

    public static func ncAmbToggleIdentifier(for byte: UInt8) -> String {
        ncAmbToggleOptions.first { $0.byte == byte }?.id ?? "nc_asm_off"
    }

    public static func ncAmbToggleByte(for identifier: String) -> UInt8? {
        ncAmbToggleOptions.first { $0.id == identifier }?.byte
    }

    public static var ncAmbToggleCapability: ButtonCapability {
        let presets = ncAmbToggleOptions.map { opt in
            ButtonPresetOption(
                id: opt.id,
                title: opt.title,
                fixedBindings: [.shortPress: mapAction(opt.byte)]
            )
        }
        return ButtonCapability(
            keyID: ncAmbToggleKeyID,
            side: .headset,
            input: .button,
            gestures: [.shortPress],
            allowedActions: ncAmbToggleOptions.map { mapAction($0.byte) },
            presets: presets,
            defaultPresetID: "nc_asm_off"
        )
    }
}
