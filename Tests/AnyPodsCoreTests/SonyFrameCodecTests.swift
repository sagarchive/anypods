import Testing
import Foundation
@testable import AnyPodsCore

/// Wire vectors captured directly from our Sony WH-ULT900N (FW 2.1.0, RFCOMM ch 18),
/// plus one hand-computed escape-triplet vector derived from the framing spec.
struct SonyFrameCodecTests {
    static let vectors: [(name: String, type: UInt8, seq: UInt8, payload: [UInt8], frame: [UInt8])] = [
        ("ack_seq1", 0x01, 1, [], [0x3e, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x02, 0x3c]),
        ("escape_triplet", 0x0c, 0, [0x3c, 0x3d, 0x3e],
         [0x3e, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x03, 0x3d, 0x2c, 0x3d, 0x2d, 0x3d, 0x2e, 0xc6, 0x3c]),
        ("ult900n_init_t1", 0x0c, 0, [0x00, 0x00],
         [0x3e, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x0e, 0x3c]),
        ("ult900n_init_reply", 0x0c, 0, [0x01, 0x00, 0x03, 0x00, 0x20, 0x02, 0x00, 0x00],
         [0x3e, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x08, 0x01, 0x00, 0x03, 0x00, 0x20, 0x02, 0x00, 0x00, 0x3a, 0x3c]),
        ("ult900n_battery_get", 0x0c, 1, [0x22, 0x00],
         [0x3e, 0x0c, 0x01, 0x00, 0x00, 0x00, 0x02, 0x22, 0x00, 0x31, 0x3c]),
        ("ult900n_battery_ret", 0x0c, 1, [0x23, 0x00, 0x34, 0x00],
         [0x3e, 0x0c, 0x01, 0x00, 0x00, 0x00, 0x04, 0x23, 0x00, 0x34, 0x00, 0x68, 0x3c]),
        ("ult900n_noise_get", 0x0c, 0, [0x66, 0x17],
         [0x3e, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x02, 0x66, 0x17, 0x8b, 0x3c]),
        ("ult900n_noise_ret", 0x0c, 0, [0x67, 0x17, 0x01, 0x01, 0x01, 0x00, 0x10],
         [0x3e, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x07, 0x67, 0x17, 0x01, 0x01, 0x01, 0x00, 0x10, 0xa4, 0x3c]),
        ("ult900n_t2_support_get", 0x0e, 0, [0x06, 0x00],
         [0x3e, 0x0e, 0x00, 0x00, 0x00, 0x00, 0x02, 0x06, 0x00, 0x16, 0x3c]),
    ]

    @Test(arguments: vectors)
    func encodeMatchesReference(v: (name: String, type: UInt8, seq: UInt8, payload: [UInt8], frame: [UInt8])) {
        let frame = SonyFrame(type: v.type, sequence: v.seq, payload: Data(v.payload))
        #expect([UInt8](SonyFrameCodec.encode(frame)) == v.frame, "\(v.name)")
    }

    @Test(arguments: vectors)
    func decodeMatchesReference(v: (name: String, type: UInt8, seq: UInt8, payload: [UInt8], frame: [UInt8])) throws {
        let frame = try SonyFrameCodec.decode(Data(v.frame))
        #expect(frame == SonyFrame(type: v.type, sequence: v.seq, payload: Data(v.payload)), "\(v.name)")
    }

    @Test func rejectsBadChecksum() {
        var bytes = SonyFrameCodec.encode(SonyFrame(type: 0x0c, sequence: 0, payload: Data([0x22, 0x00])))
        bytes[bytes.count - 2] ^= 0x01
        #expect(throws: SonyFrameCodec.CodecError.checksumMismatch) { try SonyFrameCodec.decode(bytes) }
    }

    @Test func rejectsLengthMismatch() {
        // size field says 5, body carries 2
        let bytes = Data([0x3e, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x05, 0x22, 0x00, 0x33, 0x3c])
        #expect(throws: SonyFrameCodec.CodecError.lengthMismatch) { try SonyFrameCodec.decode(bytes) }
    }

    @Test func rejectsDanglingEscape() {
        #expect(throws: SonyFrameCodec.CodecError.badEscape) { try SonyFrameCodec.decode(Data([0x3e, 0x3d, 0x3c])) }
    }

    @Test func decodesFromNonZeroBasedSlice() throws {
        let frame = SonyFrame(type: 0x0c, sequence: 1, payload: Data([0x23, 0x00, 0x50, 0x00]))
        let stream = Data([0xAA, 0xBB]) + SonyFrameCodec.encode(frame) + Data([0xCC])
        #expect(try SonyFrameCodec.decode(stream[2..<(stream.count - 1)]) == frame)
    }

    // MARK: Reassembler

    let a = SonyFrame(type: 0x0c, sequence: 0, payload: Data([0x22, 0x00]))
    let b = SonyFrame(type: 0x0c, sequence: 1, payload: Data([0x3c, 0x3d, 0x3e, 0x01])) // contains every special byte

    @Test func frameSplitAcrossEveryByte() {
        var r = SonyFrameReassembler()
        let out = SonyFrameCodec.encode(b).flatMap { r.feed(Data([$0])) }
        #expect(out == [b])
    }

    @Test func twoFramesAndLeadingNoise() {
        var r = SonyFrameReassembler()
        let chunk = Data([0x00, 0x3c, 0x99]) + SonyFrameCodec.encode(a) + SonyFrameCodec.encode(b)
        #expect(r.feed(chunk) == [a, b])
    }

    @Test func abandonedFrameDoesNotPoisonTheNext() {
        var r = SonyFrameReassembler()
        let half = SonyFrameCodec.encode(b).prefix(5) // link glitch: frame never finishes
        #expect(r.feed(half + SonyFrameCodec.encode(a)) == [a])
    }

    @Test func corruptFrameIsDroppedNotFatal() {
        var r = SonyFrameReassembler()
        var bad = SonyFrameCodec.encode(b)
        bad[bad.count - 2] ^= 0x01
        #expect(r.feed(bad + SonyFrameCodec.encode(a)) == [a])
    }
}
