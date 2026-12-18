import Foundation

/// realme / HeyTap / Oplus "TL" wire format (`docs/re/realme.md` section B).
///
/// Outer frame: `AA <varint linkLen> <ctrlFlags> <reserved> [fsn] <inner packet>`, no escaping, no checksum.
/// Inner packet: `cmd:u16 LE | transferId:u8 | dataLen:u16 LE | data`. A reply echoes `transferId`.
/// Fragmented (`ctrlFlags & 3 != 0`), encrypted (`& 8`) and link-ACK (`& 4`) frames are skipped: nothing we
/// send needs them.
public enum RealmeTLCodec {
    public static let serviceUUID = "0000079A-D102-11E1-9B23-00025B00A5A5"
    /// Oplus dual-channel primary service: same TL protocol (docs/re/realme.md section A).
    public static let altServiceUUID = "DB764AC8-4B08-7F25-AAFE-59D03C27BAE3"
    public static let serviceUUIDs = [serviceUUID, altServiceUUID]
    static let maxLinkLength = 4096

    public struct Packet: Equatable, Sendable {
        public let command: UInt16
        public let transferID: UInt8
        public let data: [UInt8]

        public init(command: UInt16, transferID: UInt8, data: [UInt8] = []) {
            self.command = command
            self.transferID = transferID
            self.data = data
        }

        /// `data[0]` of a reply is the status (`0x00` = success).
        public var status: UInt8? { data.first }

        /// The spec describes the reply marker both as bit 15 and (in its wire examples) as bit 7 of the low
        /// byte. Real commands use neither bit, so mask both and the match is correct for either encoding.
        func isReply(to request: UInt16, transferID tx: UInt8) -> Bool {
            transferID == tx && (command & 0x7F7F) == (request & 0x7F7F)
        }
    }

    public static func encode(_ packet: Packet) -> Data {
        let inner: [UInt8] = [
            UInt8(packet.command & 0xFF), UInt8(packet.command >> 8), packet.transferID,
            UInt8(packet.data.count & 0xFF), UInt8(packet.data.count >> 8),
        ] + packet.data
        let link: [UInt8] = [0x00, 0x00] + inner
        return Data([0xAA] + varint(link.count) + link)
    }

    static func varint(_ value: Int) -> [UInt8] {
        value <= 0x7F ? [UInt8(value)] : [UInt8(value & 0x7F) | 0x80, UInt8(value >> 7)]
    }
}

/// Reassembles TL packets from an RFCOMM byte stream (frames may split or share reads).
public struct RealmeTLReassembler: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    public mutating func reset() { buffer.removeAll() }

    public mutating func feed(_ chunk: Data) -> [RealmeTLCodec.Packet] {
        buffer.append(contentsOf: chunk)
        var packets: [RealmeTLCodec.Packet] = []
        while true {
            if let start = buffer.firstIndex(of: 0xAA) {
                if start > 0 { buffer.removeFirst(start) }
            } else { buffer.removeAll(); break }

            guard buffer.count >= 2 else { break }
            var lengthBytes = 1
            var linkLen = Int(buffer[1] & 0x7F)
            if buffer[1] & 0x80 != 0 {
                guard buffer.count >= 3 else { break }
                linkLen |= Int(buffer[2] & 0x7F) << 7
                lengthBytes = 2
            }
            guard linkLen <= RealmeTLCodec.maxLinkLength else { buffer.removeFirst(); continue } // not a real frame: resync
            let total = 1 + lengthBytes + linkLen
            guard buffer.count >= total else { break }

            let body = Array(buffer[(1 + lengthBytes)..<total])
            buffer.removeFirst(total)
            if let packet = Self.parse(body) { packets.append(packet) }
        }
        return packets
    }

    private static func parse(_ body: [UInt8]) -> RealmeTLCodec.Packet? {
        guard body.count >= 7, body[0] & 0x0F == 0 else { return nil } // single, plain, not a link ACK
        let command = UInt16(body[2]) | UInt16(body[3]) << 8
        let length = Int(body[5]) | Int(body[6]) << 8
        guard body.count == 7 + length else { return nil }
        return RealmeTLCodec.Packet(command: command, transferID: body[4], data: Array(body[7...]))
    }

    // MARK: Payload parsers (`data` includes the leading status byte)

    /// `status, count, (role, level)×count`; role 1 = left, 2 = right, 3 = case; bit 7 = charging, `0x7F` = absent.
    public static func parseBattery(_ data: [UInt8]) -> BatterySnapshot? {
        guard data.first == 0, data.count >= 2 else { return nil }
        let count = Int(data[1])
        guard data.count >= 2 + count * 2 else { return nil }
        var level: [UInt8: (Int, Bool)] = [:]
        for i in 0..<count {
            let role = data[2 + i * 2], raw = data[3 + i * 2]
            let percent = Int(raw & 0x7F)
            guard percent <= 100 else { continue }   // 0x7F = bud not present
            level[role] = (percent, raw & 0x80 != 0)
        }
        let snapshot = BatterySnapshot(
            left: level[1]?.0, right: level[2]?.0, caseLevel: level[3]?.0,
            isLeftCharging: level[1]?.1, isRightCharging: level[2]?.1, isCaseCharging: level[3]?.1
        )
        return snapshot.isEmpty ? nil : snapshot
    }

    /// `status, action, type, value`. Only values the spec names are mapped; anything else (for example the
    /// unverified adaptive-ANC value) is `nil` rather than a guess.
    public static func parseNoiseMode(_ data: [UInt8]) -> NoiseControlMode? {
        guard data.count >= 4, data[0] == 0 else { return nil }
        switch data[3] {
        case 0x01: return .off
        case 0x02: return .transparency
        case 0x08, 0x10, 0x20: return .noiseCancellation
        default: return nil
        }
    }

    /// Wire value for a mode. Noise cancelling is written as the strongest documented level (`0x08`).
    public static func noiseValue(for mode: NoiseControlMode) -> UInt8? {
        switch mode {
        case .off: 0x01
        case .transparency: 0x02
        case .noiseCancellation: 0x08
        case .adaptive, .windReduction: nil
        }
    }
}
