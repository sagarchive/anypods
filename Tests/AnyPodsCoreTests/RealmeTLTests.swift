import Foundation
import Testing
@testable import AnyPodsCore

/// Fake earbuds speaking the TL protocol. `replyMarker` selects how a reply marks itself (the spec shows both).
private actor FakeRealmeBuds: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = RealmeTLReassembler()
    private(set) var requests: [RealmeTLCodec.Packet] = []
    private var noise: UInt8 = 0x01
    private let replyMarker: UInt16
    private let ignoresSets: Bool

    init(replyMarker: UInt16 = 0x8000, ignoresSets: Bool = false) {
        self.replyMarker = replyMarker
        self.ignoresSets = ignoresSets
        (incoming, out) = AsyncStream<Data>.makeStream()
    }

    func send(_ data: Data) async throws {
        for packet in reassembler.feed(data) {
            requests.append(packet)
            let body: [UInt8]
            switch packet.command {
            case 0x0106: body = [0x00, 0x03, 0x01, 0xD2 /* 0x80|82 */, 0x02, 80, 0x03, 55]
            case 0x010C: body = [0x00, 0x01, 0x01, noise]
            case 0x0404:
                if !ignoresSets { noise = packet.data[2] }
                body = [0x00]
            default: body = [0x00]
            }
            out.yield(RealmeTLCodec.encode(.init(command: packet.command | replyMarker, transferID: packet.transferID, data: body)))
        }
    }

    func close() async { out.finish() }
}

@Suite struct RealmeTLTests {
    private let identity = DeviceIdentity(displayName: "realme Buds Air 5 Pro", bluetoothAddress: "AA:BB:CC:00:00:01", brand: .realme)

    // Golden vectors from docs/re/realme.md "Top 10 Features" (transferId 1).
    @Test func encodesTheDocumentedFrames() {
        #expect([UInt8](RealmeTLCodec.encode(.init(command: 0x0104, transferID: 1, data: Array("001".utf8)))) ==
                [0xAA, 0x0A, 0x00, 0x00, 0x04, 0x01, 0x01, 0x03, 0x00, 0x30, 0x30, 0x31])
        #expect([UInt8](RealmeTLCodec.encode(.init(command: 0x0106, transferID: 1))) ==
                [0xAA, 0x07, 0x00, 0x00, 0x06, 0x01, 0x01, 0x00, 0x00])
        #expect([UInt8](RealmeTLCodec.encode(.init(command: 0x0404, transferID: 1, data: [0x01, 0x01, 0x08]))) ==
                [0xAA, 0x0A, 0x00, 0x00, 0x04, 0x04, 0x01, 0x03, 0x00, 0x01, 0x01, 0x08])
    }

    @Test func reassemblesSplitMergedAndNoisyStreams() {
        let a = RealmeTLCodec.encode(.init(command: 0x8106, transferID: 1, data: [0x00, 0x00]))
        let b = RealmeTLCodec.encode(.init(command: 0x810C, transferID: 2, data: [0x00, 0x01, 0x01, 0x02]))
        var r = RealmeTLReassembler()
        #expect(r.feed(a.prefix(4)).isEmpty)                                  // split mid-frame
        #expect(r.feed(a.dropFirst(4) + b).map(\.transferID) == [1, 2])       // rest + a second frame in one read
        #expect(r.feed(Data([0x13, 0x37]) + a).map(\.transferID) == [1])      // junk before a frame is dropped
    }

    @Test func longPayloadUsesTwoByteLength() {
        let data = [UInt8](repeating: 0x5A, count: 200)
        let frame = RealmeTLCodec.encode(.init(command: 0x0122, transferID: 9, data: data))
        #expect(frame[1] & 0x80 != 0)                                          // varint continuation bit set
        var r = RealmeTLReassembler()
        #expect(r.feed(frame).first?.data == data)
    }

    @Test func skipsFragmentedAndMismatchedFrames() {
        var r = RealmeTLReassembler()
        var fragment = [UInt8](RealmeTLCodec.encode(.init(command: 0x0106, transferID: 1)))
        fragment[2] = 0x01                                                     // ctrlFlags: first fragment
        #expect(r.feed(Data(fragment)).isEmpty)
        var lying = [UInt8](RealmeTLCodec.encode(.init(command: 0x0106, transferID: 1, data: [0x00])))
        lying[7] = 0x05                                                        // declared data length disagrees
        #expect(r.feed(Data(lying)).isEmpty)
    }

    @Test func parsesBatteryAndNoise() throws {
        let bat = try #require(RealmeTLReassembler.parseBattery([0x00, 0x03, 0x01, 0xBC /* 0x80|60 */, 0x02, 55, 0x03, 0x7F]))
        #expect(bat.left == 60 && bat.isLeftCharging == true)
        #expect(bat.right == 55 && bat.isRightCharging == false)
        #expect(bat.caseLevel == nil)                                          // 0x7F = not present
        #expect(RealmeTLReassembler.parseBattery([0x01, 0x00]) == nil)         // non-zero status
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x01]) == .off)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x02]) == .transparency)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x10]) == .noiseCancellation)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x00]) == nil)   // adaptive value unverified: not guessed
    }

    @Test(arguments: [UInt16(0x8000), UInt16(0x0080)])
    func connectsDiscoversAndSwitchesNoiseMode(marker: UInt16) async throws {
        let fake = FakeRealmeBuds(replyMarker: marker)
        let d = RealmeTLDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)

        let caps = try await d.readCapabilities()
        #expect(caps.noiseModes == [.off, .noiseCancellation, .transparency])
        #expect(caps.support(for: .caseBattery) != nil)
        let snap = try await d.readSnapshot()
        #expect(snap.battery?.left == 82 && snap.noiseMode == .off)

        try await d.perform(.setNoiseMode(.transparency))
        #expect(try await d.readSnapshot().noiseMode == .transparency)
        let sets = await fake.requests.filter { $0.command == 0x0404 }
        #expect(sets.map(\.data) == [[0x01, 0x01, 0x02]])
    }

    @Test func connectSendsNoWritesAndUnsupportedCommandsAreRefused() async throws {
        let fake = FakeRealmeBuds()
        let d = RealmeTLDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        #expect(await fake.requests.allSatisfy { $0.command < 0x0400 })        // no setting written at connect
        await #expect(throws: DriverError.self) { try await d.perform(.setNoiseMode(.adaptive)) }
        await #expect(throws: DriverError.self) { try await d.perform(.setLowLatency(true)) }
    }

    @Test func aWriteTheEarbudsIgnoreIsReportedNotSwallowed() async throws {
        let fake = FakeRealmeBuds(ignoresSets: true)
        let d = RealmeTLDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        await #expect(throws: DriverError.self) { try await d.perform(.setNoiseMode(.noiseCancellation)) }
        #expect(try await d.readSnapshot().noiseMode == .off)
    }

    @Test func registryResolvesByServiceUUID() {
        let hit = DriverRegistry.defaultRegistry().resolve(rfcommServiceUUIDs: [RealmeTLCodec.serviceUUID.lowercased()])
        #expect(hit?.registration.descriptor.id == "realme.tl")
    }
}
