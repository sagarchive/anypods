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
        /// The reply to `request`: same transfer id and either the same command or any reply-marked command. A real Buds Air 5
        /// Pro acknowledges an EQ preset write (`0x0406`) with `0x810F` (status 00) plus `0x8124`, both carrying the write's transfer
        /// id; matching on the command alone timed every preset change out. Device events (`0x0204`, `0x0504`) carry no reply
        /// marker, so their own counter never collides.
        func isReply(to request: UInt16, transferID tx: UInt8) -> Bool {
            transferID == tx && ((command & 0x7F7F) == (request & 0x7F7F) || command & 0x8080 != 0)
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
        // Real earbuds append bytes after the declared data (the 0x0100 reply carries two extra), so require at least
        // `length` bytes and ignore the rest. A shorter body is a truncated frame.
        guard body.count >= 7 + length else { return nil }
        return RealmeTLCodec.Packet(command: command, transferID: body[4], data: Array(body[7..<(7 + length)]))
    }

    // MARK: Payload parsers (`data` includes the leading status byte)

    /// `status, count, (role, level)×count`; role 1 = left, 2 = right, 3 = case; bit 7 = charging, `0x7F` = absent.
    public static func parseBattery(_ data: [UInt8]) -> BatterySnapshot? {
        guard data.first == 0 else { return nil }
        return batteryEntries(data)
    }

    /// Unsolicited `0x0204` event whose first byte is `0x01`: `01, count, (role, level)xcount`, only the parts that changed
    /// (real frames: `01 03 (01,64) (02,5a) (03,64)` matched the full reading; `01 02 (01,64) (03,00)` was a partial).
    /// Interpretation unverified beyond those frames. Merge the result over the previous reading, never replace it.
    public static func parseBatteryEvent(_ data: [UInt8]) -> BatterySnapshot? {
        guard data.first == 0x01 else { return nil }
        return batteryEntries(data)
    }

    /// `[status or event id], count, (role, level)xcount`.
    private static func batteryEntries(_ data: [UInt8]) -> BatterySnapshot? {
        guard data.count >= 2 else { return nil }
        let count = Int(data[1])
        guard data.count >= 2 + count * 2 else { return nil }
        var level: [UInt8: (Int, Bool)] = [:]
        for i in 0..<count {
            let role = data[2 + i * 2], raw = data[3 + i * 2]
            let percent = Int(raw & 0x7F)
            guard percent <= 100 else { continue }   // 0x7F = bud not present
            // The case entry reads 0 while a bud is out of it (seen on a real Buds Air 5 Pro: `03 00` with the buds in the ears,
            // `03 64` back in the case). Treat it as "not reporting", never as an empty case. Unverified for a truly flat case.
            if role == 3, percent == 0, raw & 0x80 == 0 { continue }
            level[role] = (percent, raw & 0x80 != 0)
        }
        let snapshot = BatterySnapshot(
            left: level[1]?.0, right: level[2]?.0, caseLevel: level[3]?.0,
            isLeftCharging: level[1]?.1, isRightCharging: level[2]?.1, isCaseCharging: level[3]?.1
        )
        return snapshot.isEmpty ? nil : snapshot
    }

    /// Where each earbud is, as raw wire values (only the left and right entries of a wear event; the case entry is ignored).
    public struct WearEvent: Equatable, Sendable {
        public var left: UInt8?
        public var right: UInt8?

        public init(left: UInt8? = nil, right: UInt8? = nil) {
            self.left = left
            self.right = right
        }

        /// This event over an earlier reading: a bud the event did not mention keeps its earlier value.
        public func merged(over previous: WearEvent?) -> WearEvent {
            WearEvent(left: left ?? previous?.left, right: right ?? previous?.right)
        }
    }

    /// Unsolicited `0x0204` event whose first byte is `0x02`: `02, count, (role, value)xcount`, role 1 = left, 2 = right, 3 = case.
    /// Per bud: `0x00` = in the case, `0x01` = out of the case but not in the ear, `0x03` = in the ear. The case entry is ignored
    /// (its `0x04` has no known meaning). Measured on a real realme Buds Air 5 Pro, which sends it right after the control channel
    /// opens and on every change:
    /// - `02 03 01 00 02 00 03 04`: both buds in the case
    /// - `02 03 01 01 02 00 03 04`: left taken out, right in the case
    /// - `02 03 01 03 02 00 03 04`: left in the ear, right in the case
    /// - `02 03 01 03 02 03 03 04`: both in the ears
    /// - `02 03 01 01 02 01 03 04`: both out, not worn
    /// Returns `nil` for another event id, a truncated event, or one with no left or right entry. Merge over the previous reading.
    public static func parseWearEvent(_ data: [UInt8]) -> WearEvent? {
        guard data.count >= 2, data[0] == 0x02 else { return nil }
        let count = Int(data[1])
        guard data.count >= 2 + count * 2 else { return nil }
        var event = WearEvent()
        for i in 0..<count {
            let role = data[2 + i * 2], value = data[3 + i * 2]
            if role == 1 { event.left = value } else if role == 2 { event.right = value }
        }
        return event.left == nil && event.right == nil ? nil : event
    }

    /// The wear state for the two raw bud values (see `parseWearEvent` for the measured frames). A value other than `0x00`, `0x01`
    /// or `0x03` counts as unknown for that bud. Both in the ear is `.worn`, one in the ear is `.leftOnly` / `.rightOnly`, both in
    /// the case is `.inCase`, any other known combination is `.notWorn`, and nothing known is `nil`.
    public static func wearStatus(left: UInt8?, right: UInt8?) -> WearStatus? {
        func known(_ value: UInt8?) -> UInt8? { value.flatMap { [0x00, 0x01, 0x03].contains($0) ? $0 : nil } }
        let l = known(left), r = known(right)
        if l == nil && r == nil { return nil }
        switch (l == 0x03, r == 0x03) {
        case (true, true): return .worn
        case (true, false): return .leftOnly
        case (false, true): return .rightOnly
        case (false, false): return l == 0x00 && r == 0x00 ? .inCase : .notWorn
        }
    }

    /// ANC strengths: 1 = Mild, 2 = Moderate, 3 = Max, on the wire 0x20 / 0x10 / 0x04. From the vendor app (`TLHeadsetConnectionImp.O5`
    /// maps its setting values 8 / 16 / 32 to wire 0x04 / 0x10 / 0x20 as one level list; its plain "noise cancelling" value 1 goes
    /// to 0x08, the value a long press also gives: adaptive). Owner heard 0x08 as weak in a quiet room. 0x04 = Max is unverified by ear.
    public static let ancLevelRange = IntegerRange(minimum: 1, maximum: 3)

    public static func ancWireValue(level: Int) -> UInt8? {
        switch level { case 1: 0x20; case 2: 0x10; case 3: 0x04; default: nil }
    }

    /// The full state from a `0x010C` reply: mode plus, for noise cancelling, the strength. Wind noise is a separate switch
    /// and is added by the driver. Unknown values give `nil` (0x00 is what an unqueried read returns, not a mode).
    public static func parseNoiseState(_ data: [UInt8]) -> NoiseControlState? {
        guard data.count >= 4, data[0] == 0 else { return nil }
        switch data[3] {
        case 0x01: return .off
        case 0x02: return .transparency()
        case 0x04: return .anc(level: 3)
        case 0x08: return .anc(adaptive: true)
        case 0x10: return .anc(level: 2)
        case 0x20: return .anc(level: 1)
        default: return nil
        }
    }

    /// Unsolicited `0x0204` event whose first byte is `0x03`: `03, action, type, value`, the noise mode the earbuds just
    /// switched to (by a write, a touch gesture or the phone). Returned in `0x010C` reply form so the reply parsers apply.
    /// Seen on a real Buds Air 5 Pro: `03 01 01 02` (Transparency), `03 01 01 08` (adaptive ANC), `03 01 01 01` (Off).
    public static func noiseEventAsReply(_ data: [UInt8]) -> [UInt8]? {
        guard data.count >= 4, data[0] == 0x03 else { return nil }
        return [0x00] + data[1...]
    }

    /// True when a `0x010C` reply is a well-formed answer (status 0, action, type, value), whatever the value is.
    public static func noiseReadAnswered(_ data: [UInt8]) -> Bool { data.count >= 4 && data[0] == 0 }

    /// `status, action, type, value`. Only values the vendor app sends are mapped; anything else is `nil` rather than a guess.
    public static func parseNoiseMode(_ data: [UInt8]) -> NoiseControlMode? {
        guard data.count >= 4, data[0] == 0 else { return nil }
        switch data[3] {
        case 0x01: return .off
        case 0x02: return .transparency
        case 0x04, 0x10, 0x20: return .noiseCancellation
        case 0x08: return .adaptive
        default: return nil
        }
    }

    /// Wire value for a mode. Noise cancelling is written as the strongest level (`0x04`).
    public static func noiseValue(for mode: NoiseControlMode) -> UInt8? {
        switch mode {
        case .off: 0x01
        case .transparency: 0x02
        case .noiseCancellation: 0x04
        case .adaptive: 0x08
        case .windReduction: nil
        }
    }
}
