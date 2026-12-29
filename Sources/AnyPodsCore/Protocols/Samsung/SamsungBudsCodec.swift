import Foundation

/// Samsung Galaxy Buds wire format for Buds2 and newer, per Mirinae docs/protocol.md, CC-BY-4.0
/// (https://github.com/agriyakhetarpal/mirinae). Implemented from protocol analysis, untested on hardware.
///
/// Frame: `FD | header:u16 LE | id | payload | crc:u16 LE | DD`. Header bits 0-9 count the id, payload and CRC bytes,
/// bit 12 marks a response, bit 13 a fragment. The firmware also sets bits 10, 11, 14 and 15 with no known meaning, so
/// they are ignored on receive and sent as 0. The CRC is CRC-16/XMODEM over id + payload.
///
/// Older models (2019, Buds+, Live, Pro) use other service UUIDs and layouts and are not handled.
public enum SamsungBudsCodec {
    /// SDP name `GEARMANAGER`.
    public static let serviceUUID = "2E73A4AD-332D-41FC-90E2-16BEF06523F2"

    static let startOfFrame: UInt8 = 0xFD
    static let endOfFrame: UInt8 = 0xDD
    static let lengthMask: UInt16 = 0x03FF
    static let responseBit: UInt16 = 0x1000
    static let fragmentBit: UInt16 = 0x2000

    public enum MessageID {
        public static let debugSKU: UInt8 = 0x22
        public static let acknowledgement: UInt8 = 0x42
        public static let statusUpdated: UInt8 = 0x60
        public static let extendedStatusUpdated: UInt8 = 0x61
        public static let noiseControlsUpdate: UInt8 = 0x77
        public static let noiseControls: UInt8 = 0x78
        public static let equalizer: UInt8 = 0x86
        public static let managerInfo: UInt8 = 0x88
    }

    /// `01 <device type> <Android SDK>` per Mirinae docs/protocol.md, "Connection handshake": device type 2 is any host
    /// that is not a Samsung phone. The document names no SDK level; 34 (Android 14) is our choice.
    public static let managerInfoPayload: [UInt8] = [0x01, 0x02, 34]

    public struct Frame: Equatable, Sendable {
        public let id: UInt8
        public let payload: [UInt8]
        public let isResponse: Bool
        public let isFragment: Bool

        public init(id: UInt8, payload: [UInt8] = [], isResponse: Bool = false, isFragment: Bool = false) {
            self.id = id
            self.payload = payload
            self.isResponse = isResponse
            self.isFragment = isFragment
        }
    }

    // MARK: Framing

    /// CRC-16/XMODEM: polynomial `0x1021`, initial value 0, not reflected, no final XOR.
    public static func crc16(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }

    /// Builds a request frame. Every outgoing frame is built here, so the safety guard cannot be skipped.
    public static func encode(_ id: UInt8, _ payload: [UInt8] = []) throws -> Data {
        try SamsungBudsSafetyGuard.assertAllowed(id)
        let length = payload.count + 3
        guard length <= Int(lengthMask) else { throw DriverError.unsupportedCommand("payload of \(payload.count) bytes") }
        let body = [id] + payload
        let crc = crc16(body)
        var frame: [UInt8] = [startOfFrame, UInt8(length & 0xFF), UInt8(length >> 8)]
        frame += body
        frame += [UInt8(crc & 0xFF), UInt8(crc >> 8), endOfFrame]
        return Data(frame)
    }

    // MARK: Status

    /// What a status push says. Fields a payload does not carry are `nil`.
    public struct Status: Equatable, Sendable {
        /// `nil` when the push holds no usable level.
        public let battery: BatterySnapshot?
        /// Raw placement per bud: 1 in ear, 2 out, 3 in case, 4 case closed.
        public let leftPlacement: UInt8
        public let rightPlacement: UInt8
        public let equalizer: UInt8?
        public let noise: UInt8?
    }

    /// `STATUS_UPDATED` (0x60): revision, left, right, coupled, primary, placement, case, charging bits.
    public static func parseStatus(_ payload: [UInt8]) -> Status? {
        guard payload.count >= 7 else { return nil }
        return Status(
            battery: battery(left: payload[1], right: payload[2], caseLevel: payload[6],
                             charging: payload.count >= 8 ? payload[7] : nil),
            leftPlacement: payload[5] >> 4,
            rightPlacement: payload[5] & 0x0F,
            equalizer: nil,
            noise: nil
        )
    }

    /// `EXTENDED_STATUS_UPDATED` (0x61), Buds2 offsets per Mirinae docs/protocol.md: battery 2 and 3, placement 6,
    /// case 7, equalizer 9, noise mode 12, charging bits 36 (revision 10 and later).
    ///
    /// Newer models lay out the later bytes differently (Buds3 Pro sends 53 bytes with charging elsewhere), so the
    /// charging byte is read only from a payload of the Buds2 size.
    public static func parseExtendedStatus(_ payload: [UInt8]) -> Status? {
        guard payload.count >= 8 else { return nil }
        let hasChargingByte = payload[0] >= 10 && (37...39).contains(payload.count)
        return Status(
            battery: battery(left: payload[2], right: payload[3], caseLevel: payload[7],
                             charging: hasChargingByte ? payload[36] : nil),
            leftPlacement: payload[6] >> 4,
            rightPlacement: payload[6] & 0x0F,
            equalizer: payload.count > 9 ? payload[9] : nil,
            noise: payload.count > 12 ? payload[12] : nil
        )
    }

    /// Charging bits: bit 4 left, bit 2 right, bit 0 case. A case level of 0 means the buds cannot see the case.
    private static func battery(left: UInt8, right: UInt8, caseLevel: UInt8, charging: UInt8?) -> BatterySnapshot? {
        func level(_ raw: UInt8) -> Int? { raw <= 100 ? Int(raw) : nil }
        let caseValue = caseLevel == 0 ? nil : level(caseLevel)
        let snapshot = BatterySnapshot(
            left: level(left),
            right: level(right),
            caseLevel: caseValue,
            isLeftCharging: charging.map { $0 & 0x10 != 0 },
            isRightCharging: charging.map { $0 & 0x04 != 0 },
            isCaseCharging: caseValue == nil ? nil : charging.map { $0 & 0x01 != 0 }
        )
        return snapshot.isEmpty ? nil : snapshot
    }

    /// Both in the ear is `.worn`, one is `.leftOnly` / `.rightOnly`, both in the case (lid open or closed) is `.inCase`,
    /// any other known combination is `.notWorn`. Values outside 1...4 are unknown, and two unknowns give `nil`.
    public static func wearStatus(left: UInt8?, right: UInt8?) -> WearStatus? {
        func known(_ value: UInt8?) -> UInt8? { value.flatMap { (1...4).contains($0) ? $0 : nil } }
        let l = known(left), r = known(right)
        if l == nil && r == nil { return nil }
        switch (l == 1, r == 1) {
        case (true, true): return .worn
        case (true, false): return .leftOnly
        case (false, true): return .rightOnly
        case (false, false):
            let inCase: Set<UInt8?> = [3, 4]
            return inCase.contains(l) && inCase.contains(r) ? .inCase : .notWorn
        }
    }

    // MARK: Noise and equalizer values

    /// 3 (adaptive) is read, because newer buds can be switched to it by touch, but it is never offered or written.
    public static func noiseMode(for value: UInt8) -> NoiseControlMode? {
        switch value {
        case 0: .off
        case 1: .noiseCancellation
        case 2: .transparency
        case 3: .adaptive
        default: nil
        }
    }

    public static func noiseValue(for mode: NoiseControlMode) -> UInt8? {
        switch mode {
        case .off: 0
        case .noiseCancellation: 1
        case .transparency: 2
        case .adaptive, .windReduction: nil
        }
    }

    /// In wire order: the index is the value sent with `EQUALIZER`.
    public static let equalizerPresets: [EqualizerPreset] = [
        EqualizerPreset(id: "normal", title: "Normal"),
        EqualizerPreset(id: "bass_boost", title: "Bass boost"),
        EqualizerPreset(id: "soft", title: "Soft"),
        EqualizerPreset(id: "dynamic", title: "Dynamic"),
        EqualizerPreset(id: "clear", title: "Clear"),
        EqualizerPreset(id: "treble_boost", title: "Treble boost"),
    ]

    /// Any other value is a profile AnyPods has no name for (newer models have a custom one), so no preset is selected.
    public static func equalizerPresetID(for value: UInt8) -> String {
        Int(value) < equalizerPresets.count ? equalizerPresets[Int(value)].id : "custom"
    }

    public static func equalizerValue(for presetID: String) -> UInt8? {
        equalizerPresets.firstIndex { $0.id == presetID }.map { UInt8($0) }
    }

    // MARK: Replies

    /// True when `frame` shows that the earbuds applied `value` for the setting written with `message`. A host write is
    /// acknowledged with `ACKNOWLEDGEMENT` (original id, applied value) per Mirinae docs/protocol.md; a noise update or
    /// an extended status carrying the new value counts too.
    public static func confirms(_ frame: Frame, message: UInt8, value: UInt8) -> Bool {
        guard !frame.isFragment else { return false }
        switch frame.id {
        case MessageID.acknowledgement:
            return frame.payload.count >= 2 && frame.payload[0] == message && frame.payload[1] == value
        case MessageID.noiseControlsUpdate:
            return message == MessageID.noiseControls && frame.payload.first == value
        case MessageID.extendedStatusUpdated:
            guard let status = parseExtendedStatus(frame.payload) else { return false }
            switch message {
            case MessageID.noiseControls: return status.noise == value
            case MessageID.equalizer: return status.equalizer == value
            default: return false
            }
        default:
            return false
        }
    }

    /// The model code (such as `SM-R177`) from a `DEBUG_SKU` reply, which holds two 14-byte ASCII SKUs.
    public static func parseModel(_ payload: [UInt8]) -> String? {
        guard payload.count >= 14, let sku = String(bytes: payload[0..<14], encoding: .ascii), sku.hasPrefix("SM-R") else {
            return nil
        }
        let digits = sku.dropFirst(4).prefix { $0.isNumber }
        return digits.isEmpty ? nil : "SM-R" + String(digits)
    }
}

/// Reassembles frames from an RFCOMM byte stream (frames may split or share reads). Bytes before a start marker and
/// frames with a wrong CRC are dropped.
public struct SamsungBudsReassembler: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    public mutating func reset() { buffer.removeAll() }

    public mutating func feed(_ chunk: Data) -> [SamsungBudsCodec.Frame] {
        buffer.append(contentsOf: chunk)
        var frames: [SamsungBudsCodec.Frame] = []
        while let start = buffer.firstIndex(of: SamsungBudsCodec.startOfFrame) {
            buffer.removeFirst(start)
            guard buffer.count >= 3 else { return frames }
            let header = UInt16(buffer[1]) | UInt16(buffer[2]) << 8
            let length = Int(header & SamsungBudsCodec.lengthMask)
            guard length >= 3 else { buffer.removeFirst(); continue }   // not a real frame: resync
            let total = length + 4
            guard buffer.count >= total else { return frames }
            guard buffer[total - 1] == SamsungBudsCodec.endOfFrame else { buffer.removeFirst(); continue }

            let body = Array(buffer[3..<(total - 3)])
            let crc = UInt16(buffer[total - 3]) | UInt16(buffer[total - 2]) << 8
            buffer.removeFirst(total)
            guard SamsungBudsCodec.crc16(body) == crc else { continue }
            frames.append(SamsungBudsCodec.Frame(
                id: body[0],
                payload: Array(body.dropFirst()),
                isResponse: header & SamsungBudsCodec.responseBit != 0,
                isFragment: header & SamsungBudsCodec.fragmentBit != 0
            ))
        }
        buffer.removeAll()
        return frames
    }
}

/// Messages AnyPods must never send, whatever a caller asks for.
public enum SamsungBudsSafetyGuard {
    public static let blockedMessages: Set<UInt8> = [
        80,                                             // RESET: factory reset
        185,                                            // firmware transfer: result
        187,                                            // firmware transfer: open session
        188,                                            // firmware transfer: control
        189,                                            // firmware transfer: image data
        190,                                            // firmware transfer: update state
        18, 19,                                         // debug and test
        21, 22, 23,                                     // debug and test
        32,                                             // debug and test
        42,                                             // debug and test
        48, 49, 50, 51, 52, 53, 54,                     // hidden, test, log, reboot and power-off
        55, 56, 57, 58, 59, 60, 61,                     // hidden, test, log, reboot and power-off
        75,                                             // debug and test
        82, 83,                                         // debug and test
        86,                                             // debug and test
        141,                                            // debug and test
        172,                                            // SET_FMM_CONFIG: writes the Find My Mobile configuration
        173,                                            // GET_FMM_CONFIG: returns the phone's IMEI and serials in clear text
        114,                                            // PAIRING_MODE: only ever a deliberate user action
    ]

    public static func isBlocked(_ id: UInt8) -> Bool {
        blockedMessages.contains(id)
    }

    public static func assertAllowed(_ id: UInt8) throws {
        if isBlocked(id) {
            throw DriverError.deviceRejected("Blocked unsafe Galaxy Buds message 0x\(String(format: "%02X", id))")
        }
    }
}
