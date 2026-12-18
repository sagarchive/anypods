import Foundation
import Testing
@testable import AnyPodsCore

struct FakeHeadsetHarnessTests {

    @Test func supportsChunkedSplitReadsAndMergedMultiFrameReads() async throws {
        let frameA = Data([0xAA, 0x01, 0x02, 0x03])
        let frameB = Data([0xBB, 0x04, 0x05])

        let headset = FakeHeadset { outbound in
            if outbound == Data([0x01]) {
                return .reply([frameA], chunkSize: 1)
            }
            return .reply([frameA, frameB], merged: true)
        }

        var iter = headset.incoming.makeAsyncIterator()

        // 1-byte split read
        try await headset.send(Data([0x01]))
        var collected = Data()
        for _ in 0..<frameA.count {
            if let chunk = await iter.next() {
                #expect(chunk.count == 1)
                collected.append(chunk)
            }
        }
        #expect(collected == frameA)

        // Merged two frames in one read
        try await headset.send(Data([0x02]))
        let merged = await iter.next()
        #expect(merged == frameA + frameB)

        await headset.close()
        #expect(await headset.isClosed)
    }

    @Test func supportsDelayedRepliesRejectedSetsAndUnsolicitedNotifications() async throws {
        let ack = Data([0x06])
        let unsolicited = Data([0xE0, 0x01, 0x55])

        let headset = FakeHeadset { outbound in
            if outbound == Data([0x10]) { return .reject(ack: ack) }
            if outbound == Data([0x20]) { return .drop }
            return .delayed([Data([0x99])], after: .milliseconds(25))
        }

        var iter = headset.incoming.makeAsyncIterator()

        try await headset.send(Data([0x10]))
        #expect(await iter.next() == ack)

        // Dropped frame produces no bytes; delayed reply arrives cleanly.
        try await headset.send(Data([0x20]))
        try await headset.send(Data([0x30]))
        #expect(await iter.next() == Data([0x99]))

        // Unsolicited notification arrives without any outbound send.
        await headset.pushUnsolicited(unsolicited, after: .milliseconds(15))
        #expect(await iter.next() == unsolicited)

        let recorded = await headset.sentFrames
        #expect(recorded == [Data([0x10]), Data([0x20]), Data([0x30])])
        await headset.close()
    }
}
