import Testing
import Foundation
@testable import AnyPodsCore

struct NothingFrameCodecTests {
    @Test func crc16ModbusKnownCheckValue() {
        #expect(NothingFrameCodec.crc16Modbus(Data("123456789".utf8)) == 0x4B37)
    }

    @Test func documentedNoiseStateQueryVector() {
        let frame = NothingFrameCodec.Frame(command: 0xC01E, operation: 1)
        #expect([UInt8](NothingFrameCodec.encode(frame)) ==
                [0x55, 0x60, 0x01, 0x1E, 0xC0, 0x00, 0x00, 0x01, 0xB1, 0x1D])
    }

    @Test func encodeDecodeRoundTrip() throws {
        let original = NothingFrameCodec.Frame(command: 0xF00F, operation: 1, payload: Data([0x01, 0x02, 0x03]))
        #expect(try NothingFrameCodec.decode(NothingFrameCodec.encode(original)) == original)
    }

    @Test func decodesFromNonZeroBasedDataSlice() throws {
        let frame = NothingFrameCodec.Frame(command: 0xF00F, payload: Data([0x01, 0x07, 0x00]))
        let stream = Data([0xAA, 0xBB, 0xCC]) + NothingFrameCodec.encode(frame) + Data([0xDD])
        let slice = stream[3..<(stream.count - 1)]
        #expect(slice.startIndex == 3)
        #expect(try NothingFrameCodec.decode(slice) == frame)
    }

    @Test func rejectsCorruptedChecksum() {
        var encoded = NothingFrameCodec.encode(.init(command: 0xC01E))
        encoded[encoded.count - 1] ^= 0xFF
        #expect(throws: NothingFrameCodec.CodecError.checksumMismatch) { try NothingFrameCodec.decode(encoded) }
    }

    @Test func rejectsWrongPreamble() {
        #expect(throws: NothingFrameCodec.CodecError.badPreamble) {
            try NothingFrameCodec.decode(Data(repeating: 0, count: 10))
        }
    }
}
