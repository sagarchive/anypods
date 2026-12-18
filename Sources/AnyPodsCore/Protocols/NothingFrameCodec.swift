import Foundation

/// Encoder/decoder for the public Nothing NT Link frame format documented by community protocol work.
/// This is only the byte codec; command semantics and per-model channel selection live in the driver.
public enum NothingFrameCodec {
    public static let serviceUUID = "aeac4a03-dff5-498f-843a-34487cf133eb"

    public struct Frame: Equatable, Sendable {
        public let command: UInt16
        public let operation: UInt8
        public let payload: Data

        public init(command: UInt16, operation: UInt8 = 1, payload: Data = Data()) {
            self.command = command
            self.operation = operation
            self.payload = payload
        }
    }

    public enum CodecError: Error, Equatable {
        case tooShort
        case badPreamble
        case lengthMismatch
        case checksumMismatch
    }

    public static func encode(_ frame: Frame) -> Data {
        var bytes = Data([0x55, 0x60, 0x01])
        appendLE(frame.command, to: &bytes)
        appendLE(UInt16(frame.payload.count), to: &bytes)
        bytes.append(frame.operation)
        bytes.append(frame.payload)
        appendLE(crc16Modbus(bytes), to: &bytes)
        return bytes
    }

    public static func decode(_ bytes: Data) throws -> Frame {
        let bytes = Data(bytes) // rebase: a Data slice keeps its parent's indices, and we index from 0
        guard bytes.count >= 10 else { throw CodecError.tooShort }
        guard bytes[0] == 0x55, bytes[1] == 0x60, bytes[2] == 0x01 else {
            throw CodecError.badPreamble
        }
        let command = readLE16(bytes, at: 3)
        let payloadLength = Int(readLE16(bytes, at: 5))
        let expectedLength = 8 + payloadLength + 2
        guard bytes.count == expectedLength else { throw CodecError.lengthMismatch }
        let storedCRC = readLE16(bytes, at: bytes.count - 2)
        let calculatedCRC = crc16Modbus(bytes.prefix(bytes.count - 2))
        guard storedCRC == calculatedCRC else { throw CodecError.checksumMismatch }
        let operation = bytes[7]
        let payload = bytes.subdata(in: 8..<(8 + payloadLength))
        return Frame(command: command, operation: operation, payload: payload)
    }

    public static func crc16Modbus<S: DataProtocol>(_ bytes: S) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xA001 : crc >> 1
            }
        }
        return crc
    }

    private static func appendLE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func readLE16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }
}
