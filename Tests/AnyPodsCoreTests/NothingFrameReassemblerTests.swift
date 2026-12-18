import Testing
import Foundation
@testable import AnyPodsCore

struct NothingFrameReassemblerTests {
    let a = NothingFrameCodec.Frame(command: 0xC01E)
    let b = NothingFrameCodec.Frame(command: 0xF00F, payload: Data([0x01, 0x07, 0x00]))

    @Test func frameSplitAcrossEveryByteBoundary() {
        var r = NothingFrameReassembler()
        let out = NothingFrameCodec.encode(b).flatMap { r.feed(Data([$0])) }
        #expect(out == [b])
    }

    @Test func twoFramesInOneChunk() {
        var r = NothingFrameReassembler()
        #expect(r.feed(NothingFrameCodec.encode(a) + NothingFrameCodec.encode(b)) == [a, b])
    }

    @Test func leadingGarbageIsSkipped() {
        var r = NothingFrameReassembler()
        #expect(r.feed(Data([0x00, 0x55, 0x55, 0x99]) + NothingFrameCodec.encode(a)) == [a])
    }

    @Test func corruptFrameDoesNotPoisonTheNextOne() {
        var r = NothingFrameReassembler()
        var bad = NothingFrameCodec.encode(b)
        bad[bad.count - 1] ^= 0xFF
        #expect(r.feed(bad + NothingFrameCodec.encode(a)) == [a])
    }

    @Test func oversizedLengthFieldIsRejectedWithoutStalling() {
        var r = NothingFrameReassembler()
        let fake = Data([0x55, 0x60, 0x01, 0x00, 0x00, 0xFF, 0xFF, 0x01]) // claims 65 KB payload
        #expect(r.feed(fake + NothingFrameCodec.encode(a)) == [a])
    }
}
