import Testing
import Foundation
@testable import AnyPodsCore

actor FakeNothingHeadset: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = NothingFrameReassembler()
    private let ignoresSets: Bool

    private(set) var noiseByte: UInt8 = 0x01 // ANC High
    private(set) var lowLatency: Bool = false
    private(set) var receivedCommands: [UInt16] = []

    init(ignoresSets: Bool = false) {
        (incoming, out) = AsyncStream<Data>.makeStream()
        self.ignoresSets = ignoresSets
    }

    func send(_ data: Data) async throws {
        for frame in reassembler.feed(data) {
            receivedCommands.append(frame.command)
            switch frame.command {
            case 0xC006:
                out.yield(NothingFrameCodec.encode(.init(command: 0xC006, payload: Data("1.0.4".utf8))))
            case 0xC007:
                // 3 items: Left 85%, Right 90% charging, Case 60%
                let payload = Data([0x03, 0x02, 85, 0x03, 0xDA /* 0x80|90 */, 0x04, 60])
                out.yield(NothingFrameCodec.encode(.init(command: 0xC007, payload: payload)))
            case 0xC01E:
                out.yield(NothingFrameCodec.encode(.init(command: 0xC01E, payload: Data([0x01, noiseByte, 0x00]))))
            case 0xF00F:
                if !ignoresSets, frame.payload.count >= 2 { noiseByte = frame.payload[1] }
            case 0xC041:
                out.yield(NothingFrameCodec.encode(.init(command: 0xC041, payload: Data([lowLatency ? 0x01 : 0x02]))))
            case 0xF040:
                if !ignoresSets, let first = frame.payload.first { lowLatency = (first == 0x01) }
            default:
                break
            }
        }
    }

    func pushUnsolicitedTransparency() {
        noiseByte = 0x07
        out.yield(NothingFrameCodec.encode(.init(command: 0x401E, payload: Data([0x01, 0x07, 0x00]))))
    }

    func close() async { out.finish() }
}

struct NothingNTLinkDriverTests {
    private let identity = DeviceIdentity(displayName: "Nothing Ear (a)", brand: .nothing)

    @Test func handlesOnlyNTLinkServiceUUID() {
        let driver = NothingNTLinkDriver { _ in FakeNothingHeadset() }
        #expect(driver.canHandle(identity: identity, serviceUUIDs: [NothingFrameCodec.serviceUUID.uppercased()]))
        #expect(!driver.canHandle(identity: identity, serviceUUIDs: [SonyFrameCodec.serviceUUIDv2]))
    }

    @Test func connectProbesAndReadsPerEarbudAndCaseBattery() async throws {
        let fake = FakeNothingHeadset()
        let driver = NothingNTLinkDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        let caps = try await driver.readCapabilities()
        #expect(Set(caps.userVisibleFeatures).isSuperset(of: [.battery, .perEarbudBattery, .caseBattery, .noiseControl, .transparency, .lowLatencyMode]))

        let snap = try await driver.readSnapshot()
        #expect(snap.battery?.left == 85)
        #expect(snap.battery?.right == 90)
        #expect(snap.battery?.isRightCharging == true)
        #expect(snap.battery?.caseLevel == 60)
        #expect(snap.noiseMode == .noiseCancellation)
        #expect(snap.lowLatency == false)
    }

    @Test func switchesNoiseModeAndLowLatencyWithReadBack() async throws {
        let fake = FakeNothingHeadset()
        let driver = NothingNTLinkDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        try await driver.perform(.setNoiseMode(.transparency))
        try await driver.perform(.setLowLatency(true))
        let snap = try await driver.readSnapshot()
        #expect(snap.noiseMode == .transparency)
        #expect(snap.lowLatency == true)
    }

    @Test func ignoredSetThrowsDeviceRejected() async throws {
        let fake = FakeNothingHeadset(ignoresSets: true)
        let driver = NothingNTLinkDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        do {
            try await driver.perform(.setNoiseMode(.off))
            Issue.record("expected deviceRejected")
        } catch DriverError.deviceRejected {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test func infersBrandAndFormFactorAccurately() {
        #expect(HeadphoneBrand.infer(fromName: "ULT WEAR") == .sony)
        #expect(DeviceFormFactor.infer(name: "ULT WEAR") == .overEar)
        #expect(HeadphoneBrand.infer(fromName: "Alex’s AirPods Pro") == .apple)
        #expect(DeviceFormFactor.infer(name: "Alex’s AirPods Pro") == .earbuds)
        #expect(HeadphoneBrand.infer(fromName: "realme Buds Air 5 Pro") == .realme)
        #expect(DeviceFormFactor.infer(name: "realme Buds Air 5 Pro") == .earbuds)
        #expect(DeviceFormFactor.infer(name: "Xiaomi Sound Outdoor") == .speaker)
    }
}
