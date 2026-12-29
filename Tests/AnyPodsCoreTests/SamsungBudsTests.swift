import Foundation
import Testing
@testable import AnyPodsCore

private typealias ID = SamsungBudsCodec.MessageID

private func frame(_ id: UInt8, _ payload: [UInt8] = []) -> Data {
    (try? SamsungBudsCodec.encode(id, payload)) ?? Data()
}

/// A Buds2 extended status (revision 11, 39 bytes) with both buds in the ears.
private func extendedStatus(
    left: UInt8 = 80, right: UInt8 = 75, placement: UInt8 = 0x11, caseLevel: UInt8 = 0,
    equalizer: UInt8 = 0, noise: UInt8 = 0, charging: UInt8 = 0
) -> [UInt8] {
    var payload = [UInt8](repeating: 0, count: 39)
    payload[0] = 11
    payload[2] = left
    payload[3] = right
    payload[6] = placement
    payload[7] = caseLevel
    payload[9] = equalizer
    payload[12] = noise
    payload[36] = charging
    return payload
}

/// Fake earbuds. `writeReply` chooses how a setting write is answered.
private actor FakeGalaxyBuds: ByteTransport {
    enum WriteReply: Sendable { case acknowledge, noiseUpdate, silent }

    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = SamsungBudsReassembler()
    private(set) var requests: [SamsungBudsCodec.Frame] = []
    private let writeReply: WriteReply

    init(writeReply: WriteReply = .acknowledge, pushesStatus: Bool = true) {
        self.writeReply = writeReply
        (incoming, out) = AsyncStream<Data>.makeStream()
        if pushesStatus { out.yield(frame(ID.extendedStatusUpdated, extendedStatus())) }
    }

    func send(_ data: Data) async throws {
        for request in reassembler.feed(data) {
            requests.append(request)
            switch request.id {
            case ID.debugSKU:
                out.yield(frame(ID.debugSKU, Array("SM-R177NZWAXARSM-R177NZWAXAR".utf8)))
            case ID.noiseControls, ID.equalizer:
                switch writeReply {
                case .acknowledge: out.yield(frame(ID.acknowledgement, [request.id] + request.payload))
                case .noiseUpdate: out.yield(frame(ID.noiseControlsUpdate, request.payload + [0x11]))
                case .silent: break
                }
            default:
                break
            }
        }
    }

    func push(_ id: UInt8, _ payload: [UInt8]) { out.yield(frame(id, payload)) }

    func close() async { out.finish() }
}

@Suite struct SamsungBudsTests {
    private let identity = DeviceIdentity(displayName: "Galaxy Buds2", bluetoothAddress: "AA:BB:CC:00:00:03", brand: .samsung)

    // MARK: Codec

    @Test func encodesTheGoldenFrameAndComputesXModem() throws {
        #expect([UInt8](try SamsungBudsCodec.encode(ID.debugSKU)) == [0xFD, 0x03, 0x00, 0x22, 0x20, 0x04, 0xDD])
        #expect(SamsungBudsCodec.crc16([0x22]) == 0x0420)
        #expect(SamsungBudsCodec.crc16(Array("123456789".utf8)) == 0x31C3)
    }

    @Test func unknownHeaderBitsAreMaskedAndResponseAndFragmentBitsAreRead() throws {
        var bytes = [UInt8](frame(ID.noiseControlsUpdate, [0x01, 0x11]))
        bytes[2] |= 0xCC   // bits 10, 11, 14, 15
        var reassembler = SamsungBudsReassembler()
        let plain = try #require(reassembler.feed(Data(bytes)).first)
        #expect(plain == SamsungBudsCodec.Frame(id: ID.noiseControlsUpdate, payload: [0x01, 0x11]))
        bytes[2] |= 0x30   // bits 12 and 13
        let flagged = try #require(reassembler.feed(Data(bytes)).first)
        #expect(flagged.isResponse && flagged.isFragment)
    }

    @Test func reassemblesSplitMergedAndNoisyStreams() {
        let a = frame(ID.noiseControlsUpdate, [0x01, 0x11])
        let b = frame(ID.acknowledgement, [ID.equalizer, 0x02])
        var reassembler = SamsungBudsReassembler()
        #expect(reassembler.feed(a.prefix(2)).isEmpty)                                            // split inside the header
        #expect(reassembler.feed(a.dropFirst(2).prefix(3)).isEmpty)                               // split inside the body
        #expect(reassembler.feed(a.dropFirst(5) + b).map(\.id) == [ID.noiseControlsUpdate, ID.acknowledgement])
        #expect(reassembler.feed(Data([0x13, 0x37, 0xDD]) + a).map(\.id) == [ID.noiseControlsUpdate])
    }

    @Test func aFrameWithABadCRCIsDropped() {
        var bad = [UInt8](frame(ID.noiseControlsUpdate, [0x01, 0x11]))
        bad[4] = 0x02   // payload no longer matches the CRC
        var reassembler = SamsungBudsReassembler()
        let good = frame(ID.acknowledgement, [ID.equalizer, 0x02])
        #expect(reassembler.feed(Data(bad) + good).map(\.id) == [ID.acknowledgement])
    }

    @Test func parsesTheBuds2ExtendedStatus() throws {
        let payload = extendedStatus(left: 64, right: 58, placement: 0x12, caseLevel: 90, equalizer: 3, noise: 2, charging: 0x11)
        let status = try #require(SamsungBudsCodec.parseExtendedStatus(payload))
        let battery = try #require(status.battery)
        #expect(battery.left == 64 && battery.right == 58 && battery.caseLevel == 90)
        #expect(battery.isLeftCharging == true && battery.isRightCharging == false && battery.isCaseCharging == true)
        #expect(status.leftPlacement == 1 && status.rightPlacement == 2)
        #expect(status.equalizer == 3 && status.noise == 2)
    }

    @Test func aCaseLevelOfZeroIsUnknown() throws {
        let status = try #require(SamsungBudsCodec.parseExtendedStatus(extendedStatus(caseLevel: 0, charging: 0x04)))
        let battery = try #require(status.battery)
        #expect(battery.caseLevel == nil && battery.isCaseCharging == nil)
        #expect(battery.isRightCharging == true)
    }

    @Test func chargingIsNotReadFromALongerLayoutOrAnOldRevision() throws {
        var longer = extendedStatus(charging: 0x15)
        longer += [UInt8](repeating: 0, count: 14)   // 53 bytes, the Buds3 Pro size
        let longerBattery = try #require(SamsungBudsCodec.parseExtendedStatus(longer)?.battery)
        #expect(longerBattery.left == 80 && longerBattery.isLeftCharging == nil)
        var old = extendedStatus(charging: 0x15)
        old[0] = 9
        let oldBattery = try #require(SamsungBudsCodec.parseExtendedStatus(old)?.battery)
        #expect(oldBattery.left == 80 && oldBattery.isLeftCharging == nil)
    }

    @Test func parsesTheShortStatus() throws {
        let status = try #require(SamsungBudsCodec.parseStatus([1, 70, 65, 1, 1, 0x33, 40, 0x04]))
        let battery = try #require(status.battery)
        #expect(battery.left == 70 && battery.right == 65 && battery.caseLevel == 40)
        #expect(battery.isRightCharging == true && battery.isLeftCharging == false)
        #expect(status.leftPlacement == 3 && status.rightPlacement == 3)
        #expect(status.noise == nil && status.equalizer == nil)
    }

    @Test func shortPayloadsParseToNothing() {
        for count in 0..<7 {
            #expect(SamsungBudsCodec.parseStatus([UInt8](repeating: 1, count: count)) == nil)
        }
        for count in 0..<8 {
            #expect(SamsungBudsCodec.parseExtendedStatus([UInt8](repeating: 1, count: count)) == nil)
        }
        let minimal = SamsungBudsCodec.parseExtendedStatus([UInt8](repeating: 1, count: 8))
        #expect(minimal != nil && minimal?.equalizer == nil && minimal?.noise == nil)
        #expect(SamsungBudsCodec.parseModel(Array("SM-R177".utf8)) == nil)
    }

    @Test(arguments: [
        (0x11, WearStatus.worn),
        (0x12, .leftOnly),
        (0x21, .rightOnly),
        (0x22, .notWorn),
        (0x23, .notWorn),
        (0x33, .inCase),
        (0x34, .inCase),
        (0x44, .inCase),
        (0x13, .leftOnly),
        (0x41, .rightOnly),
        (0x00, nil),
        (0x55, nil),
    ] as [(UInt8, WearStatus?)])
    func everyPlacementValueMapsToItsWearStatus(placement: UInt8, expected: WearStatus?) {
        #expect(SamsungBudsCodec.wearStatus(left: placement >> 4, right: placement & 0x0F) == expected)
    }

    @Test func readsTheModelFromTheSKUReply() {
        #expect(SamsungBudsCodec.parseModel(Array("SM-R177NZWAXARSM-R177NZWAXAR".utf8)) == "SM-R177")
        #expect(SamsungBudsCodec.parseModel([UInt8](repeating: 0, count: 28)) == nil)
    }

    // MARK: Safety guard

    @Test func theSafetyGuardBlocksEveryListedMessage() {
        var blocked: [UInt8] = [80, 185, 187, 188, 189, 190, 18, 19, 21, 22, 23, 32, 42, 75, 82, 83, 86, 141, 172, 173, 114]
        blocked += Array(48...61)
        for id in blocked {
            #expect(SamsungBudsSafetyGuard.isBlocked(id), "id \(id)")
            #expect(throws: DriverError.self) { try SamsungBudsCodec.encode(id) }
        }
        #expect(SamsungBudsSafetyGuard.blockedMessages.count == blocked.count)
        for id in [ID.debugSKU, ID.noiseControls, ID.equalizer, ID.managerInfo] {
            #expect(!SamsungBudsSafetyGuard.isBlocked(id))
        }
    }

    // MARK: Driver

    @Test func registryResolvesByServiceUUID() {
        let hit = DriverRegistry.defaultRegistry().resolve(rfcommServiceUUIDs: [SamsungBudsCodec.serviceUUID.lowercased()])
        #expect(hit?.registration.descriptor.id == "samsung.buds")
    }

    @Test func connectSendsOnlyTheHandshake() async throws {
        let fake = FakeGalaxyBuds()
        let driver = SamsungBudsDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        let requests = await fake.requests
        #expect(requests.map(\.id) == [ID.managerInfo, ID.debugSKU])
        #expect(requests.first?.payload == [0x01, 0x02, 34])

        let capabilities = try await driver.readCapabilities()
        #expect(capabilities.noiseModes == [.off, .noiseCancellation, .transparency])
        #expect(capabilities.equalizerPresets.map(\.title) == ["Normal", "Bass boost", "Soft", "Dynamic", "Clear", "Treble boost"])
        #expect(capabilities.support(for: .wearDetection)?.confidence == .protocolKnown)
        #expect(capabilities.support(for: .caseBattery) == nil)

        let snapshot = try await driver.readSnapshot()
        #expect(snapshot.battery?.left == 80 && snapshot.battery?.right == 75)
        #expect(snapshot.noiseMode == .off)
        #expect(snapshot.equalizer?.preset == "normal")
        #expect(snapshot.wearStatus == .worn)
        #expect(snapshot.identity.model == "SM-R177")
    }

    @Test(arguments: [true, false])
    func aNoiseWriteIsAppliedWhenTheEarbudsReportIt(byNoiseUpdate: Bool) async throws {
        let fake = FakeGalaxyBuds(writeReply: byNoiseUpdate ? .noiseUpdate : .acknowledge)
        let driver = SamsungBudsDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        try await driver.perform(.setNoiseMode(.noiseCancellation))

        #expect(try await driver.readSnapshot().noiseMode == .noiseCancellation)
        #expect(await fake.requests.filter { $0.id == ID.noiseControls }.map(\.payload) == [[0x01]])
    }

    @Test func aWriteTheEarbudsDoNotConfirmIsRejected() async throws {
        let fake = FakeGalaxyBuds(writeReply: .silent)
        let driver = SamsungBudsDriver(timeout: .milliseconds(500)) { _ in fake }
        try await driver.connect(to: identity)

        do {
            try await driver.perform(.setNoiseMode(.transparency))
            Issue.record("expected deviceRejected")
        } catch DriverError.deviceRejected {
        } catch {
            Issue.record("expected deviceRejected, got \(error)")
        }
        #expect(try await driver.readSnapshot().noiseMode == .off)
        await #expect(throws: DriverError.self) { try await driver.perform(.setEqualizerPreset("soft")) }
        #expect(try await driver.readSnapshot().equalizer?.preset == "normal")
    }

    @Test func anEqualizerPresetIsWrittenAndConfirmed() async throws {
        let fake = FakeGalaxyBuds()
        let driver = SamsungBudsDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        try await driver.perform(.setEqualizerPreset("treble_boost"))

        #expect(try await driver.readSnapshot().equalizer?.preset == "treble_boost")
        #expect(await fake.requests.filter { $0.id == ID.equalizer }.map(\.payload) == [[0x05]])
    }

    @Test func unsupportedCommandsSendNothing() async throws {
        let fake = FakeGalaxyBuds()
        let driver = SamsungBudsDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        await #expect(throws: DriverError.self) { try await driver.perform(.setNoiseMode(.adaptive)) }
        await #expect(throws: DriverError.self) { try await driver.perform(.setNoiseState(.anc(level: 2))) }
        await #expect(throws: DriverError.self) { try await driver.perform(.setEqualizerPreset("rock")) }
        await #expect(throws: DriverError.self) { try await driver.perform(.setTouchLock(true)) }
        #expect(await fake.requests.map(\.id) == [ID.managerInfo, ID.debugSKU])
    }

    @Test func aLateStatusPushAddsTheControlsAndReachesTheCallback() async throws {
        let fake = FakeGalaxyBuds(pushesStatus: false)
        let (pushed, continuation) = AsyncStream<HeadphoneSnapshot>.makeStream()
        let driver = SamsungBudsDriver(timeout: .milliseconds(200), onUnsolicited: { continuation.yield($0) }) { _ in fake }
        try await driver.connect(to: identity)
        #expect(try await driver.readCapabilities().features.isEmpty)

        var iterator = pushed.makeAsyncIterator()
        await fake.push(ID.extendedStatusUpdated, extendedStatus(caseLevel: 55, noise: 1))
        let first = await iterator.next()
        #expect(first?.noiseMode == .noiseCancellation && first?.battery?.caseLevel == 55)
        #expect(try await driver.readCapabilities().support(for: .caseBattery) != nil)

        // Lid closed: the case reads 0, which keeps the last level instead of showing 0%.
        await fake.push(ID.statusUpdated, [1, 79, 74, 1, 1, 0x44, 0, 0])
        let second = await iterator.next()
        #expect(second?.battery?.caseLevel == 55 && second?.battery?.left == 79)
        #expect(second?.wearStatus == .inCase)

        await fake.push(ID.noiseControlsUpdate, [2, 0x11])
        let third = await iterator.next()
        #expect(third?.noiseMode == .transparency)
    }
}
