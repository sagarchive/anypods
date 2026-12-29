import Foundation

/// Safety guard for Bose BMAP commands (`docs/re/bose.md` Risks).
/// Blocks factory reset (`07 05`), ship mode (`07 06`), clear paired list (`04 07`),
/// firmware update (`FBlock 0x03`), hearing-aid WDRC (`0x0C`), and debug/experimental blocks.
public enum BoseSafetyGuard {
    public static let blockedFBlocks: Set<UInt8> = [
        0x03, // FirmwareUpdate
        0x08, // Debug
        0x0C, // HearingAssistance (WDRC amplification)
        0x13, // Experimental
        0x16, // Print
    ]

    public static func isBlocked(fblock: UInt8, function: UInt8) -> Bool {
        if blockedFBlocks.contains(fblock) { return true }
        if fblock == 0x07 && (function == 0x05 || function == 0x06) { return true } // FactoryDefault / ShipMode
        if fblock == 0x04 && function == 0x07 { return true } // ClearDeviceList
        return false
    }

    public static func assertAllowed(fblock: UInt8, function: UInt8) throws {
        if isBlocked(fblock: fblock, function: function) {
            throw DriverError.deviceRejected(
                "Blocked unsafe Bose BMAP command [\(String(format: "%02X", fblock)).\(String(format: "%02X", function))]"
            )
        }
    }
}

/// Bose BMAP (Bose Mobile App Protocol) codec and payload helpers (`docs/re/bose.md`).
/// Header: `[fblock:u8, function:u8, (dev<<6)|(port<<4)|op:u8, len:u8, payload...]`.
public enum BoseBMAPCodec {
    public static let sppServiceUUID = "00001101-0000-1000-8000-00805F9B34FB"
    /// Bose vendor service UUID: bosectl keys control-channel discovery on this service,
    /// and bose-rfcomm reads the RFCOMM channel from its SDP record. Preferred over the
    /// generic SPP UUID; `00001101` remains the fallback. Source: bosectl / bose-rfcomm
    /// captures on real headsets; unverified on our side.
    public static let vendorServiceUUID = "00000000-DECA-FADE-DECA-DEAFDECACAFF"
    /// RFCOMM service UUIDs in preference order: Bose vendor UUID first, generic SPP last.
    public static let serviceUUIDs = [vendorServiceUUID, sppServiceUUID]
    public static let bleEndpoint = BLEEndpointDescriptor(
        serviceUUID: "0000FEBE-0000-0000-0000-000000000000",
        writeCharacteristicUUID: "C65B8F2F-AEE2-4C89-B758-BC4892D6F2D8",
        notifyCharacteristicUUID: "C65B8F2F-AEE2-4C89-B758-BC4892D6F2D8"
    )

    public enum Op: UInt8, Sendable {
        case set = 0x00
        case get = 0x01
        case setGet = 0x02
        case status = 0x03
        case error = 0x04
        case start = 0x05
        case result = 0x06
        case processing = 0x07
    }

    public enum FBlock {
        public static let productInfo: UInt8 = 0x00
        public static let settings: UInt8 = 0x01
        public static let status: UInt8 = 0x02
        public static let deviceManagement: UInt8 = 0x04
        public static let audioManagement: UInt8 = 0x05
        public static let control: UInt8 = 0x07
        public static let audioModes: UInt8 = 0x1F
    }

    public struct Packet: Equatable, Sendable {
        public let fblock: UInt8
        public let function: UInt8
        public let op: UInt8
        public let payload: [UInt8]

        public init(fblock: UInt8, function: UInt8, op: Op, payload: [UInt8] = []) {
            self.fblock = fblock
            self.function = function
            self.op = op.rawValue
            self.payload = payload
        }

        public init(fblock: UInt8, function: UInt8, rawOp: UInt8, payload: [UInt8] = []) {
            self.fblock = fblock
            self.function = function
            self.op = rawOp & 0x0F
            self.payload = payload
        }

        public var operatorKind: Op? { Op(rawValue: op) }
    }

    public static func encode(_ packet: Packet) -> Data {
        let len = UInt8(min(255, packet.payload.count))
        return Data([packet.fblock, packet.function, packet.op & 0x0F, len] + packet.payload.prefix(Int(len)))
    }

    // MARK: - Error formatting

    public static func describeError(_ payload: [UInt8]) -> String {
        guard let code = payload.first else { return "unknown BMAP error" }
        switch code {
        case 0x01: return "invalid length"
        case 0x03: return "function block not supported"
        case 0x04: return "function not supported"
        case 0x05: return "operator not supported"
        case 0x06: return "invalid data"
        case 0x0A: return "invalid state"
        case 0x0C: return "device busy"
        case 0x14: return "requires Bose sign-in / authenticated transport (0x14)"
        default: return String(format: "BMAP error 0x%02X", code)
        }
    }

    // MARK: - Bitmask helpers (`00 02` / `00 04`)

    /// Parses Bose BMAP capability bitmask bytes (`00 02` FBlocks, `00 04` Functions).
    /// The headset sends the mask as one big-endian number: bit n (capability id n) is
    /// counted from the least-significant bit of the LAST byte. For a payload of k bytes,
    /// byte i covers ids (k-1-i)*8 ... (k-1-i)*8+7.
    /// Real example from a QC35 (fw 3.0.3): payload `03 3F` means ids {0, 1, 2, 3, 4, 5, 8, 9}
    /// — byte 0 `03` yields ids 8, 9; byte 1 `3F` yields ids 0-5.
    /// Sources: bose-rfcomm and bosectl captures on real headsets; unverified on our side.
    /// The `01 09` button-mapping parser reads its supported/unavailable masks through this
    /// helper, so both use the same big-endian rule.
    public static func parseBitmaskIndices(_ payload: [UInt8]) -> Set<UInt8> {
        var result: Set<UInt8> = []
        let count = payload.count
        for (byteIndex, byte) in payload.enumerated() {
            let base = (count - 1 - byteIndex) * 8
            for bit in 0..<8 where (byte & (1 << bit)) != 0 {
                let id = base + bit
                if id <= 255 { result.insert(UInt8(id)) }
            }
        }
        return result
    }

    // MARK: - Battery (`02 02`), Charger (`02 05`), In-Ear (`02 09`)

    /// Two-source confirmed with `bosectl`: earbud battery is keyed by component ID
    /// (`0=Single, 1=Right, 2=Left, 3=Case, 4=Combined`), not position.
    public static func parseBattery(_ payload: [UInt8], charging: Bool? = nil) -> BatterySnapshot? {
        guard !payload.isEmpty else { return nil }
        if payload.count <= 4 {
            let pct = Int(payload[0])
            guard pct <= 100 else { return nil }
            let compId: UInt8 = payload.count == 4 ? payload[3] : 0
            switch compId {
            case 1: return BatterySnapshot(right: pct, isRightCharging: charging)
            case 2: return BatterySnapshot(left: pct, isLeftCharging: charging)
            case 3: return BatterySnapshot(caseLevel: pct, isCaseCharging: charging)
            default: return BatterySnapshot(device: pct, isCharging: charging)
            }
        }
        var left: Int?, right: Int?, caseLevel: Int?, device: Int?
        var idx = 0
        while idx + 3 < payload.count {
            let pct = Int(payload[idx])
            let compId = payload[idx + 3]
            if pct <= 100 {
                switch compId {
                case 1: right = pct
                case 2: left = pct
                case 3: caseLevel = pct
                case 0, 4: device = pct
                default: break
                }
            }
            idx += 4
        }
        let snap = BatterySnapshot(
            left: left, right: right, caseLevel: caseLevel, device: device,
            isCharging: charging
        )
        return snap.isEmpty ? nil : snap
    }

    public static func parseInEar(_ payload: [UInt8]) -> WearStatus? {
        guard let flags = payload.first else { return nil }
        let left = (flags & 0x01) != 0
        let right = (flags & 0x02) != 0
        switch (left, right) {
        case (true, true): return .worn
        case (true, false): return .leftOnly
        case (false, true): return .rightOnly
        case (false, false): return .notWorn
        }
    }

    // MARK: - Noise Control: CNC (`01 05`), ANR (`01 06`), AudioModes (`1F 06`)

    /// Two-source confirmed with `bosectl`: CNC wire value is **inverted** (`0 = max ANC`,
    /// `maxSteps - 1` = max ambient). Valid wire values are `0 ..< maxSteps`; `maxSteps`
    /// itself is out of range. Source: bosectl captures on real headsets; unverified on our side.
    public struct CNCState: Equatable, Sendable {
        public let maxSteps: Int
        public let wireLevel: Int
        public let enabled: Bool

        public var mode: NoiseControlMode {
            if !enabled { return .off }
            return wireLevel >= max(1, maxSteps / 2) ? .transparency : .noiseCancellation
        }
    }

    /// Parses the `01 05` GET reply `[count, current, flags]`. `count` is the number of
    /// valid levels (maxSteps); the highest valid wire level is maxSteps - 1.
    public static func parseCNC(_ payload: [UInt8]) -> CNCState? {
        guard payload.count >= 3 else { return nil }
        let maxSteps = Int(payload[0])
        let cur = Int(payload[1])
        let enabled = (payload[2] & 0x01) != 0
        return CNCState(maxSteps: maxSteps, wireLevel: cur, enabled: enabled)
    }

    public static func parseANR(_ payload: [UInt8]) -> NoiseControlMode? {
        guard let mode = payload.first else { return nil }
        switch mode {
        case 0: return .off
        case 1, 3: return .noiseCancellation
        case 2: return .windReduction
        default: return nil
        }
    }

    public static func wireANR(for mode: NoiseControlMode) -> UInt8? {
        switch mode {
        case .off: 0
        case .noiseCancellation: 1
        case .windReduction: 2
        case .transparency, .adaptive: nil
        }
    }

    public struct AudioModeConfig: Equatable, Sendable {
        public let index: UInt8
        public let promptByte1: UInt8
        public let promptByte2: UInt8
        public let name: String
        public let cncLevel: UInt8
        public let autoCnc: UInt8
        public let spatialAudio: UInt8?
        public let windBlock: UInt8?
        public let ancEnabled: UInt8?
    }

    public static func parseAudioModeConfig(_ payload: [UInt8]) -> AudioModeConfig? {
        guard payload.count >= 44 else { return nil }
        let nameSlice = payload[6..<38].prefix(while: { $0 != 0 })
        let name = String(bytes: nameSlice, encoding: .utf8) ?? "Mode \(payload[0])"
        return AudioModeConfig(
            index: payload[0],
            promptByte1: payload[1],
            promptByte2: payload[2],
            name: name,
            cncLevel: payload[42],
            autoCnc: payload[43],
            spatialAudio: payload.count > 44 ? payload[44] : nil,
            windBlock: payload.count > 46 ? payload[46] : nil,
            ancEnabled: payload.count > 47 ? payload[47] : nil
        )
    }

    /// Exact `1F 06 02` SetGet write layout confirmed in `FBlockAudioModesKt.createAudioModesConfigSetGetPayload`
    /// and `AudioModesModeConfigSetGetPacket$Companion.getModeName$messages_release`.
    public static func encodeAudioModeSetGet(_ config: AudioModeConfig) -> [UInt8] {
        var nameBuf = [UInt8](repeating: 0, count: 32)
        let utf8 = Array(config.name.utf8.prefix(31))
        for (i, b) in utf8.enumerated() { nameBuf[i] = b }
        var out: [UInt8] = [config.index, config.promptByte1, config.promptByte2]
        out.append(contentsOf: nameBuf)
        out.append(config.cncLevel)
        out.append(config.autoCnc)
        if let spatial = config.spatialAudio {
            out.append(spatial)
            out.append(config.windBlock ?? 0x00)
        } else if let wind = config.windBlock {
            out.append(0x00) // SpatialDisabled
            out.append(wind)
        }
        if let anc = config.ancEnabled {
            out.append(anc)
        }
        return out
    }

    // MARK: - Equalizer (`01 07` via SETGET)

    public struct RangeBand: Equatable, Sendable {
        public let minStep: Int
        public let maxStep: Int
        public let currentStep: Int
        public let bandID: UInt8

        public var label: String {
            switch bandID {
            case 0: "Bass"
            case 1: "Mid"
            case 2: "Treble"
            case 3: "Low Mid"
            case 4: "High Mid"
            default: "Band \(bandID)"
            }
        }
    }

    public static func parseEQBands(_ payload: [UInt8]) -> [RangeBand]? {
        guard payload.count >= 4, payload.count % 4 == 0 else { return nil }
        var bands: [RangeBand] = []
        var idx = 0
        while idx + 3 < payload.count {
            bands.append(RangeBand(
                minStep: Int(Int8(bitPattern: payload[idx])),
                maxStep: Int(Int8(bitPattern: payload[idx + 1])),
                currentStep: Int(Int8(bitPattern: payload[idx + 2])),
                bandID: payload[idx + 3]
            ))
            idx += 4
        }
        return bands
    }

    // MARK: - Action Buttons & Shortcuts (`01 09` via SETGET)

    public struct RawActionButton: Equatable, Sendable {
        public let buttonID: UInt8
        public let eventType: UInt8
        public let currentMode: UInt8
        public let allowedModes: [UInt8]
        public let unavailableModes: Set<UInt8>

        public var side: ControlSide {
            switch buttonID {
            case 0x03: .right
            case 0x04: .left
            default: .headset
            }
        }

        public var input: ControlInput {
            switch buttonID {
            case 0x03, 0x04, 0x80: .touchSurface
            default: .button
            }
        }

        public var gesture: ControlGesture {
            switch buttonID {
            case 0x03, 0x04, 0x80: .hold
            default: .shortPress
            }
        }
    }

    public static func parseActionButton(_ payload: [UInt8]) -> RawActionButton? {
        guard payload.count >= 7 else { return nil }
        let buttonID = payload[0]
        let eventType = payload[1]
        let currentMode = payload[2]
        let supported = parseBitmaskIndices(Array(payload[3..<7]))
        let unavail: Set<UInt8> = payload.count >= 11 ? parseBitmaskIndices(Array(payload[7..<11])) : []
        let allowed = supported.subtracting(unavail).sorted()
        return RawActionButton(
            buttonID: buttonID,
            eventType: eventType,
            currentMode: currentMode,
            allowedModes: allowed,
            unavailableModes: unavail
        )
    }

    public static func mapActionButtonMode(_ mode: UInt8) -> ButtonAction {
        switch mode {
        case 0x00, 0x0E: .none
        case 0x01, 0x1B: .voiceAssistant
        case 0x02, 0x11: .noiseControlCycle
        case 0x04: .playPause
        case 0x0A: .nextTrack
        case 0x0B: .previousTrack
        case 0x10: .quickAccess
        default: .custom(id: String(format: "0x%02X", mode), title: "Bose Action 0x\(String(format: "%02X", mode))")
        }
    }

    public static func wireActionButtonMode(_ action: ButtonAction, allowed: [UInt8]) -> UInt8? {
        switch action {
        case .none: return allowed.contains(0x0E) ? 0x0E : (allowed.contains(0x00) ? 0x00 : 0x00)
        case .voiceAssistant: return allowed.contains(0x01) ? 0x01 : 0x1B
        case .noiseControlCycle, .ambientSoundControl: return allowed.contains(0x11) ? 0x11 : 0x02
        case .playPause: return 0x04
        case .nextTrack: return 0x0A
        case .previousTrack: return 0x0B
        case .quickAccess: return 0x10
        case .custom(let id, _):
            if id.lowercased().hasPrefix("0x") { return UInt8(id.dropFirst(2), radix: 16) }
            return UInt8(id)
        default: return nil
        }
    }

    // MARK: - Multipoint (`04 04`)

    public static func parseDeviceList(_ payload: [UInt8]) -> [MultipointDevice]? {
        guard !payload.isEmpty, (payload.count - 1) % 6 == 0 else { return nil }
        let connMask = payload[0]
        let count = (payload.count - 1) / 6
        return (0..<count).map { idx in
            let base = 1 + idx * 6
            let mac = payload[base..<(base + 6)].map { String(format: "%02X", $0) }.joined(separator: ":")
            let isConnected = idx < 8 && (connMask & (1 << idx)) != 0
            return MultipointDevice(id: mac, name: mac, connected: isConnected, isCurrentSource: false)
        }
    }

    // MARK: - Spatial (`05 0F`) & Sidetone (`01 0B`)

    public static func parseSpatial(_ payload: [UInt8]) -> SpatialAudioMode? {
        guard let raw = payload.first else { return nil }
        switch raw {
        case 0: return .off
        case 1: return .fixed
        case 2: return .headTracking
        default: return nil
        }
    }

    public static func wireSpatial(_ mode: SpatialAudioMode) -> UInt8 {
        switch mode {
        case .off: 0
        case .fixed: 1
        case .headTracking: 2
        }
    }
}

/// Reassembles BMAP 4-byte-header packets from RFCOMM/BLE byte chunks.
public struct BoseBMAPReassembler: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    public mutating func reset() { buffer.removeAll() }

    public mutating func feed(_ chunk: Data) -> [BoseBMAPCodec.Packet] {
        buffer.append(contentsOf: chunk)
        var packets: [BoseBMAPCodec.Packet] = []
        while buffer.count >= 4 {
            let len = Int(buffer[3])
            let total = 4 + len
            guard buffer.count >= total else { break }
            let pkt = BoseBMAPCodec.Packet(
                fblock: buffer[0],
                function: buffer[1],
                rawOp: buffer[2],
                payload: Array(buffer[4..<total])
            )
            buffer.removeFirst(total)
            packets.append(pkt)
        }
        return packets
    }
}
