import Foundation
import Testing
@testable import AnyPodsCore

/// Fake Bose QC Ultra Headphones / Earbuds speaking BMAP.
private actor FakeBoseHeadset: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = BoseBMAPReassembler()

    var cncLevel: UInt8 = 0 // 0 = max ANC (inverted!)
    var cncEnabled: UInt8 = 1
    var eqSteps: [Int8] = [0, 0, 0] // Bass, Mid, Treble (-10..+10)
    var actionMode: UInt8 = 0x11 // ModesCarousel
    var captouchDisabled: UInt8 = 0
    var spatialMode: UInt8 = 0
    var autoPause: UInt8 = 1
    var sidetone: UInt8 = 2
    var requireAuthOnRename: Bool

    init(requireAuthOnRename: Bool = false) {
        self.requireAuthOnRename = requireAuthOnRename
        (incoming, out) = AsyncStream<Data>.makeStream()
    }

    func send(_ data: Data) async throws {
        for pkt in reassembler.feed(data) {
            switch (pkt.fblock, pkt.function, pkt.op) {
            case (0x00, 0x02, 0x01): // AllFblocks: 0, 1, 2, 4, 5, 7
                sendReply(0x00, 0x02, .status, [0b1011_0111])
            case (0x00, 0x04, 0x01):
                let fb = pkt.payload.first ?? 0
                switch fb {
                case 0x01: // Settings: name(2), cnc(5), eq(7), actionBtn(9), mp(10), sidetone(11), autoPause(24), captouch(34)
                    sendReply(0x00, 0x04, .status, [0b1010_0100, 0b0000_1110, 0x00, 0b0000_0001, 0b0000_0100])
                case 0x02: // Status: battery(2), charger(5), inEar(9)
                    sendReply(0x00, 0x04, .status, [0b0010_0100, 0b0000_0010])
                case 0x04: // DeviceMgmt: list(4)
                    sendReply(0x00, 0x04, .status, [0b0001_0000])
                case 0x05: // AudioMgmt: spatial(15)
                    sendReply(0x00, 0x04, .status, [0x00, 0b1000_0000])
                case 0x07: // Control: chirp(2)
                    sendReply(0x00, 0x04, .status, [0b0000_0100])
                default:
                    sendReply(0x00, 0x04, .status, [0x00])
                }
            case (0x00, 0x05, 0x01):
                sendReply(0x00, 0x05, .status, Array("2.0.5".utf8))
            case (0x02, 0x05, 0x01):
                sendReply(0x02, 0x05, .status, [0x00])
            case (0x02, 0x02, 0x01):
                // Earbuds by component ID: Right=80 (comp 1), Left=75 (comp 2), Case=90 (comp 3)
                sendReply(0x02, 0x02, .status, [
                    80, 0xFF, 0xFF, 0x01,
                    75, 0xFF, 0xFF, 0x02,
                    90, 0xFF, 0xFF, 0x03,
                ])
            case (0x02, 0x09, 0x01):
                sendReply(0x02, 0x09, .status, [0x03]) // both worn
            case (0x01, 0x05, 0x01):
                sendReply(0x01, 0x05, .status, [10, cncLevel, cncEnabled])
            case (0x01, 0x05, 0x02):
                cncLevel = pkt.payload[0]; cncEnabled = pkt.payload[1]
                sendReply(0x01, 0x05, .status, [10, cncLevel, cncEnabled])
            case (0x01, 0x07, 0x01):
                sendReply(0x01, 0x07, .status, eqPayload())
            case (0x01, 0x07, 0x02):
                let step = Int8(bitPattern: pkt.payload[0])
                let id = Int(pkt.payload[1])
                if id < eqSteps.count { eqSteps[id] = step }
                sendReply(0x01, 0x07, .status, eqPayload())
            case (0x01, 0x09, 0x01):
                // buttonId=0x03 (RightShortcut), eventType=0x04, allowed bits: 0x01(VPA), 0x04(PlayPause), 0x11(ModesCarousel)
                sendReply(0x01, 0x09, .status, [0x03, 0x04, actionMode, 0x12, 0x00, 0x02, 0x00])
            case (0x01, 0x09, 0x02):
                actionMode = pkt.payload[2]
                sendReply(0x01, 0x09, .status, [0x03, 0x04, actionMode, 0x12, 0x00, 0x02, 0x00])
            case (0x01, 0x22, 0x01):
                sendReply(0x01, 0x22, .status, [captouchDisabled])
            case (0x01, 0x22, 0x02):
                captouchDisabled = pkt.payload[0]
                sendReply(0x01, 0x22, .status, [captouchDisabled])
            case (0x01, 0x18, 0x01):
                sendReply(0x01, 0x18, .status, [autoPause])
            case (0x01, 0x18, 0x02):
                autoPause = pkt.payload[0]
                sendReply(0x01, 0x18, .status, [autoPause])
            case (0x01, 0x0B, 0x01):
                sendReply(0x01, 0x0B, .status, [0x01, sidetone])
            case (0x01, 0x0B, 0x02):
                sidetone = pkt.payload[1]
                sendReply(0x01, 0x0B, .status, [0x01, sidetone])
            case (0x05, 0x0F, 0x01):
                sendReply(0x05, 0x0F, .status, [spatialMode])
            case (0x05, 0x0F, 0x02):
                spatialMode = pkt.payload[0]
                sendReply(0x05, 0x0F, .status, [spatialMode])
            case (0x01, 0x0A, 0x01):
                sendReply(0x01, 0x0A, .status, [0x03])
            case (0x04, 0x04, 0x01):
                sendReply(0x04, 0x04, .status, [0x01, 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33])
            case (0x01, 0x02, 0x01):
                sendReply(0x01, 0x02, .status, Array("QC Ultra".utf8))
            case (0x01, 0x02, 0x02):
                if requireAuthOnRename {
                    sendReply(0x01, 0x02, .error, [0x14]) // InsecureTransport / ECDH auth required
                } else {
                    sendReply(0x01, 0x02, .status, pkt.payload)
                }
            default:
                sendReply(pkt.fblock, pkt.function, .error, [0x04])
            }
        }
    }

    private func eqPayload() -> [UInt8] {
        eqSteps.enumerated().flatMap { idx, step -> [UInt8] in
            [UInt8(bitPattern: Int8(-10)), UInt8(bitPattern: Int8(10)), UInt8(bitPattern: step), UInt8(idx)]
        }
    }

    private func sendReply(_ fb: UInt8, _ fn: UInt8, _ op: BoseBMAPCodec.Op, _ payload: [UInt8]) {
        out.yield(BoseBMAPCodec.encode(.init(fblock: fb, function: fn, op: op, payload: payload)))
    }

    func close() async { out.finish() }
}

struct BoseBMAPTests {
    private let identity = DeviceIdentity(displayName: "Bose QC Ultra Earbuds", brand: .bose, formFactor: .earbuds)

    @Test func safetyGuardBlocksFactoryResetShipModeClearListAndOTA() {
        #expect(BoseSafetyGuard.isBlocked(fblock: 0x07, function: 0x05))
        #expect(BoseSafetyGuard.isBlocked(fblock: 0x07, function: 0x06))
        #expect(BoseSafetyGuard.isBlocked(fblock: 0x04, function: 0x07))
        #expect(BoseSafetyGuard.isBlocked(fblock: 0x03, function: 0x01))
        #expect(!BoseSafetyGuard.isBlocked(fblock: 0x01, function: 0x07))
        #expect(!BoseSafetyGuard.isBlocked(fblock: 0x1F, function: 0x06))
    }

    @Test func audioModeSetGetEncodes32ByteNulPaddedName() {
        let cfg = BoseBMAPCodec.AudioModeConfig(
            index: 2, promptByte1: 0x01, promptByte2: 0x02, name: "Commute",
            cncLevel: 3, autoCnc: 1, spatialAudio: 1, windBlock: 1, ancEnabled: 1
        )
        let bytes = BoseBMAPCodec.encodeAudioModeSetGet(cfg)
        #expect(bytes.count == 3 + 32 + 5)
        #expect(bytes[0] == 2)
        #expect(Array(bytes[3..<10]) == Array("Commute".utf8))
        #expect(bytes[10] == 0)
        #expect(bytes[35] == 3)
        #expect(bytes[36] == 1)
        #expect(bytes[37] == 1)
        #expect(bytes[38] == 1)
        #expect(bytes[39] == 1)
    }

    @Test func driverDiscoversCapabilitiesControlsCNCAndHandlesAuthError() async throws {
        let fake = FakeBoseHeadset(requireAuthOnRename: true)
        let driver = BoseBMAPDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        let caps = try await driver.readCapabilities()
        #expect(Set(caps.userVisibleFeatures).isSuperset(of: [
            .battery, .perEarbudBattery, .caseBattery, .wearDetection, .noiseControl,
            .customEqualizer, .gestureConfiguration, .touchLock, .autoPause, .sidetone, .spatialAudio, .multipoint,
        ]))

        // Earbud battery must map by component ID (Right=80, Left=75, Case=90).
        let snap0 = try await driver.readSnapshot()
        #expect(snap0.battery?.right == 80)
        #expect(snap0.battery?.left == 75)
        #expect(snap0.battery?.caseLevel == 90)
        #expect(snap0.wearStatus == .worn)
        #expect(snap0.noiseMode == .noiseCancellation) // CNC 0 = max ANC (inverted)

        // SETGET controls work unauthenticated
        try await driver.perform(.setNoiseMode(.transparency))
        #expect(await fake.cncLevel == 10)
        try await driver.perform(.setEqualizerBands([4, -2, 6]))
        try await driver.perform(.setButtonBinding(ButtonBinding(
            side: .right, input: .touchSurface, gesture: .hold, action: .voiceAssistant
        )))
        try await driver.perform(.setTouchLock(true))
        try await driver.perform(.setSpatialAudio(.headTracking))
        try await driver.perform(.setSidetoneLevel(1))

        let snap = try await driver.readSnapshot()
        #expect(snap.noiseMode == .transparency)
        #expect(snap.equalizer?.bands == [4, -2, 6])
        #expect(snap.buttonBindings?.first?.action == .voiceAssistant)
        #expect(snap.touchLocked == true)
        #expect(snap.spatialAudio == .headTracking)
        #expect(snap.sidetoneLevel == 1)

        // Auth-gated rename surfaces clear deviceRejected message rather than crashing
        await #expect(throws: DriverError.self) {
            try await driver.perform(.setDeviceName("New Name"))
        }
    }
}
