import Foundation
import Testing
@testable import AnyPodsCore

/// Fake JBL Tour One M3 / Live Beam 4 speaking Harman Protocol 4 (`0xDD00` TLV).
private actor FakeJBLP4Headset: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation

    var anc: UInt8 = 0x85 // ANC on level 5
    var aa: UInt8 = 0x00
    var tt: UInt8 = 0x00
    var adaptive: UInt8 = 0x00
    var eqInfoBytes: [UInt8]
    var gestures: [UInt16: UInt8] = [
        0x0F04: 0x08, // L tap -> Play/Pause
        0x0F05: 0x05, // L 2x -> Next
        0x0F07: 0x09, // R tap -> ANC/AA/Off
        0x0F0C: 0xA1, // R hold -> Voice Assistant
    ]
    var hosts: [(mac: [UInt8], name: String, flags: UInt8)] = [
        ([0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33], "MacBook Pro", 0xC0),
        ([0x11, 0x22, 0x33, 0x44, 0x55, 0x66], "Pixel 9", 0x00),
    ]
    /// Frames received from the driver (for verifying no frames sent on blocked writes).
    private(set) var sentFrames: [Data] = []
    var autoPause: UInt8 = 0x80
    var autoOff: [UInt8] = [0x1E, 0x80] // enabled, 30 min
    var smartTalk: UInt8 = 0x00
    var sidetone: UInt8 = 0x82
    var maxVol: UInt8 = 0x00
    var spatial: UInt8 = 0x00
    var ldac: UInt8 = 0x80
    var lastMultipointOp: [UInt8]?

    init() {
        (incoming, out) = AsyncStream<Data>.makeStream()
        let defaultEQ = JBLHarmanCodec.P4EQInfo(
            category: JBLHarmanCodec.customEQAppCategory,
            active: true,
            calibration: 0,
            sampleRate: 48000,
            leftTotalGain: 0,
            rightTotalGain: 0,
            bands: [
                PEQBand(filterType: .peaking, frequencyHz: 64, gainDb: 1.5, qFactor: 1.0),
                PEQBand(filterType: .peaking, frequencyHz: 1000, gainDb: 0.0, qFactor: 1.0),
            ],
            name: "Custom"
        )
        eqInfoBytes = (try? JBLHarmanCodec.encodeP4EQInfo(defaultEQ)) ?? []
    }

    func send(_ data: Data) async throws {
        sentFrames.append(data)
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return }
        let cmdID = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
        let payload = Array(bytes[8...])

        if cmdID == JBLHarmanCodec.HeaderCmd.getDeviceInfo {
            var replyTLVs: [JBLHarmanCodec.TLV] = []
            var unsupported: [UInt8] = []
            var idx = 0
            while idx + 1 < payload.count {
                let fid = UInt16(payload[idx]) | (UInt16(payload[idx + 1]) << 8)
                idx += 2
                if let val = readFeature(fid) {
                    replyTLVs.append(.init(featureID: fid, value: val))
                } else {
                    unsupported.append(UInt8(fid & 0xFF))
                    unsupported.append(UInt8(fid >> 8))
                }
            }
            if !unsupported.isEmpty {
                replyTLVs.append(.init(featureID: JBLHarmanCodec.Feature.unsupportedFeatureIDList, value: unsupported))
            }
            sendP4Reply(commandID: cmdID, status: 0x0000, tlvs: replyTLVs)
        } else if cmdID == JBLHarmanCodec.HeaderCmd.setDeviceInfo {
            for tlv in JBLHarmanCodec.parseTLVs(payload) {
                writeFeature(tlv.featureID, tlv.value)
            }
            sendP4Reply(commandID: cmdID, status: 0x0000, tlvs: [])
        }
    }

    private func readFeature(_ fid: UInt16) -> [UInt8]? {
        switch fid {
        case JBLHarmanCodec.Feature.deviceName: return Array("JBL Tour One M3".utf8)
        case JBLHarmanCodec.Feature.firmwareVersion: return [0x01, 0x02, 0x03]
        case JBLHarmanCodec.Feature.leftBattery: return [85]
        case JBLHarmanCodec.Feature.rightBattery: return [0xD8 /* 0x80|88 */]
        case JBLHarmanCodec.Feature.caseBattery: return [60]
        case JBLHarmanCodec.Feature.anc: return [anc]
        case JBLHarmanCodec.Feature.ambientAware: return [aa]
        case JBLHarmanCodec.Feature.talkThru: return [tt]
        case JBLHarmanCodec.Feature.adaptiveAnc: return [adaptive]
        case JBLHarmanCodec.Feature.eqInfo: return eqInfoBytes
        case JBLHarmanCodec.Feature.inEarStatus: return [0xC0] // L+R worn
        case JBLHarmanCodec.Feature.autoPlayPause: return [autoPause]
        case JBLHarmanCodec.Feature.autoPowerOff: return autoOff
        case JBLHarmanCodec.Feature.smartTalk: return [smartTalk]
        case JBLHarmanCodec.Feature.sidetone: return [sidetone]
        case JBLHarmanCodec.Feature.maxVolumeLimit: return [maxVol]
        case JBLHarmanCodec.Feature.spatialSoundMode: return [spatial]
        case JBLHarmanCodec.Feature.hiResLDAC: return [ldac]
        case JBLHarmanCodec.Feature.pairedBTDevices:
            var out: [UInt8] = []
            for h in hosts {
                var nameBuf = [UInt8](repeating: 0, count: 32)
                for (i, b) in h.name.utf8.prefix(32).enumerated() { nameBuf[i] = b }
                out.append(contentsOf: h.mac + nameBuf + [h.flags])
            }
            return out
        default:
            return gestures[fid].map { [$0] }
        }
    }

    private func writeFeature(_ fid: UInt16, _ value: [UInt8]) {
        switch fid {
        case JBLHarmanCodec.Feature.anc:
            anc = value[0]
            if (anc & 0x80) != 0 { aa = 0; tt = 0; adaptive = 0 }
        case JBLHarmanCodec.Feature.ambientAware:
            aa = value[0]
            if (aa & 0x80) != 0 { anc = 0; tt = 0; adaptive = 0 }
        case JBLHarmanCodec.Feature.talkThru:
            tt = value[0]
            if (tt & 0x80) != 0 { anc = 0; aa = 0; adaptive = 0 }
        case JBLHarmanCodec.Feature.adaptiveAnc:
            adaptive = value[0]
            if (adaptive & 0x80) != 0 { anc = 0x85; aa = 0; tt = 0 }
        case JBLHarmanCodec.Feature.eqInfo:
            eqInfoBytes = value
        case JBLHarmanCodec.Feature.autoPlayPause:
            autoPause = value[0]
        case JBLHarmanCodec.Feature.autoPowerOff:
            autoOff = value
        case JBLHarmanCodec.Feature.smartTalk:
            smartTalk = value[0]
        case JBLHarmanCodec.Feature.sidetone:
            sidetone = value[0]
        case JBLHarmanCodec.Feature.maxVolumeLimit:
            maxVol = value[0]
        case JBLHarmanCodec.Feature.spatialSoundMode:
            spatial = value[0]
        case JBLHarmanCodec.Feature.hiResLDAC:
            ldac = value[0]
        case JBLHarmanCodec.Feature.operatePairedBTDevice:
            lastMultipointOp = value
            if value.count == 7 {
                let mac = Array(value[0..<6])
                switch value[6] {
                case 0x00: for i in hosts.indices where hosts[i].mac == mac { hosts[i].flags &= ~0x80 }
                case 0x01: for i in hosts.indices where hosts[i].mac == mac { hosts[i].flags |= 0x80 }
                case 0x02: hosts.removeAll { $0.mac == mac }
                default: break
                }
            }
        default:
            if gestures[fid] != nil, let b = value.first { gestures[fid] = b }
        }
    }

    private func sendP4Reply(commandID: UInt16, status: UInt16, tlvs: [JBLHarmanCodec.TLV]) {
        var payload: [UInt8] = [UInt8(status & 0xFF), UInt8(status >> 8)]
        for tlv in tlvs {
            payload.append(UInt8(tlv.featureID & 0xFF))
            payload.append(UInt8(tlv.featureID >> 8))
            payload.append(UInt8(tlv.value.count & 0xFF))
            payload.append(UInt8(tlv.value.count >> 8))
            payload.append(contentsOf: tlv.value)
        }
        for frame in JBLHarmanCodec.chunkP4(commandID: commandID, payload: payload) {
            out.yield(frame)
        }
    }

    func close() async { out.finish() }
}

struct JBLHarmanTests {
    private let identity = DeviceIdentity(displayName: "JBL Tour One M3", brand: .jbl, formFactor: .overEar)

    @Test func safetyGuardBlocksFactoryResetShutdownAndOTAOnP4AndP3() {
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x00FF))
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0101))
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x000F]))
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x0011]))
        #expect(JBLSafetyGuard.isBlockedP3(commandID: 0x95))
        #expect(JBLSafetyGuard.isBlockedP3(commandID: 0x97))
        #expect(!JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x0E02]))
        // Newly blocked features (jbl-control refuses them; unverified on our side)
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x0007])) // HostNameCRC
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x0033])) // HostBleAddress
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x003E])) // AuthenticateDevice
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x004A])) // AdvancedAuthenticateDevice
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x004B])) // AuthenticateDevice
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x0032])) // TextMessageNotificationRemoveAll
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x0BA4])) // OperatePairedBTDevice
        #expect(JBLSafetyGuard.isBlockedP4(commandID: 0x0002, featureIDs: [0x1E84])) // SafeListeningPinCode
    }

    @Test func p4AndP3ParametricEQHaveOppositeFreqGainOrderAndCustomCategoryMapping() throws {
        let band = PEQBand(filterType: .peaking, frequencyHz: 1000.0, gainDb: 3.5, qFactor: 1.4)

        // Protocol 4: [type, freq, gain, Q:f32LE] and app 0xE6 -> wire 0xC1
        let p4Bytes = try JBLHarmanCodec.encodeP4EQInfo(.init(
            category: 0xE6, active: true, calibration: 0, sampleRate: 48000,
            leftTotalGain: 0, rightTotalGain: 0, bands: [band], name: "Test"
        ))
        #expect(p4Bytes[0] == 0xC1)
        // freq 1000.0f (00 00 7A 44) precedes gain 3.5f (00 00 60 40)
        #expect(Array(p4Bytes[20..<24]) == [0x00, 0x00, 0x7A, 0x44])
        #expect(Array(p4Bytes[24..<28]) == [0x00, 0x00, 0x60, 0x40])
        let parsed = try #require(JBLHarmanCodec.parseP4EQInfo(p4Bytes))
        #expect(parsed.category == 0xE6)

        // Protocol 3: [type, gain, freq, Q:u8 (Q*10 when subSetCmd10=0x03)]
        let p3Bytes = try JBLHarmanCodec.encodeP3EQPayload(category: 0x04, bands: [band], scaleQBy10: true)
        #expect(p3Bytes[0] == 0x03)
        #expect(Array(p3Bytes[17..<21]) == [0x00, 0x00, 0x60, 0x40]) // gain FIRST!
        #expect(Array(p3Bytes[21..<25]) == [0x00, 0x00, 0x7A, 0x44]) // freq SECOND!
        #expect(p3Bytes[25] == 14) // 1.4 * 10 = 14
    }

    @Test func multiPacketReassemblerJoinsSplitP4Messages() {
        let fullPayload = [UInt8](repeating: 0x42, count: 600)
        let chunks = JBLHarmanCodec.chunkP4(commandID: 0x0001, payload: [0x00, 0x00, 0x06, 0x00, 0x58, 0x02] + fullPayload, maxChunkPayload: 300)
        #expect(chunks.count == 3)
        var r = JBLP4Reassembler()
        #expect(r.feed(chunks[0]).isEmpty)
        #expect(r.feed(chunks[1]).isEmpty)
        let msgs = r.feed(chunks[2])
        #expect(msgs.count == 1)
        #expect(msgs[0].tlvs.first?.featureID == 0x0006)
        #expect(msgs[0].tlvs.first?.value.count == 600)
    }

    @Test func driverDiscoversP4FeaturesAndVerifiesEQAndMultipointWithReadBack() async throws {
        let fake = FakeJBLP4Headset()
        let driver = JBLHarmanDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        let caps = try await driver.readCapabilities()
        #expect(Set(caps.userVisibleFeatures).isSuperset(of: [
            .battery, .perEarbudBattery, .caseBattery, .noiseControl, .transparency,
            .parametricEqualizer, .wearDetection, .autoPause,
            .automaticPowerOff, .speakToChat, .sidetone, .multipoint, .firmwareInformation,
        ]))
        // Removed writes: no gestureConfiguration, safeListening, spatialAudio, codecPriority, findEarbuds
        #expect(!caps.userVisibleFeatures.contains(.gestureConfiguration))
        #expect(!caps.userVisibleFeatures.contains(.safeListening))
        #expect(!caps.userVisibleFeatures.contains(.spatialAudio))
        #expect(!caps.userVisibleFeatures.contains(.codecPriority))
        #expect(!caps.userVisibleFeatures.contains(.findEarbuds))

        try await driver.perform(.setNoiseMode(.transparency))
        try await driver.perform(.setParametricEqualizer([
            PEQBand(filterType: .lowShelf, frequencyHz: 80, gainDb: 3.0, qFactor: 0.9),
            PEQBand(filterType: .highShelf, frequencyHz: 10000, gainDb: 2.0, qFactor: 1.0),
        ]))
        try await driver.perform(.setSpeakToChat(true))
        try await driver.perform(.setAutomaticPowerOff(minutes: 60))

        let snap = try await driver.readSnapshot()
        #expect(snap.firmwareVersion == "01.02.03")
        #expect(snap.noiseMode == .transparency)
        #expect(snap.equalizer?.parametricBands?.first?.frequencyHz == 80)
        #expect(snap.speakToChat == true)
        #expect(snap.autoPowerOffMinutes == 60)
        #expect(snap.multipoint?.devices.count == 2) // paired-device list still read
    }

    @Test func removedWritesThrowUnsupportedCommandAndSendNoFrame() async throws {
        let fake = FakeJBLP4Headset()
        let driver = JBLHarmanDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)
        let before = await fake.sentFrames.count

        // Each removed write must throw unsupportedCommand and send no frame.
        let blockedCommands: [HeadphoneCommand] = [
            .setButtonBinding(ButtonBinding(side: .left, input: .touchSurface, gesture: .singleTap, action: .volumeUp)),
            .resetButtonBinding(side: .left, input: .touchSurface, gesture: .singleTap),
            .multipointAction(.connect, deviceID: "11:22:33:44:55:66"),
            .findEarbuds(side: .both),
            .setSafeListeningLimit(enabled: true, limitDb: 85),
            .setCodecPriority(prioritizeQuality: true),
            .setSpatialAudio(.headTracking),
        ]
        for cmd in blockedCommands {
            await #expect(throws: DriverError.self) {
                try await driver.perform(cmd)
            }
        }
        #expect(await fake.sentFrames.count == before) // no frames sent for blocked writes
    }

    @Test func eqGainClampedToPlusMinusSix() throws {
        // jbl.json gain range is ±6 dB (verified by jbl-control on Wave Buds 2 fw 2.7.0).
        // +9 dB must be clamped to +6 dB when encoded.
        let band = PEQBand(filterType: .peaking, frequencyHz: 1000.0, gainDb: 9.0, qFactor: 1.0)
        let info = JBLHarmanCodec.P4EQInfo(
            category: JBLHarmanCodec.customEQAppCategory,
            active: true,
            calibration: 0,
            sampleRate: 48000,
            leftTotalGain: 0,
            rightTotalGain: 0,
            bands: [band],
            name: "Test"
        )
        let encoded = try JBLHarmanCodec.encodeP4EQInfo(info)
        let parsed = try #require(JBLHarmanCodec.parseP4EQInfo(encoded))
        #expect(parsed.bands[0].gainDb == 6.0) // +9 clamped to +6

        // -9 dB clamped to -6 dB
        let bandNeg = PEQBand(filterType: .peaking, frequencyHz: 1000.0, gainDb: -9.0, qFactor: 1.0)
        let infoNeg = JBLHarmanCodec.P4EQInfo(
            category: JBLHarmanCodec.customEQAppCategory,
            active: true,
            calibration: 0,
            sampleRate: 48000,
            leftTotalGain: 0,
            rightTotalGain: 0,
            bands: [bandNeg],
            name: "Test"
        )
        let encodedNeg = try JBLHarmanCodec.encodeP4EQInfo(infoNeg)
        let parsedNeg = try #require(JBLHarmanCodec.parseP4EQInfo(encodedNeg))
        #expect(parsedNeg.bands[0].gainDb == -6.0) // -9 clamped to -6
    }

    @Test func protocol3ModelDoesNotUseP4Path() async throws {
        // JBL Tour Pro 2 and Tour One M2 are marked Protocol 3 in jbl.json.
        // They should not get Protocol 4 controls.
        // Verify the lookup works first:
        let proto = ModelProfileLoader.protocolForJBLModel(named: "JBL Tour Pro 2")
        #expect(proto == "3")
        let protoM2 = ModelProfileLoader.protocolForJBLModel(named: "JBL Tour One M2")
        #expect(protoM2 == "3")

        let identityP3 = DeviceIdentity(displayName: "JBL Tour Pro 2", model: "JBL Tour Pro 2", brand: .jbl, formFactor: .earbuds)
        let driver = JBLHarmanDriver(timeout: .seconds(2)) { _ in FakeJBLP4Headset() }
        try await driver.connect(to: identityP3)
        let caps = try await driver.readCapabilities()
        #expect(caps.userVisibleFeatures.isEmpty) // no P4 features for P3 models
        #expect(caps.noiseModes.isEmpty)
        #expect(caps.equalizerBandCount == nil)
    }
}
