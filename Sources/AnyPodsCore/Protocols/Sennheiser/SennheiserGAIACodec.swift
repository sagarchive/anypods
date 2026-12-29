import Foundation

/// Safety guard for Sennheiser GAIA v3 PDUs (`docs/re/sennheiser.md` Risks).
/// Blocks factory reset (`0495 0040`), delete-all-paired (`0495 1406`), proximity sensor
/// calibration (`0495 080F`), reboot (`0495 060F`), role switch (`0495 1C00`), OTA (`0495 02xx`
/// / `001D 0Cxx`), and panic-log erase (`001D 0804`).
public enum SennheiserSafetyGuard {
    public static func isBlocked(vendorID: UInt16, pduHeader: UInt16) -> Bool {
        let baseHeader = pduHeader & 0xFE7F // strip pduType bits 8..7
        if vendorID == 0x0495 {
            if baseHeader == 0x0040 { return true } // Service_FactoryReset
            if baseHeader == 0x060F { return true } // Reboot
            if baseHeader == 0x080F { return true } // Debug_SmartPauseSensorCalibrationStart
            if baseHeader == 0x0817 { return true } // LowLatencySet — momentum-control refuses to send it; unverified on our side
            if baseHeader == 0x1403 { return true } // Multipoint_DisconnectDevice — momentum-control refuses to send it; unverified on our side
            if baseHeader == 0x1405 { return true } // Multipoint_ForgetDevice — momentum-control refuses to send it; unverified on our side
            if baseHeader == 0x1406 { return true } // PairedDevicesDeleteList
            if baseHeader == 0x1C00 { return true } // EnforceRoleSwitch
            let featureID = (baseHeader >> 9) & 0x7F
            if featureID == 0x01 { return true } // 0495 02xx OTA upgrade
        }
        if vendorID == 0x001D {
            if baseHeader == 0x0804 { return true } // Debug_ErasePanicLog
            let featureID = (baseHeader >> 9) & 0x7F
            if featureID == 0x06 { return true } // 001D 0Cxx OTA upgrade
        }
        return false
    }

    public static func assertAllowed(vendorID: UInt16, pduHeader: UInt16) throws {
        if isBlocked(vendorID: vendorID, pduHeader: pduHeader) {
            throw DriverError.deviceRejected(
                String(format: "Blocked unsafe Sennheiser GAIA PDU %04X %04X", vendorID, pduHeader)
            )
        }
    }
}

/// Sennheiser GAIA v3 codec and payload helpers (`docs/re/sennheiser.md`).
/// Inner PDU (Big-Endian): `[vendorId:u16BE, pduHeader:u16BE, payload...]`.
/// RFCOMM SPP wrapper: `[0xFF, 0x03, flags, payloadLen, PDU..., (optional xor8)]`.
public enum SennheiserGAIACodec {
    public static let rfcommServiceUUID = "A2129FF3-081B-4C45-8AFE-469D9C4842EC"
    public static let bleWriteUUID = "6333133B-23C1-11E5-B696-FEFF819CDC9F"
    public static let bleReadUUID = "6333133C-23C1-11E5-B696-FEFF819CDC9F"
    public static let bleEndpointFDCE = BLEEndpointDescriptor(
        serviceUUID: "0000FDCE-0000-1000-8000-00805F9B34FB",
        writeCharacteristicUUID: bleWriteUUID,
        notifyCharacteristicUUID: bleReadUUID
    )
    public static let bleEndpointFCFE = BLEEndpointDescriptor(
        serviceUUID: "0000FCFE-0000-1000-8000-00805F9B34FB",
        writeCharacteristicUUID: bleWriteUUID,
        notifyCharacteristicUUID: bleReadUUID
    )

    public static let vendorSennheiser: UInt16 = 0x0495
    public static let vendorQualcomm: UInt16 = 0x001D

    public enum PDUType: UInt8, Sendable {
        case command = 0b00
        case notification = 0b01
        case response = 0b10
        case error = 0b11
    }

    public struct PDU: Equatable, Sendable {
        public let vendorID: UInt16
        public let header: UInt16
        public let payload: [UInt8]

        public init(vendorID: UInt16 = SennheiserGAIACodec.vendorSennheiser, header: UInt16, payload: [UInt8] = []) {
            self.vendorID = vendorID
            self.header = header
            self.payload = payload
        }

        public var pduType: PDUType {
            PDUType(rawValue: UInt8((header >> 7) & 0x03)) ?? .command
        }

        public var baseHeader: UInt16 { header & 0xFE7F }

        public func isResponse(to command: PDU) -> Bool {
            vendorID == command.vendorID
                && baseHeader == command.baseHeader
                && (pduType == .response || pduType == .error)
        }
    }

    public static func encodeRawPDU(_ pdu: PDU) -> Data {
        var bytes: [UInt8] = [
            UInt8(pdu.vendorID >> 8), UInt8(pdu.vendorID & 0xFF),
            UInt8(pdu.header >> 8), UInt8(pdu.header & 0xFF),
        ]
        bytes.append(contentsOf: pdu.payload)
        return Data(bytes)
    }

    public static func decodeRawPDU(_ data: Data) -> PDU? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        let vendor = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let header = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        return PDU(vendorID: vendor, header: header, payload: Array(bytes[4...]))
    }

    public static func encodeSPPFrame(_ pdu: PDU, includeChecksum: Bool = false) -> Data {
        let extendedLen = pdu.payload.count > 254
        let version: UInt8 = extendedLen ? 0x04 : 0x03
        var flags: UInt8 = 0
        if includeChecksum { flags |= 0x01 }
        if extendedLen { flags |= 0x02 }

        var frame: [UInt8] = [0xFF, version, flags]
        if extendedLen {
            frame.append(UInt8((pdu.payload.count >> 8) & 0xFF))
            frame.append(UInt8(pdu.payload.count & 0xFF))
        } else {
            frame.append(UInt8(pdu.payload.count))
        }
        frame.append(contentsOf: [
            UInt8(pdu.vendorID >> 8), UInt8(pdu.vendorID & 0xFF),
            UInt8(pdu.header >> 8), UInt8(pdu.header & 0xFF),
        ])
        frame.append(contentsOf: pdu.payload)
        if includeChecksum {
            frame.append(frame.reduce(0, ^))
        }
        return Data(frame)
    }

    // MARK: - Battery (`0495 0603` / `0602`) & Wear (`0495 0402`)

    public static func parseBattery(_ payload: [UInt8], charging: [UInt8] = []) -> BatterySnapshot? {
        guard !payload.isEmpty else { return nil }
        let chg0: Bool? = charging.first.map { $0 == 1 }
        let chg1: Bool? = charging.count >= 2 ? (charging[1] == 1) : nil
        if payload.count == 1 || (payload.count == 2 && payload[1] == 0 && charging.count <= 1) {
            let pct = Int(payload[0])
            guard pct <= 100 else { return nil }
            return BatterySnapshot(device: pct, isCharging: chg0)
        }
        let left = payload[0] <= 100 ? Int(payload[0]) : nil
        let right = payload.count >= 2 && payload[1] <= 100 ? Int(payload[1]) : nil
        let caseLvl = payload.count >= 3 && payload[2] <= 100 ? Int(payload[2]) : nil
        let snap = BatterySnapshot(
            left: left, right: right, caseLevel: caseLvl,
            isLeftCharging: chg0, isRightCharging: chg1
        )
        return snap.isEmpty ? nil : snap
    }

    public static func parseWearState(_ payload: [UInt8]) -> WearStatus? {
        guard !payload.isEmpty else { return nil }
        if payload.count == 1 {
            return mapSingleWear(payload[0])
        }
        let l = mapSingleWear(payload[0])
        let r = mapSingleWear(payload[1])
        if l == .worn && r == .worn { return .worn }
        if l == .worn { return .leftOnly }
        if r == .worn { return .rightOnly }
        if l == .inCase && r == .inCase { return .inCase }
        if l == .notWorn || r == .notWorn { return .notWorn }
        return .unknown
    }

    private static func mapSingleWear(_ byte: UInt8) -> WearStatus {
        switch byte {
        case 1: .inCase
        case 2: .notWorn
        case 3: .worn
        default: .unknown
        }
    }

    // MARK: - 5-Band Gen2 EQ (`0495 1000` / `1001` / `1002`, centibels = 0.1 dB)

    public struct EQConfig: Equatable, Sendable {
        public let bandCount: Int
        public let minCentibels: Int
        public let maxCentibels: Int
    }

    public static let fiveBandLabels = ["63 Hz", "250 Hz", "1 kHz", "4 kHz", "8 kHz"]

    public static func parseEQConfig(_ payload: [UInt8]) -> EQConfig? {
        guard payload.count >= 3 else { return nil }
        let count = Int(payload[0])
        let minCB = Int(Int8(bitPattern: payload[1]))
        let maxCB = Int(Int8(bitPattern: payload[2]))
        guard count > 0, count <= 10, minCB < maxCB else { return nil }
        return EQConfig(bandCount: count, minCentibels: minCB, maxCentibels: maxCB)
    }

    public static func centibels(fromDb gainDb: Double, config: EQConfig) -> Int8 {
        let raw = Int((gainDb * 10.0).rounded())
        let clamped = min(config.maxCentibels, max(config.minCentibels, raw))
        return Int8(clamping: clamped)
    }

    // MARK: - MMI Touch / Button Remapping (`0495 1600` / `1601`)

    public static func mapMMISide(_ buttonNo: UInt8) -> ControlSide? {
        switch buttonNo {
        case 0x00: .right
        case 0x01: .left
        default: nil
        }
    }

    public static func wireMMISide(_ side: ControlSide) -> UInt8? {
        switch side {
        case .right, .headset: 0x00
        case .left: 0x01
        default: nil
        }
    }

    public static func mapMMIPattern(_ pattern: UInt8) -> ControlGesture? {
        switch pattern {
        case 0x00: .repeatTap
        case 0x01: .singleTap
        case 0x02: .doubleTap
        case 0x03: .tripleTap
        case 0x04: .hold
        default: nil
        }
    }

    public static func wireMMIPattern(_ gesture: ControlGesture) -> UInt8? {
        switch gesture {
        case .repeatTap: 0x00
        case .singleTap: 0x01
        case .doubleTap: 0x02
        case .tripleTap: 0x03
        case .hold, .longPress: 0x04
        default: nil
        }
    }

    public static func mapMMIFunction(_ fn: UInt8) -> ButtonAction {
        switch fn {
        case 0x00: .none
        case 0x01: .playPause
        case 0x02: .nextTrack
        case 0x03: .previousTrack
        case 0x04: .volumeUp
        case 0x05: .volumeDown
        case 0x06: .ambientSoundControl
        case 0x07: .voiceAssistant
        case 0x09, 0x12: .noiseControlCycle
        case 0x11: .lowLatencyToggle
        default: .custom(id: String(format: "0x%02X", fn), title: "MMI 0x\(String(format: "%02X", fn))")
        }
    }

    public static func wireMMIFunction(_ action: ButtonAction, gesture: ControlGesture) -> UInt8? {
        // Confirmed in `docs/re/sennheiser.md` Risks: VOLUME_UP/VOLUME_DOWN are only valid on LONG_PRESS (`0x04`).
        if (action == .volumeUp || action == .volumeDown) && gesture != .hold && gesture != .longPress {
            return nil
        }
        switch action {
        case .none: return 0x00
        case .playPause: return 0x01
        case .nextTrack: return 0x02
        case .previousTrack: return 0x03
        case .volumeUp: return 0x04
        case .volumeDown: return 0x05
        case .ambientSoundControl: return 0x06
        case .voiceAssistant: return 0x07
        case .noiseControlCycle: return 0x12
        case .lowLatencyToggle: return 0x11
        case .custom(let id, _):
            if id.lowercased().hasPrefix("0x") { return UInt8(id.dropFirst(2), radix: 16) }
            return UInt8(id)
        default: return nil
        }
    }

    // MARK: - Codec & Sample Rate (`0495 0800` / `081A`) & Firmware (`0495 1201`)

    public static func parseCodecName(_ byte: UInt8) -> String {
        switch byte {
        case 0: "SBC"
        case 1: "AAC"
        case 2: "aptX"
        case 3: "aptX LL"
        case 4: "MP3"
        case 5: "aptX HD"
        case 6: "FastStream"
        case 7: "LHDC"
        case 8: "aptX Adaptive"
        case 9: "aptX Lossless"
        case 10: "LC3"
        default: "Unknown"
        }
    }

    public static func parseSampleRateHz(_ payload: [UInt8]) -> Int? {
        guard payload.count >= 4 else { return nil }
        let hz = (UInt32(payload[0]) << 24)
            | (UInt32(payload[1]) << 16)
            | (UInt32(payload[2]) << 8)
            | UInt32(payload[3])
        return hz > 0 ? Int(hz) : nil
    }

    public static func parseFirmwareVersion(_ payload: [UInt8]) -> String? {
        guard payload.count >= 6 else { return nil }
        let maj = (UInt16(payload[0]) << 8) | UInt16(payload[1])
        let min = (UInt16(payload[2]) << 8) | UInt16(payload[3])
        let pat = (UInt16(payload[4]) << 8) | UInt16(payload[5])
        return "\(maj).\(min).\(pat)"
    }

    /// Parses `0495 1501`: `[idx:u8, prio:u8, connState:u8, utf8Name...]`.
    public static func parsePairedDevice(_ payload: [UInt8]) -> MultipointDevice? {
        guard payload.count >= 4 else { return nil }
        let idx = payload[0]
        let conn = payload[2] != 0
        let name = String(bytes: payload[3...].prefix(while: { $0 != 0 }), encoding: .utf8) ?? "Device \(idx)"
        return MultipointDevice(id: "\(idx)", name: name, connected: conn, isCurrentSource: payload[2] == 2)
    }

    /// Encodes Auto Power-Off `minutes` as seconds (u16 BE) in `0495 0600` payload `[0x00, hi, lo]`.
    /// momentum-control (tested on real MOMENTUM 4 fw 3.37.3 / 3.38.3): the timer counts SECONDS,
    /// so 30 min is sent as 1800 s = `0x07 0x08`, 60 min as 3600 s = `0x0E 0x10`. Clamped to 0...65535.
    /// Source: momentum-control captures on real headset; unverified on our side.
    public static func encodeAutoPowerOff(minutes: Int) -> [UInt8] {
        let seconds = UInt16(min(65535, max(0, minutes * 60)))
        return [0x00, UInt8(seconds >> 8), UInt8(seconds & 0xFF)]
    }

    /// Parses `0495 0601` reply seconds into minutes, rounded to the nearest minute.
    /// Source: momentum-control captures on real headset; unverified on our side.
    public static func parseAutoPowerOff(_ payload: [UInt8]) -> Int? {
        guard payload.count >= 3, payload[0] == 0x00 else { return nil }
        let seconds = Int((UInt16(payload[1]) << 8) | UInt16(payload[2]))
        return (seconds + 30) / 60
    }
}

/// Reassembles Sennheiser GAIA v3 frames from either Classic RFCOMM (`FF 03 ...`) or raw BLE GATT PDUs.
public struct SennheiserGAIAReassembler: Sendable {
    public let useSPPWrapper: Bool
    private var buffer: [UInt8] = []

    public init(useSPPWrapper: Bool = true) {
        self.useSPPWrapper = useSPPWrapper
    }

    public mutating func reset() { buffer.removeAll() }

    public mutating func feed(_ chunk: Data) -> [SennheiserGAIACodec.PDU] {
        if !useSPPWrapper {
            return SennheiserGAIACodec.decodeRawPDU(chunk).map { [$0] } ?? []
        }
        buffer.append(contentsOf: chunk)
        var pdus: [SennheiserGAIACodec.PDU] = []
        while true {
            guard let sof = buffer.firstIndex(of: 0xFF) else { buffer.removeAll(); break }
            if sof > 0 { buffer.removeFirst(sof) }
            guard buffer.count >= 4 else { break }
            let flags = buffer[2]
            let hasChecksum = (flags & 0x01) != 0
            let extLen = (flags & 0x02) != 0
            let hdrLen = extLen ? 5 : 4
            guard buffer.count >= hdrLen else { break }
            let payloadLen = extLen
                ? ((Int(buffer[3]) << 8) | Int(buffer[4]))
                : Int(buffer[3])
            let total = hdrLen + 4 + payloadLen + (hasChecksum ? 1 : 0)
            guard buffer.count >= total else { break }
            if hasChecksum {
                let xor = buffer[0..<(total - 1)].reduce(0, ^)
                if xor != buffer[total - 1] {
                    buffer.removeFirst()
                    continue
                }
            }
            let pduStart = hdrLen
            let pduEnd = hdrLen + 4 + payloadLen
            if let pdu = SennheiserGAIACodec.decodeRawPDU(Data(buffer[pduStart..<pduEnd])) {
                pdus.append(pdu)
            }
            buffer.removeFirst(total)
        }
        return pdus
    }
}
