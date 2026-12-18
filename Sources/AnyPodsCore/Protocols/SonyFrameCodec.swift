import Foundation

public struct SonyFrame: Equatable, Sendable {
    public static let ack: UInt8 = 0x01
    /// Command table 1 (everything this driver uses).
    public static let mdr: UInt8 = 0x0C
    /// Command table 2 (multipoint / paired devices). Never send table-2 ids as `mdr`: 0x30-0x3F there is firmware update.
    public static let mdrNo2: UInt8 = 0x0E

    public var type: UInt8
    public var sequence: UInt8
    public var payload: Data

    public init(type: UInt8, sequence: UInt8, payload: Data = Data()) {
        self.type = type
        self.sequence = sequence
        self.payload = payload
    }
}

/// Sony MDR wire framing, as documented by the community (Gadgetbridge, SonyHeadphonesClient, SonyBridge):
/// `3E | escape( type, seq, size u32 BE, payload, sum-checksum ) | 3C`, where 3C/3D/3E inside the body become `3D (b & EF)`.
public enum SonyFrameCodec {
    /// RFCOMM service UUIDs (lowercase). v1 = WH-1000XM4 and older; v2 = newer models, including the WH-ULT900N.
    public static let serviceUUIDv1 = "96cc203e-5068-46ad-b32d-e316f5e069ba"
    public static let serviceUUIDv2 = "956c7b26-d49a-4ba8-b03f-b17d393cb6e2"

    static let start: UInt8 = 0x3E
    static let end: UInt8 = 0x3C
    static let escape: UInt8 = 0x3D

    public enum CodecError: Error, Equatable {
        case badMarkers, badEscape, tooShort, lengthMismatch, checksumMismatch
    }

    public static func encode(_ frame: SonyFrame) -> Data {
        let size = UInt32(frame.payload.count)
        var body: [UInt8] = [frame.type, frame.sequence,
                             UInt8(truncatingIfNeeded: size >> 24), UInt8(truncatingIfNeeded: size >> 16),
                             UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)]
        body += frame.payload
        body.append(body.reduce(0, &+))

        var out: [UInt8] = [start]
        for b in body {
            if b == start || b == end || b == escape { out += [escape, b & 0xEF] } else { out.append(b) }
        }
        out.append(end)
        return Data(out)
    }

    /// Decodes one complete frame including both markers.
    public static func decode(_ bytes: Data) throws -> SonyFrame {
        let raw = [UInt8](bytes)
        guard raw.count >= 2, raw.first == start, raw.last == end else { throw CodecError.badMarkers }

        var body: [UInt8] = []
        var index = 1
        while index < raw.count - 1 {
            if raw[index] == escape {
                index += 1
                guard index < raw.count - 1, (0x2C...0x2E).contains(raw[index]) else { throw CodecError.badEscape }
                body.append(raw[index] | 0x10)
            } else {
                body.append(raw[index])
            }
            index += 1
        }

        guard body.count >= 7 else { throw CodecError.tooShort }
        let size = Int(body[2]) << 24 | Int(body[3]) << 16 | Int(body[4]) << 8 | Int(body[5])
        guard size == body.count - 7 else { throw CodecError.lengthMismatch }
        guard body[6 + size] == body[0..<(6 + size)].reduce(0, &+) else { throw CodecError.checksumMismatch }
        return SonyFrame(type: body[0], sequence: body[1], payload: Data(body[6..<(6 + size)]))
    }
}

/// RFCOMM is a byte stream. Markers never appear unescaped inside a body, so a `3E` always starts a frame:
/// a half-received frame followed by a new `3E` is simply abandoned.
public struct SonyFrameReassembler: Sendable {
    public static let maxFrameBytes = 4096
    private var current: [UInt8] = []
    private var inFrame = false

    public init() {}

    public mutating func feed(_ chunk: Data) -> [SonyFrame] {
        var frames: [SonyFrame] = []
        for byte in chunk {
            switch byte {
            case SonyFrameCodec.start:
                current = [byte]
                inFrame = true
            case SonyFrameCodec.end where inFrame:
                current.append(byte)
                if let frame = try? SonyFrameCodec.decode(Data(current)) { frames.append(frame) }
                current = []
                inFrame = false
            default:
                guard inFrame else { continue }
                current.append(byte)
                if current.count > Self.maxFrameBytes { current = []; inFrame = false }
            }
        }
        return frames
    }
}
