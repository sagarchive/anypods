import Foundation
import Testing
@testable import AnyPodsCore

/// Full-featured fake Nothing Ear (2024) (`B171`) headset exercising every confirmed Stage 2 feature.
private actor FullFakeNothingHeadset: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = NothingFrameReassembler()

    var noiseByte: UInt8 = 0x01
    var lowLatency: Bool = false
    var eqPreset: UInt8 = 0x00
    var simpleEqPayload: Data
    var advancedEqEnabled: Bool = false
    var advancedEqPayload: Data
    var gestureTuples: [NothingProtocol.RawGestureTuple] = [
        .init(device: 0x02, button: 0x01, gesture: 0x02, operation: 0x09), // L double -> next
        .init(device: 0x03, button: 0x01, gesture: 0x02, operation: 0x09), // R double -> next
        .init(device: 0x02, button: 0x01, gesture: 0x07, operation: 0x0A), // L hold -> ANC
        .init(device: 0x03, button: 0x01, gesture: 0x07, operation: 0x0A), // R hold -> ANC
    ]
    var wearEnabled = true
    var multipointEnabled = true
    var hosts: [(connected: UInt8, mac: [UInt8], name: String)] = [
        (2, [0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33], "MacBook Pro"),
        (0, [0x11, 0x22, 0x33, 0x44, 0x55, 0x66], "Pixel 9"),
    ]
    var ultraBassEnabled: UInt8 = 1
    var ultraBassLevel: UInt8 = 3
    var spatialMode: [UInt8] = [0x01, 0x00]
    var highResEnabled = true
    var receivedFindCommands: [Data] = []

    init() {
        (incoming, out) = AsyncStream<Data>.makeStream()
        simpleEqPayload = (try? NothingProtocol.encodeSimpleEq(totalGainDb: 0, bands: [
            PEQBand(filterType: .lowShelf, frequencyHz: 140, gainDb: 1, qFactor: 0.8),
            PEQBand(filterType: .peaking, frequencyHz: 980, gainDb: 0, qFactor: 0.7),
            PEQBand(filterType: .highShelf, frequencyHz: 3500, gainDb: 2, qFactor: 1.0),
        ])) ?? Data()
        advancedEqPayload = (try? NothingProtocol.encodeAdvancedEq(profileIndex: 0, totalGainDb: -6, bands: [
            PEQBand(filterType: .peaking, frequencyHz: 55, gainDb: 2.0, qFactor: 1.0),
            PEQBand(filterType: .peaking, frequencyHz: 1000, gainDb: -1.5, qFactor: 1.4),
        ])) ?? Data()
    }

    func send(_ data: Data) async throws {
        for frame in reassembler.feed(data) {
            switch frame.command {
            case NothingProtocol.Cmd.getDeviceInfo:
                reply(frame.command, Data("B171".utf8))
            case NothingProtocol.Cmd.getFirmwareVersion:
                reply(frame.command, Data("1.0.1.74".utf8))
            case NothingProtocol.Cmd.getBattery:
                reply(frame.command, Data([0x03, 0x02, 80, 0x03, 0xD5 /* 0x80|85 */, 0x04, 55]))
            case NothingProtocol.Cmd.getNoiseControl:
                reply(frame.command, Data([0x01, noiseByte, 0x00]))
            case NothingProtocol.Cmd.setNoiseControl:
                if frame.payload.count >= 2 { noiseByte = frame.payload[1] }
            case NothingProtocol.Cmd.getLowLatency:
                reply(frame.command, Data([lowLatency ? 0x01 : 0x02]))
            case NothingProtocol.Cmd.setLowLatency:
                if let first = frame.payload.first { lowLatency = (first == 0x01) }
            case NothingProtocol.Cmd.getEqPreset:
                reply(frame.command, Data([eqPreset]))
            case NothingProtocol.Cmd.setEqPreset:
                if let first = frame.payload.first { eqPreset = first }
            case NothingProtocol.Cmd.getSimpleEq:
                reply(frame.command, simpleEqPayload)
            case NothingProtocol.Cmd.setSimpleEq:
                simpleEqPayload = frame.payload
            case NothingProtocol.Cmd.getAdvancedEqMode:
                reply(frame.command, Data([advancedEqEnabled ? 0x01 : 0x00]))
            case NothingProtocol.Cmd.setAdvancedEqMode:
                advancedEqEnabled = (frame.payload.first ?? 0) != 0
            case NothingProtocol.Cmd.getAdvancedEqBands:
                reply(frame.command, advancedEqPayload)
            case NothingProtocol.Cmd.setAdvancedEqBands:
                advancedEqPayload = frame.payload
            case NothingProtocol.Cmd.getGestures:
                reply(frame.command, NothingProtocol.encodeGestureTuples(gestureTuples))
            case NothingProtocol.Cmd.setGestures:
                if let updates = NothingProtocol.parseGestureTuples(frame.payload) {
                    for u in updates {
                        if let idx = gestureTuples.firstIndex(where: { $0.device == u.device && $0.button == u.button && $0.gesture == u.gesture }) {
                            gestureTuples[idx] = u
                        } else {
                            gestureTuples.append(u)
                        }
                    }
                }
            case NothingProtocol.Cmd.getWearDetection:
                reply(frame.command, Data([0x01, 0x01, wearEnabled ? 0x01 : 0x00]))
            case NothingProtocol.Cmd.setWearDetection:
                if frame.payload.count >= 3 { wearEnabled = frame.payload[2] == 0x01 }
            case NothingProtocol.Cmd.getMultipointEnabled:
                reply(frame.command, Data([multipointEnabled ? 0x01 : 0x00]))
            case NothingProtocol.Cmd.setMultipointEnabled:
                multipointEnabled = (frame.payload.first ?? 0) != 0
            case NothingProtocol.Cmd.getMultipointList:
                var payload = Data([0x01, 0x00, UInt8(hosts.count)])
                for h in hosts {
                    let nameBytes = [UInt8](h.name.utf8)
                    payload.append(contentsOf: [h.connected, 0x00] + h.mac + [UInt8(nameBytes.count)] + nameBytes)
                }
                reply(frame.command, payload)
            case NothingProtocol.Cmd.setMultipointHost:
                if frame.payload.count == 7 {
                    let connect = frame.payload[0] == 0x01
                    let mac = Array(frame.payload[1..<7])
                    for i in hosts.indices where hosts[i].mac == mac {
                        hosts[i].connected = connect ? 1 : 0
                    }
                }
            case NothingProtocol.Cmd.getUltraBass:
                reply(frame.command, Data([ultraBassEnabled, ultraBassLevel]))
            case NothingProtocol.Cmd.setUltraBass:
                if frame.payload.count >= 2 {
                    ultraBassEnabled = frame.payload[0]
                    ultraBassLevel = frame.payload[1]
                }
            case NothingProtocol.Cmd.getSpatialAudio:
                reply(frame.command, Data(spatialMode))
            case NothingProtocol.Cmd.setSpatialAudio:
                spatialMode = [UInt8](frame.payload)
            case NothingProtocol.Cmd.getHighResCodec:
                reply(frame.command, Data([highResEnabled ? 0x01 : 0x00]))
            case NothingProtocol.Cmd.setHighResCodec:
                highResEnabled = (frame.payload.first ?? 0) != 0
            case NothingProtocol.Cmd.setFindEarbuds:
                receivedFindCommands.append(frame.payload)
            default:
                break
            }
        }
    }

    private func reply(_ cmd: UInt16, _ payload: Data) {
        out.yield(NothingFrameCodec.encode(.init(command: cmd, payload: payload)))
    }

    func pushBattery(left: UInt8) {
        out.yield(NothingFrameCodec.encode(.init(command: NothingProtocol.Cmd.notifyBattery, payload: Data([0x01, 0x02, left]))))
    }

    func close() async { out.finish() }
}

struct NothingStage2Tests {
    private let identity = DeviceIdentity(displayName: "Nothing Ear", brand: .nothing, formFactor: .earbuds)

    @Test func safetyGuardBlocksFactoryResetCalibrationOTAAndDebugOpcodes() {
        #expect(NothingSafetyGuard.isBlocked(0xF03D))
        #expect(NothingSafetyGuard.isBlocked(0xF012))
        #expect(NothingSafetyGuard.isBlocked(0xF013))
        #expect(NothingSafetyGuard.isBlocked(0xF044))
        #expect(NothingSafetyGuard.isBlocked(0xFC01))
        #expect(!NothingSafetyGuard.isBlocked(0xF00F))
        #expect(!NothingSafetyGuard.isBlocked(0xF003))
    }

    @Test func parametricEQUsesGainBeforeFreqAndRejectsNaN() throws {
        let band = PEQBand(filterType: .peaking, frequencyHz: 1000.0, gainDb: 3.5, qFactor: 1.5)
        let encoded = try NothingProtocol.encodeAdvancedEq(profileIndex: 0, totalGainDb: -6.0, bands: [band])
        #expect(encoded.count == 6 + 13)
        // Verify gain (3.5f = 0x40600000 LE: 00 00 60 40) precedes frequency (1000.0f = 0x447A0000 LE: 00 00 7A 44)
        #expect(Array(encoded[7..<11]) == [0x00, 0x00, 0x60, 0x40])
        #expect(Array(encoded[11..<15]) == [0x00, 0x00, 0x7A, 0x44])

        let parsed = try #require(NothingProtocol.parseAdvancedEq(encoded))
        #expect(parsed.bands.count == 1)
        #expect(parsed.bands[0].frequencyHz == 1000.0)
        #expect(parsed.bands[0].gainDb == 3.5)

        #expect(throws: DriverError.self) {
            _ = try NothingProtocol.encodeAdvancedEq(totalGainDb: 0, bands: [
                PEQBand(filterType: .peaking, frequencyHz: .nan, gainDb: 0, qFactor: 1.0)
            ])
        }
    }

    @Test func gestureTupleRoundTripMatchesB157GoldenVector() {
        // From `docs/re/nothing.md`: L double=next(09), R double=next(09), L hold=ANC(0A)
        let raw = Data([0x03, 0x02, 0x01, 0x02, 0x09, 0x03, 0x01, 0x02, 0x09, 0x02, 0x01, 0x07, 0x0A])
        let tuples = NothingProtocol.parseGestureTuples(raw)
        #expect(tuples?.count == 3)
        let bindings = tuples?.compactMap(NothingProtocol.toButtonBinding)
        #expect(bindings == [
            ButtonBinding(side: .left, input: .pinchStem, gesture: .doubleTap, action: .nextTrack),
            ButtonBinding(side: .right, input: .pinchStem, gesture: .doubleTap, action: .nextTrack),
            ButtonBinding(side: .left, input: .pinchStem, gesture: .hold, action: .noiseControlCycle),
        ])
    }

    @Test func fullStage2DriverProbesAndVerifiesAllControlsWithReadBack() async throws {
        let fake = FullFakeNothingHeadset()
        let driver = NothingNTLinkDriver(timeout: .seconds(2), probeTimeout: .milliseconds(250)) { _ in fake }
        try await driver.connect(to: identity)

        let caps = try await driver.readCapabilities()
        #expect(Set(caps.userVisibleFeatures).isSuperset(of: [
            .battery, .noiseControl, .lowLatencyMode, .equalizerPresets, .customEqualizer,
            .parametricEqualizer, .gestureConfiguration, .wearDetection, .multipoint,
            .bassBoost, .spatialAudio, .codecPriority, .firmwareInformation,
        ]))
        #expect(caps.supportsMultipointList)

        // EQ preset, parametric EQ, gesture remap, wear, multipoint host connect, ultra bass, spatial, codec, find
        try await driver.perform(.setEqualizerPreset("more_bass"))
        try await driver.perform(.setParametricEqualizer([
            PEQBand(filterType: .peaking, frequencyHz: 80, gainDb: 4.0, qFactor: 1.2),
            PEQBand(filterType: .highShelf, frequencyHz: 8000, gainDb: 1.5, qFactor: 0.9),
        ]))
        try await driver.perform(.setButtonBinding(ButtonBinding(
            side: .left, input: .pinchStem, gesture: .hold, action: .voiceAssistant
        )))
        try await driver.perform(.setWearDetection(false))
        try await driver.perform(.multipointAction(.connect, deviceID: "11:22:33:44:55:66"))
        try await driver.perform(.setBassBoostLevel(5))
        try await driver.perform(.setSpatialAudio(.headTracking))
        try await driver.perform(.setCodecPriority(prioritizeQuality: false))
        try await driver.perform(.findEarbuds(side: .right))

        let snap = try await driver.readSnapshot()
        #expect(snap.firmwareVersion == "1.0.1.74")
        #expect(snap.equalizer?.parametricBands?.first?.frequencyHz == 80)
        #expect(snap.buttonBindings?.contains(ButtonBinding(side: .left, input: .pinchStem, gesture: .hold, action: .voiceAssistant)) == true)
        #expect(snap.autoPause == false)
        #expect(snap.multipoint?.devices.first(where: { $0.id == "11:22:33:44:55:66" })?.connected == true)
        #expect(snap.bassBoostLevel == 5)
        #expect(snap.spatialAudio == .headTracking)
        #expect(snap.codecInfo?.prioritizeQuality == false)
        #expect(await fake.receivedFindCommands == [Data([0x03, 0x01])])

        // Unverified forget-host command must refuse rather than guess 0x02.
        await #expect(throws: DriverError.self) {
            try await driver.perform(.multipointAction(.forget, deviceID: "11:22:33:44:55:66"))
        }
    }
}
