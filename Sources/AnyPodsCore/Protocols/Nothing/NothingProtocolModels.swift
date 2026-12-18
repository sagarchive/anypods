import Foundation

/// Safety guard for Nothing / CMF NT Link commands (`docs/re/nothing.md` Risks).
/// Blocks factory reset, acoustic calibration, OTA triggers, and engineering test-mode opcodes.
public enum NothingSafetyGuard {
    public static let blockedCommands: Set<UInt16> = [
        0xF012, // SET_CALIBRATION
        0xF013, // SET_CALIBRATION_FORCE
        0xF03D, // RESTORE_FACTORY_SETTING
        0xF044, // OTA trigger
        0xF045, // OTA trigger
        0xF046, // OTA trigger
    ]

    public static func isBlocked(_ command: UInt16) -> Bool {
        if blockedCommands.contains(command) { return true }
        // 0xFC00..0xFCFF are engineering/debug/test-mode commands (`ProtocolConstant$Debug`).
        if (0xFC00...0xFCFF).contains(command) { return true }
        return false
    }

    public static func assertAllowed(_ command: UInt16) throws {
        if isBlocked(command) {
            throw DriverError.deviceRejected("Blocked unsafe Nothing opcode 0x\(String(format: "%04X", command))")
        }
    }
}

/// Pure encoders and parsers for Nothing / CMF NT Link features confirmed in `docs/re/nothing.md`.
public enum NothingProtocol {
    public enum Cmd {
        public static let getProtocolVersion: UInt16 = 0xC001
        public static let getDeviceInfo: UInt16 = 0xC006
        public static let getBattery: UInt16 = 0xC007
        public static let getSupportFeature: UInt16 = 0xC00D
        public static let getWearDetection: UInt16 = 0xC00E
        public static let getGestures: UInt16 = 0xC018
        public static let getNoiseControl: UInt16 = 0xC01E
        public static let getEqPreset: UInt16 = 0xC01F
        public static let getMultipointEnabled: UInt16 = 0xC027
        public static let getMultipointList: UInt16 = 0xC028
        public static let getHighResCodec: UInt16 = 0xC029
        public static let getLowLatency: UInt16 = 0xC041
        public static let getFirmwareVersion: UInt16 = 0xC042
        public static let getSimpleEq: UInt16 = 0xC044
        public static let getAdvancedEqMode: UInt16 = 0xC04C
        public static let getAdvancedEqBands: UInt16 = 0xC04D
        public static let getUltraBass: UInt16 = 0xC04E
        public static let getSpatialAudio: UInt16 = 0xC04F

        public static let setFindEarbuds: UInt16 = 0xF002
        public static let setGestures: UInt16 = 0xF003
        public static let setWearDetection: UInt16 = 0xF004
        public static let setNoiseControl: UInt16 = 0xF00F
        public static let setEqPreset: UInt16 = 0xF010
        public static let setMultipointEnabled: UInt16 = 0xF01A
        public static let setMultipointHost: UInt16 = 0xF01B
        public static let setHighResCodec: UInt16 = 0xF01C
        public static let setLowLatency: UInt16 = 0xF040
        public static let setSimpleEq: UInt16 = 0xF041
        public static let setAdvancedEqMode: UInt16 = 0xF04F
        public static let setAdvancedEqBands: UInt16 = 0xF050
        public static let setUltraBass: UInt16 = 0xF051
        public static let setSpatialAudio: UInt16 = 0xF052

        public static let notifyBattery: UInt16 = 0xE001
        public static let notifyNoise: UInt16 = 0xE003
        public static let notifyLowLatency: UInt16 = 0xE005
        public static let notifyMultipointHost: UInt16 = 0xE00E
    }

    // MARK: - Equalizer Presets (`0xC01F` / `0xF010`)

    public static let eqPresets: [(id: UInt8, preset: EqualizerPreset)] = [
        (0x00, EqualizerPreset(id: "balanced", title: "Balanced")),
        (0x01, EqualizerPreset(id: "voice", title: "Voice")),
        (0x02, EqualizerPreset(id: "more_treble", title: "More Treble")),
        (0x03, EqualizerPreset(id: "more_bass", title: "More Bass")),
        (0x05, EqualizerPreset(id: "custom", title: "Custom")),
    ]

    public static func parseEqPreset(_ payload: Data) -> String? {
        guard let raw = payload.first else { return nil }
        return eqPresets.first(where: { $0.id == raw })?.preset.id ?? "preset_\(raw)"
    }

    public static func eqPresetWireID(for id: String) -> UInt8? {
        if let match = eqPresets.first(where: { $0.preset.id == id }) { return match.id }
        if id.hasPrefix("preset_"), let raw = UInt8(id.dropFirst(7)) { return raw }
        return nil
    }

    // MARK: - Parametric & Simple 3-Band EQ (`0xC044`/`0xF041`, `0xC04D`/`0xF050`)
    // Byte order confirmed in `docs/re/nothing.md`:
    //   13 bytes/band = [filterType:u8, gain:f32LE, frequency:f32LE, Q:f32LE]
    //   NOTE: Nothing puts `gain` BEFORE `frequency` (opposite of JBL P4!).

    public struct ParametricEQPayload: Equatable, Sendable {
        public let profileIndex: UInt8?
        public let totalGainDb: Double
        public let bands: [PEQBand]

        public init(profileIndex: UInt8? = nil, totalGainDb: Double, bands: [PEQBand]) {
            self.profileIndex = profileIndex
            self.totalGainDb = totalGainDb
            self.bands = bands
        }
    }

    public static func parseSimpleEq(_ payload: Data) -> ParametricEQPayload? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 5 else { return nil }
        let count = Int(bytes[0])
        guard count > 0, bytes.count >= 5 + count * 13 else { return nil }
        let totalGain = Double(readF32LE(bytes, at: 1))
        var bands: [PEQBand] = []
        for i in 0..<count {
            guard let band = parseBand(bytes, at: 5 + i * 13) else { return nil }
            bands.append(band)
        }
        return ParametricEQPayload(profileIndex: nil, totalGainDb: totalGain, bands: bands)
    }

    public static func encodeSimpleEq(totalGainDb: Double, bands: [PEQBand]) throws -> Data {
        guard !bands.isEmpty, bands.count <= 8 else {
            throw DriverError.malformedResponse("invalid simple EQ band count \(bands.count)")
        }
        var out = Data([UInt8(bands.count)])
        appendF32LE(try sanitizeFloat(totalGainDb, range: -24.0...24.0), to: &out)
        for band in bands {
            try appendBand(band, to: &out)
        }
        return out
    }

    public static func parseAdvancedEq(_ payload: Data) -> ParametricEQPayload? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 6 else { return nil }
        let profileIdx = bytes[0]
        let count = Int(bytes[1])
        guard count > 0, bytes.count >= 6 + count * 13 else { return nil }
        let totalGain = Double(readF32LE(bytes, at: 2))
        var bands: [PEQBand] = []
        for i in 0..<count {
            guard let band = parseBand(bytes, at: 6 + i * 13) else { return nil }
            bands.append(band)
        }
        return ParametricEQPayload(profileIndex: profileIdx, totalGainDb: totalGain, bands: bands)
    }

    public static func encodeAdvancedEq(profileIndex: UInt8 = 0, totalGainDb: Double, bands: [PEQBand]) throws -> Data {
        guard !bands.isEmpty, bands.count <= 8 else {
            throw DriverError.malformedResponse("invalid advanced EQ band count \(bands.count)")
        }
        var out = Data([profileIndex, UInt8(bands.count)])
        appendF32LE(try sanitizeFloat(totalGainDb, range: -24.0...24.0), to: &out)
        for band in bands {
            try appendBand(band, to: &out)
        }
        return out
    }

    private static func parseBand(_ bytes: [UInt8], at offset: Int) -> PEQBand? {
        let typeByte = bytes[offset]
        let filter: PEQFilterType
        switch typeByte {
        case 0: filter = .lowShelf
        case 1: filter = .peaking
        case 2: filter = .highShelf
        case 3: filter = .lowPass
        case 4: filter = .highPass
        default: filter = .peaking
        }
        let gain = Double(readF32LE(bytes, at: offset + 1))
        let freq = Double(readF32LE(bytes, at: offset + 5))
        let q = Double(readF32LE(bytes, at: offset + 9))
        guard gain.isFinite, freq.isFinite, q.isFinite else { return nil }
        return PEQBand(filterType: filter, frequencyHz: freq, gainDb: gain, qFactor: q)
    }

    private static func appendBand(_ band: PEQBand, to data: inout Data) throws {
        let typeByte: UInt8
        switch band.filterType {
        case .lowShelf: typeByte = 0
        case .peaking: typeByte = 1
        case .highShelf: typeByte = 2
        case .lowPass: typeByte = 3
        case .highPass: typeByte = 4
        }
        let gain = try sanitizeFloat(band.gainDb, range: -12.0...12.0)
        let freq = try sanitizeFloat(band.frequencyHz, range: 20.0...20000.0)
        let q = try sanitizeFloat(band.qFactor, range: 0.1...20.0)
        data.append(typeByte)
        appendF32LE(gain, to: &data)
        appendF32LE(freq, to: &data)
        appendF32LE(q, to: &data)
    }

    private static func sanitizeFloat(_ value: Double, range: ClosedRange<Double>) throws -> Float {
        guard value.isFinite else {
            throw DriverError.malformedResponse("non-finite EQ float")
        }
        return Float(min(range.upperBound, max(range.lowerBound, value)))
    }

    // MARK: - Touch / Pinch / Button Gestures (`0xC018` / `0xF003`)

    public struct RawGestureTuple: Equatable, Sendable {
        public let device: UInt8
        public let button: UInt8
        public let gesture: UInt8
        public let operation: UInt8

        public init(device: UInt8, button: UInt8, gesture: UInt8, operation: UInt8) {
            self.device = device
            self.button = button
            self.gesture = gesture
            self.operation = operation
        }
    }

    public static func parseGestureTuples(_ payload: Data) -> [RawGestureTuple]? {
        let bytes = [UInt8](payload)
        guard let countByte = bytes.first else { return nil }
        let count = Int(countByte)
        guard bytes.count >= 1 + count * 4 else { return nil }
        return (0..<count).map { i in
            let base = 1 + i * 4
            return RawGestureTuple(
                device: bytes[base],
                button: bytes[base + 1],
                gesture: bytes[base + 2],
                operation: bytes[base + 3]
            )
        }
    }

    public static func encodeGestureTuples(_ tuples: [RawGestureTuple]) -> Data {
        var out = Data([UInt8(tuples.count)])
        for t in tuples {
            out.append(contentsOf: [t.device, t.button, t.gesture, t.operation])
        }
        return out
    }

    public static func toButtonBinding(_ tuple: RawGestureTuple) -> ButtonBinding? {
        guard let side = mapSide(tuple.device),
              let input = mapInput(tuple.button),
              let gesture = mapGesture(tuple.gesture) else { return nil }
        return ButtonBinding(side: side, input: input, gesture: gesture, action: mapAction(tuple.operation))
    }

    public static func toRawTuple(_ binding: ButtonBinding) -> RawGestureTuple? {
        guard let dev = wireSide(binding.side),
              let btn = wireInput(binding.input),
              let gest = wireGesture(binding.gesture),
              let op = wireAction(binding.action) else { return nil }
        return RawGestureTuple(device: dev, button: btn, gesture: gest, operation: op)
    }

    public static let standardAllowedActions: [ButtonAction] = [
        .none, .playPause, .previousTrack, .nextTrack,
        .noiseControlCycle, .voiceAssistant, .volumeUp, .volumeDown, .lowLatencyToggle,
    ]

    private static func mapSide(_ byte: UInt8) -> ControlSide? {
        switch byte {
        case 0x02: .left
        case 0x03: .right
        case 0x04: .caseUnit
        case 0x06, 0x07: .headset
        default: nil
        }
    }

    private static func wireSide(_ side: ControlSide) -> UInt8? {
        switch side {
        case .left: 0x02
        case .right: 0x03
        case .caseUnit: 0x04
        case .headset: 0x06
        case .both: nil
        }
    }

    private static func mapInput(_ byte: UInt8) -> ControlInput? {
        switch byte {
        case 0x01: .pinchStem
        case 0x05: .slider
        case 0x08: .button
        case 0x0A: .dial
        default: nil
        }
    }

    private static func wireInput(_ input: ControlInput) -> UInt8? {
        switch input {
        case .pinchStem, .touchSurface: 0x01
        case .slider: 0x05
        case .button: 0x08
        case .dial: 0x0A
        }
    }

    private static func mapGesture(_ byte: UInt8) -> ControlGesture? {
        switch byte {
        case 0x01: .singleTap
        case 0x02: .doubleTap
        case 0x03: .tripleTap
        case 0x05: .swipeUp
        case 0x07: .hold
        case 0x09: .doubleTapHold
        case 0x0A: .rotate
        default: nil
        }
    }

    private static func wireGesture(_ gesture: ControlGesture) -> UInt8? {
        switch gesture {
        case .singleTap, .shortPress: 0x01
        case .doubleTap, .doublePress: 0x02
        case .tripleTap, .triplePress: 0x03
        case .swipeUp, .swipeDown: 0x05
        case .hold, .longPress: 0x07
        case .doubleTapHold: 0x09
        case .rotate: 0x0A
        default: nil
        }
    }

    public static func mapAction(_ byte: UInt8) -> ButtonAction {
        switch byte {
        case 0x01: .none
        case 0x02: .playPause
        case 0x08: .previousTrack
        case 0x09: .nextTrack
        case 0x0A: .noiseControlCycle
        case 0x0B: .voiceAssistant
        case 0x11: .lowLatencyToggle
        case 0x12: .volumeUp
        case 0x13: .volumeDown
        case 0x17: .volumeControl
        case 0x19, 0x1D: .muteMicrophone
        default: .custom(id: String(format: "0x%02X", byte), title: "Action 0x\(String(format: "%02X", byte))")
        }
    }

    public static func wireAction(_ action: ButtonAction) -> UInt8? {
        switch action {
        case .none: return 0x01
        case .playPause: return 0x02
        case .previousTrack: return 0x08
        case .nextTrack: return 0x09
        case .noiseControlCycle, .ambientSoundControl: return 0x0A
        case .voiceAssistant: return 0x0B
        case .lowLatencyToggle: return 0x11
        case .volumeUp: return 0x12
        case .volumeDown: return 0x13
        case .volumeControl: return 0x17
        case .muteMicrophone: return 0x19
        case .custom(let id, _):
            if id.lowercased().hasPrefix("0x") { return UInt8(id.dropFirst(2), radix: 16) }
            return UInt8(id)
        default: return nil
        }
    }

    // MARK: - Wear Detection (`0xC00E` / `0xF004`)

    public static func parseWearDetection(_ payload: Data) -> Bool? {
        let bytes = [UInt8](payload)
        // Pairs `(featureId, enable)` or `[count, featureId, enable]`
        if bytes.count >= 3, bytes[0] >= 1, bytes.count == 1 + Int(bytes[0]) * 2 {
            for i in 0..<Int(bytes[0]) where bytes[1 + i * 2] == 0x01 {
                return bytes[2 + i * 2] == 0x01
            }
        }
        var idx = 0
        while idx + 1 < bytes.count {
            if bytes[idx] == 0x01 { return bytes[idx + 1] == 0x01 }
            idx += 2
        }
        return nil
    }

    // MARK: - Multipoint (`0xC027`, `0xC028`, `0xF01A`, `0xF01B`)

    public static func parseMultipointList(_ payload: Data) -> [MultipointDevice]? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 3 else { return nil }
        let devCount = Int(bytes[2])
        var idx = 3
        var devices: [MultipointDevice] = []
        for _ in 0..<devCount {
            // connectState(1) + ownerState(1) + mac(6) + nameLen(1) + nameUTF8
            guard idx + 9 <= bytes.count else { break }
            let connectState = bytes[idx]
            let macBytes = Array(bytes[(idx + 2)..<(idx + 8)])
            let nameLen = Int(bytes[idx + 8])
            guard idx + 9 + nameLen <= bytes.count else { break }
            let name = String(bytes: bytes[(idx + 9)..<(idx + 9 + nameLen)], encoding: .utf8) ?? "Bluetooth Device"
            let mac = macBytes.map { String(format: "%02X", $0) }.joined(separator: ":")
            devices.append(MultipointDevice(
                id: mac,
                name: name,
                connected: connectState != 0,
                isCurrentSource: connectState == 2
            ))
            idx += 9 + nameLen
        }
        return devices
    }

    public static func encodeMultipointHost(connect: Bool, mac: String) -> Data? {
        guard let macBytes = parseMAC(mac) else { return nil }
        return Data([connect ? 0x01 : 0x00] + macBytes)
    }

    // MARK: - Ultra Bass (`0xC04E` / `0xF051`) & Spatial (`0xC04F` / `0xF052`)

    public static func parseUltraBass(_ payload: Data) -> Int? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 2 else { return nil }
        if bytes[0] == 0 { return 0 }
        return min(5, max(1, Int(bytes[1])))
    }

    public static func encodeUltraBass(level: Int) -> Data {
        if level <= 0 { return Data([0x00, 0x01]) }
        return Data([0x01, UInt8(min(5, max(1, level)))])
    }

    public static func parseSpatialAudio(_ payload: Data) -> SpatialAudioMode? {
        let bytes = [UInt8](payload)
        guard !bytes.isEmpty else { return nil }
        if bytes[0] == 0 { return .off }
        if bytes.count >= 2, bytes[1] != 0 { return .headTracking }
        return .fixed
    }

    public static func encodeSpatialAudio(_ mode: SpatialAudioMode) -> Data {
        switch mode {
        case .off: Data([0x00, 0x00])
        case .fixed: Data([0x01, 0x00])
        case .headTracking: Data([0x01, 0x01])
        }
    }

    // MARK: - Helpers

    public static func parseMAC(_ string: String) -> [UInt8]? {
        let cleaned = string.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        guard cleaned.count == 12 else { return nil }
        var bytes: [UInt8] = []
        var idx = cleaned.startIndex
        for _ in 0..<6 {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return bytes
    }

    private static func readF32LE(_ bytes: [UInt8], at offset: Int) -> Float {
        let bits = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        return Float(bitPattern: bits)
    }

    private static func appendF32LE(_ value: Float, to data: inout Data) {
        let bits = value.bitPattern
        data.append(UInt8(bits & 0xFF))
        data.append(UInt8((bits >> 8) & 0xFF))
        data.append(UInt8((bits >> 16) & 0xFF))
        data.append(UInt8((bits >> 24) & 0xFF))
    }
}
