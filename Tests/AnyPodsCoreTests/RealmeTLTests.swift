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
    private let setStatus: UInt8

    init(replyMarker: UInt16 = 0x8000, ignoresSets: Bool = false, setStatus: UInt8 = 0x00) {
        self.replyMarker = replyMarker
        self.ignoresSets = ignoresSets
        self.setStatus = setStatus
        (incoming, out) = AsyncStream<Data>.makeStream()
    }

    func send(_ data: Data) async throws {
        for packet in reassembler.feed(data) {
            requests.append(packet)
            let body: [UInt8]
            switch packet.command {
            case 0x0106: body = [0x00, 0x03, 0x01, 0xD2 /* 0x80|82 */, 0x02, 80, 0x03, 55]
            case 0x010C: body = [0x00, 0x01, 0x01, packet.data == [0x01] ? noise : 0x00]   // like the real buds: no query, no mode
            case 0x0404:
                if !ignoresSets && setStatus == 0 { noise = packet.data[2] }
                body = [setStatus]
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

    @Test func anAnsweredNoiseReadShowsTheNoiseCardAndZeroIsUnknown() async throws {
        // An unqueried read answers `00 01 01 00` whatever the mode is: the card still shows, the mode stays unknown.
        #expect(RealmeTLReassembler.noiseReadAnswered([0x00, 0x01, 0x01, 0x00]))
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x00]) == nil)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x55]) == nil)   // a value nobody has named stays unknown
        #expect(!RealmeTLReassembler.noiseReadAnswered([0x01, 0x01, 0x01, 0x00]))      // non-zero status
        #expect(!RealmeTLReassembler.noiseReadAnswered([0x00, 0x01]))                  // truncated
    }

    @Test func aPresetWriteIsAcknowledgedByTheRepliesTheBudsReallySend() {
        // Real Buds Air 5 Pro: `0406 02` (tx 0x12) was answered by `810F 00` and `8124 ...`, both tx 0x12, plus event `0504 02`.
        let ack = RealmeTLCodec.Packet(command: 0x810F, transferID: 0x12, data: [0x00])
        #expect(ack.isReply(to: 0x0406, transferID: 0x12))
        #expect(!RealmeTLCodec.Packet(command: 0x0504, transferID: 0x12, data: [0x02]).isReply(to: 0x0406, transferID: 0x12))
        #expect(!ack.isReply(to: 0x0406, transferID: 0x13))
        #expect(RealmeTLProtocol.parseEqPreset([0x00, 0x02]) == "deep_bass")
        #expect(RealmeTLProtocol.parseEqPreset([0x00, 0x04]) == "custom")   // a saved custom profile, not a fifth built-in
    }

    @Test func aNoiseEventFromTheEarbudsReadsLikeAReply() {
        #expect(RealmeTLReassembler.noiseEventAsReply([0x03, 0x01, 0x01, 0x08]) == [0x00, 0x01, 0x01, 0x08])
        #expect(RealmeTLReassembler.parseNoiseState([0x00, 0x01, 0x01, 0x04]) == .anc(level: 3))   // Max
        #expect(RealmeTLReassembler.parseNoiseState([0x00, 0x01, 0x01, 0x08]) == .anc(adaptive: true))
        #expect(RealmeTLReassembler.noiseEventAsReply([0x01, 0x03, 0x01, 0x64]) == nil)   // battery event
        #expect(RealmeTLReassembler.noiseEventAsReply([0x03, 0x01]) == nil)               // truncated
    }

    @Test func aRefusalWhileInTheCaseSaysWearTheEarbuds() async throws {
        let fake = FakeRealmeBuds(setStatus: 0x0E)
        let d = RealmeTLDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        await #expect(throws: DriverError.self) { try await d.perform(.setNoiseMode(.transparency)) }
        do { try await d.perform(.setNoiseMode(.transparency)) } catch DriverError.notWorn {} catch { Issue.record("expected notWorn, got \(error)") }
    }

    @Test func batteryEventsMergeByPartAndOtherEventsAreIgnored() throws {
        // Real events from a Buds Air 5 Pro. Full: L100 R90 case 100. Partial: left and case only.
        let full = try #require(RealmeTLReassembler.parseBatteryEvent([0x01, 0x03, 0x01, 0x64, 0x02, 0x5A, 0x03, 0x64]))
        #expect(full.left == 100 && full.right == 90 && full.caseLevel == 100)
        let partial = try #require(RealmeTLReassembler.parseBatteryEvent([0x01, 0x02, 0x01, 0x64, 0x03, 0x00]))
        #expect(partial.left == 100 && partial.right == nil && partial.caseLevel == nil)   // case 0 = not reporting
        let merged = partial.merged(over: full)
        #expect(merged.left == 100 && merged.right == 90 && merged.caseLevel == 100)      // the right bud is kept
        #expect(RealmeTLReassembler.parseBatteryEvent([0x02, 0x03, 0x01, 0x03, 0x02, 0x00, 0x03, 0x04]) == nil)   // other event id
        #expect(RealmeTLReassembler.parseBatteryEvent([0x03, 0x01, 0x01, 0x01]) == nil)
    }

    @Test(arguments: [
        ([0x02, 0x03, 0x01, 0x00, 0x02, 0x00, 0x03, 0x04] as [UInt8], WearStatus.inCase),
        ([0x02, 0x03, 0x01, 0x01, 0x02, 0x00, 0x03, 0x04] as [UInt8], WearStatus.notWorn),
        ([0x02, 0x03, 0x01, 0x03, 0x02, 0x00, 0x03, 0x04] as [UInt8], WearStatus.leftOnly),
        ([0x02, 0x03, 0x01, 0x03, 0x02, 0x03, 0x03, 0x04] as [UInt8], WearStatus.worn),
        ([0x02, 0x03, 0x01, 0x01, 0x02, 0x01, 0x03, 0x04] as [UInt8], WearStatus.notWorn),
    ])
    func everyWearFrameFromRealEarbudsMapsToItsStatus(frame: [UInt8], expected: WearStatus) throws {
        let event = try #require(RealmeTLReassembler.parseWearEvent(frame))
        #expect(RealmeTLReassembler.wearStatus(left: event.left, right: event.right) == expected)
    }

    @Test func onlyTheRightBudInTheEarIsRightOnlyAndUnknownValuesCountForNothing() {
        #expect(RealmeTLReassembler.wearStatus(left: 0x00, right: 0x03) == .rightOnly)
        #expect(RealmeTLReassembler.wearStatus(left: nil, right: nil) == nil)
        #expect(RealmeTLReassembler.wearStatus(left: 0x55, right: 0x7F) == nil)
        #expect(RealmeTLReassembler.wearStatus(left: 0x03, right: 0x55) == .leftOnly)
    }

    @Test func aBatteryEventIsNotAWearEventAndATruncatedOneIsIgnored() {
        #expect(RealmeTLReassembler.parseWearEvent([0x01, 0x03, 0x01, 0x64, 0x02, 0x64, 0x03, 0x5A]) == nil)
        #expect(RealmeTLReassembler.parseWearEvent([0x02, 0x03, 0x01, 0x03, 0x02]) == nil)   // count says 3, only 1.5 entries
        #expect(RealmeTLReassembler.parseWearEvent([0x02]) == nil)
    }

    @Test func aPartialWearEventKeepsTheOtherBudFromBefore() throws {
        let before = try #require(RealmeTLReassembler.parseWearEvent([0x02, 0x03, 0x01, 0x03, 0x02, 0x03, 0x03, 0x04]))
        let leftOut = try #require(RealmeTLReassembler.parseWearEvent([0x02, 0x01, 0x01, 0x01]))
        #expect(leftOut.right == nil)
        let merged = leftOut.merged(over: before)
        #expect(RealmeTLReassembler.wearStatus(left: merged.left, right: merged.right) == .rightOnly)
        #expect(RealmeTLReassembler.parseWearEvent([0x02, 0x01, 0x03, 0x04]) == nil)   // case entry alone says nothing about the buds
    }

    @Test func acceptsTrailingBytesAfterTheDeclaredData() throws {
        // Captured from a real realme Buds Air 5 Pro (2026-12-21): the 0x0100 reply declares 5 data bytes and sends 2 more.
        // Rejecting it made every connect time out.
        let frame = Data([0xAA, 0x0E, 0x00, 0x00, 0x00, 0x81, 0x01, 0x05, 0x00, 0x00, 0xBF, 0x2F, 0x5A, 0x64, 0x45, 0x00])
        var r = RealmeTLReassembler()
        let packet = try #require(r.feed(frame).first)
        #expect(packet.command == 0x8100 && packet.transferID == 1)
        #expect(packet.data == [0x00, 0xBF, 0x2F, 0x5A, 0x64])
        #expect(packet.isReply(to: 0x0100, transferID: 1))
        // A body shorter than the declared length is still rejected.
        var short = [UInt8](frame); short[7] = 0x09
        #expect(r.feed(Data(short)).isEmpty)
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
        // Real reply with a bud out of the case: left 100, case 0, no right entry. Case 0 is "not reporting", not 0%.
        let partial = try #require(RealmeTLReassembler.parseBattery([0x00, 0x02, 0x01, 0x64, 0x03, 0x00]))
        #expect(partial.left == 100 && partial.right == nil && partial.caseLevel == nil)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x01]) == .off)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x02]) == .transparency)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x10]) == .noiseCancellation)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x04]) == .noiseCancellation)
        #expect(RealmeTLReassembler.parseNoiseMode([0x00, 0x01, 0x01, 0x08]) == .adaptive)
    }

    @Test(arguments: [UInt16(0x8000), UInt16(0x0080)])
    func connectsDiscoversAndSwitchesNoiseMode(marker: UInt16) async throws {
        let fake = FakeRealmeBuds(replyMarker: marker)
        let d = RealmeTLDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)

        let caps = try await d.readCapabilities()
        #expect(caps.noiseModes == [.off, .noiseCancellation, .adaptive, .transparency])
        #expect(caps.support(for: .caseBattery) != nil)
        let snap = try await d.readSnapshot()
        #expect(snap.battery?.left == 82 && snap.noiseMode == .off)

        try await d.perform(.setNoiseMode(.transparency))
        #expect(try await d.readSnapshot().noiseMode == .transparency)
        let sets = await fake.requests.filter { $0.command == 0x0404 }
        #expect(sets.map(\.data) == [[0x01, 0x01, 0x02]])
        #expect(await fake.requests.filter { $0.command == 0x010C }.allSatisfy { $0.data == [0x01] })   // every read asks for the live mode
    }

    @Test func connectSendsNoWritesAndUnsupportedCommandsAreRefused() async throws {
        let fake = FakeRealmeBuds()
        let d = RealmeTLDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        #expect(await fake.requests.allSatisfy { $0.command < 0x0400 })        // no setting written at connect
        await #expect(throws: DriverError.self) { try await d.perform(.setNoiseMode(.windReduction)) }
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
