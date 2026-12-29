import Testing
import Foundation
@testable import AnyPodsCore

/// Realistic fake modeling the exact 2026-12-18 Sony WH-ULT900N hardware capture plus Table 2 & Buttons fixtures:
/// - `[T1] 06 00` advertises `0x53` (`PRESET_EQ_AND_ULT_MODE`) and **NO `0x58`** (`ULT_SOUND_EFFECT_ASSIGN`)
/// - `56 40` / `56 0C` receive NO reply
/// - `50 03` & `5A 03` return exact captured ULT900N capability & Clear-Bass-first band labels
/// - Writes apply late (`writeLag` stale reads) to test polled read-back confirmation
/// - Records every sent `(frameType, payload)` pair to verify Table 1 (`0x0C`) vs Table 2 (`0x0E`) separation.
actor FakeULT900NHeadset: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = SonyFrameReassembler()
    private var deviceSeq: UInt8 = 0

    let t1Functions: [UInt8]
    let t2Functions: [UInt8]
    let eqBandCount: Int
    let eqLevelSteps: Int
    let eqPresets: [(UInt8, String)]
    let writeLag: Int
    let ignoresSets: Bool
    let buttonCapPayload: [UInt8]?

    private(set) var sentFrames: [(type: UInt8, payload: [UInt8])] = []
    private(set) var eqPreset: UInt8 = 0x00
    private(set) var ultMode: UInt8 = 0x01
    private(set) var eqRawBands: [UInt8]
    private var pendingEq: (preset: UInt8, ult: UInt8, bands: [UInt8]?)?
    private var staleEqReads = 0

    private(set) var buttonPresets: [UInt8]
    private(set) var buttonCustomOverrides: [SonyButtons.CustomGestureOverride]
    private(set) var multipointEnabled: UInt8 = 0x00 // SonyBool ON
    private(set) var multipointDevices: [(mac: String, connOrder: UInt8, cod: [UInt8], name: String)]
    private(set) var playbackIdx: UInt8 = 0
    private(set) var wearStatusByte: UInt8 = 0x00 // worn
    private(set) var speakToChatByte: UInt8 = 0x01 // OFF
    private let modelName: String
    private(set) var autoPowerOffByte: UInt8 = 0x01 // 30m
    private(set) var autoPowerOffLastByte: UInt8 = 0x01
    private(set) var codecPriorityByte: UInt8 = 0x00 // LDAC / quality
    private(set) var upscalingByte: UInt8 = 0x00 // DSEE OFF
    private(set) var maxVolEnabledByte: UInt8 = 0x01 // OFF
    private(set) var maxVolLevelByte: UInt8 = 0x02

    init(
        t1Functions: [UInt8] = [0x20, 0x53, 0x61, 0x24, 0xD1, 0xE1, 0xE2, 0xF2, 0xF3, 0xF4],
        t2Functions: [UInt8] = [0x32, 0x52, 0x55, 0xF0],
        eqBandCount: Int = 6,
        eqLevelSteps: Int = 21,
        eqPresets: [(UInt8, String)] = [(0x00, ""), (0x10, ""), (0x16, ""), (0xA0, ""), (0xA1, "")],
        writeLag: Int = 0,
        ignoresSets: Bool = false,
        buttonCapPayload: [UInt8]? = SonyStage1Tests.sampleF103Fixture,
        modelName: String = "WH-ULT900N"
    ) {
        self.modelName = modelName
        self.t1Functions = t1Functions
        self.t2Functions = t2Functions
        self.eqBandCount = eqBandCount
        self.eqLevelSteps = eqLevelSteps
        self.eqPresets = eqPresets
        self.writeLag = writeLag
        self.ignoresSets = ignoresSets
        self.buttonCapPayload = buttonCapPayload
        let zeroWire = UInt8((eqLevelSteps - 1) / 2)
        self.eqRawBands = Array(repeating: zeroWire, count: eqBandCount)
        self.buttonPresets = [0x00, 0x20]
        self.buttonCustomOverrides = [
            SonyButtons.CustomGestureOverride(presetByte: 0x71, actions: [(0x00, 0x20), (0x10, 0x01)]),
            SonyButtons.CustomGestureOverride(presetByte: 0x20, actions: []),
        ]
        self.multipointDevices = [
            ("11:22:33:44:55:01", 1, [0x24, 0x04, 0x04], "MacBook Pro"),
            ("11:22:33:44:55:02", 2, [0x5A, 0x02, 0x0C], "Pixel 9 Pro"),
            ("11:22:33:44:55:03", 0, [0x00, 0x00, 0x00], "iPad Air"),
        ]
        (incoming, out) = AsyncStream<Data>.makeStream()
    }

    func send(_ data: Data) async throws {
        for frame in reassembler.feed(data) {
            if frame.type == SonyFrame.ack { continue }
            let payload = [UInt8](frame.payload)
            sentFrames.append((frame.type, payload))
            out.yield(SonyFrameCodec.encode(SonyFrame(type: SonyFrame.ack, sequence: 1 &- frame.sequence)))

            if frame.type == SonyTable1.frameType, let reply = respondT1(payload) {
                emit(type: SonyTable1.frameType, payload: reply)
            } else if frame.type == SonyTable2.frameType, let reply = respondT2(payload) {
                emit(type: SonyTable2.frameType, payload: reply)
            }
        }
    }

    func close() async { out.finish() }

    func pushWearingStatus(_ statusByte: UInt8) {
        wearStatusByte = statusByte
        emit(type: SonyTable2.frameType, payload: [0xF5, 0x00, statusByte])
    }

    func pushRaw(type: UInt8, payload: [UInt8]) { emit(type: type, payload: payload) }

    private func emit(type: UInt8, payload: [UInt8]) {
        out.yield(SonyFrameCodec.encode(SonyFrame(type: type, sequence: deviceSeq, payload: Data(payload))))
        deviceSeq ^= 1
    }

    private func respondT1(_ p: [UInt8]) -> [UInt8]? {
        guard let op = p.first else { return nil }
        let sub = p.count > 1 ? p[1] : 0
        switch (op, sub) {
        case (0x00, 0x00): return [0x01, 0x00, 0x03, 0x00, 0x20, 0x02, 0x00, 0x00] // WH-ULT900N capture
        case (0x02, 0x00): return [0x03, 0x00, 0x00]
        case (0x04, 0x01):
            let s = Array(modelName.utf8)
            return [0x05, 0x01, UInt8(s.count)] + s
        case (0x04, 0x02):
            let s = Array("1.2.3".utf8)
            return [0x05, 0x02, UInt8(s.count)] + s
        case (0x06, 0x00):
            return [0x07, 0x00, UInt8(t1Functions.count)] + t1Functions.flatMap { [$0, 0x00] }
        case (0x22, 0x00): return [0x23, 0x00, 78, 0x00]
        case (0x66, 0x17): return [0x67, 0x17, 0x01, 0x01, 0x00, 0x00, 0x00]
        case (0x50, 0x03):
            var out: [UInt8] = [0x51, 0x03, UInt8(eqBandCount), UInt8(eqLevelSteps), 0x03, UInt8(eqPresets.count)]
            for (id, name) in eqPresets {
                let bytes = Array(name.utf8)
                out += [id, UInt8(bytes.count)] + bytes
            }
            return out
        case (0x5A, 0x03):
            if eqBandCount == 6 {
                return [0x5B, 0x03, 0x06,
                        0x10, 0x00, 0x01,
                        0x01, 0x01, 0x90,
                        0x01, 0x03, 0xE8,
                        0x01, 0x09, 0xC4,
                        0x01, 0x18, 0x9C,
                        0x01, 0x3E, 0x80]
            }
            return [0x5B, 0x03, UInt8(eqBandCount)] + (0..<eqBandCount).flatMap { i -> [UInt8] in
                let hz = UInt16(250 * (i + 1))
                return [0x01, UInt8(hz >> 8), UInt8(hz & 0xFF)]
            }
        case (0x56, 0x03):
            if staleEqReads > 0 {
                staleEqReads -= 1
            } else if let pending = pendingEq {
                eqPreset = pending.preset
                ultMode = pending.ult
                if let b = pending.bands { eqRawBands = b }
                pendingEq = nil
            }
            return [0x57, 0x03, eqPreset, ultMode, UInt8(eqRawBands.count)] + eqRawBands
        case (0x58, 0x03):
            guard !ignoresSets, p.count >= 5 else { return nil }
            let cnt = Int(p[4])
            let bands: [UInt8]? = cnt > 0 ? Array(p[5..<min(p.count, 5 + cnt)]) : nil
            if writeLag > 0 {
                pendingEq = (p[2], p[3], bands)
                staleEqReads = writeLag
            } else {
                eqPreset = p[2]
                ultMode = p[3]
                if let bands { eqRawBands = bands }
            }
            return nil
        case (0x56, 0x40), (0x56, 0x0C):
            return nil // Real WH-ULT900N ignores ULT button cycle queries.
        case (0xF0, 0x03): return buttonCapPayload
        case (0xF6, 0x03): return [0xF7, 0x03, UInt8(buttonPresets.count)] + buttonPresets
        case (0xF8, 0x03):
            if !ignoresSets, p.count >= 3 {
                let cnt = Int(p[2])
                if p.count >= 3 + cnt { buttonPresets = Array(p[3..<(3 + cnt)]) }
            }
            return nil
        case (0xFA, 0x03):
            var out: [UInt8] = [0xFB, 0x03, UInt8(buttonCustomOverrides.count)]
            for entry in buttonCustomOverrides {
                out += [entry.presetByte, UInt8(entry.actions.count)] + entry.actions.flatMap { [$0.actionByte, $0.functionByte] }
            }
            return out
        case (0xFC, 0x03):
            if !ignoresSets, let parsed = SonyButtons.parseCustomActions([0xFB] + Array(p.dropFirst())) {
                buttonCustomOverrides = parsed
            }
            return nil
        case (0xF6, 0x02): return [0xF7, 0x02, speakToChatByte, 0x01]
        case (0xF8, 0x02):
            if !ignoresSets, p.count >= 3 { speakToChatByte = p[2] }
            return nil
        case (0x26, 0x04): return [0x27, 0x04, autoPowerOffByte, autoPowerOffLastByte]
        case (0x28, 0x04):
            if !ignoresSets, p.count >= 4 { autoPowerOffByte = p[2]; autoPowerOffLastByte = p[3] }
            return nil
        case (0xE6, 0x00): return [0xE7, 0x00, codecPriorityByte]
        case (0xE8, 0x00):
            if !ignoresSets, p.count >= 3 { codecPriorityByte = p[2] }
            return nil
        case (0xE6, 0x01): return [0xE7, 0x01, upscalingByte]
        case (0xE8, 0x01):
            if !ignoresSets, p.count >= 3 { upscalingByte = p[2] }
            return nil
        case (0xD0, 0xD1):
            return [0xD1, 0xD1] + Array("Connect to 2 devices simultaneously (Multipoint)".utf8)
        case (0xD6, 0xD1): return [0xD7, 0xD1, 0x00, multipointEnabled]
        case (0xD8, 0xD1):
            if !ignoresSets, p.count >= 4 { multipointEnabled = p[3] }
            return nil
        default:
            return nil
        }
    }

    private func respondT2(_ p: [UInt8]) -> [UInt8]? {
        guard let op = p.first else { return nil }
        let sub = p.count > 1 ? p[1] : 0
        switch (op, sub) {
        case (0x06, 0x00):
            return [0x07, 0x00, UInt8(t2Functions.count)] + t2Functions.flatMap { [$0, 0x00] }
        case (0x30, 0x02): return [0x31, 0x02, 0x08, 0x02, 0x01]
        case (0x36, 0x02):
            var out: [UInt8] = [0x37, 0x02, UInt8(multipointDevices.count)]
            for dev in multipointDevices {
                let nameBytes = Array(dev.name.utf8)
                out += Array(dev.mac.utf8) + [dev.connOrder] + dev.cod + [UInt8(nameBytes.count)] + nameBytes
            }
            out.append(playbackIdx)
            return out
        case (0x3C, 0x01): // Switch playback source
            if !ignoresSets, p.count >= 19 {
                let mac = String(decoding: p[2..<19], as: UTF8.self).uppercased()
                if let idx = multipointDevices.firstIndex(where: { $0.mac == mac }) {
                    multipointDevices[idx].connOrder = max(1, multipointDevices[idx].connOrder)
                    playbackIdx = UInt8(idx)
                }
            }
            return nil
        case (0x3C, 0x02): // Connect / Disconnect / Unpair
            if !ignoresSets, p.count >= 20 {
                let action = p[2]
                let mac = String(decoding: p[3..<20], as: UTF8.self).uppercased()
                if let idx = multipointDevices.firstIndex(where: { $0.mac == mac }) {
                    if action == 0x00 { multipointDevices[idx].connOrder = 0 }
                    else if action == 0x01 { multipointDevices[idx].connOrder = 2 }
                    else if action == 0x02 { multipointDevices.remove(at: idx) }
                }
            }
            return nil
        case (0xF2, 0x00): return [0xF3, 0x00, wearStatusByte]
        case (0x50, 0x52), (0x50, 0x02): return [0x51, sub, 0, 0, 0, 0, 0, 0, 0]
        case (0x52, 0x05): return [0x53, 0x05, maxVolEnabledByte]
        case (0x54, 0x05):
            if !ignoresSets, p.count >= 3 { maxVolEnabledByte = p[2] }
            return nil
        case (0x56, 0x05): return [0x57, 0x05, maxVolLevelByte]
        case (0x58, 0x05):
            if !ignoresSets, p.count >= 3 { maxVolLevelByte = p[2] }
            return nil
        case (0x5A, 0x02): return [0x5B, 0x02, 76, 0x00] // 76 dB live sound pressure
        default:
            return nil
        }
    }
}

struct SonyStage1Tests {
    private let identity = DeviceIdentity(displayName: "ULT WEAR", brand: .sony)

    /// Hand-built `F1 03` fixture:
    /// - Key 0: `0x00` (LEFT_SIDE), `0x00` (TOUCH_SENSOR), default `0x00` (Ambient Sound Control), 2 presets:
    ///   - Preset `0x00` (Ambient Sound Control): 1 fixed (`0x00` singleTap -> `0x01` NC_ASM_OFF), 0 custom
    ///   - Preset `0x71` (CUSTOM1): 0 fixed, 2 custom:
    ///     - `0x00` singleTap, default `0x20` (PLAY_PAUSE), allowed `[0x20, 0x21, 0x99 (unknown!)]`
    ///     - `0x10` hold, default `0x01` (NC_ASM_OFF), allowed `[0x00, 0x01, 0x30]`
    /// - Key 1: `0x01` (RIGHT_SIDE), `0x01` (BUTTON), default `0x20` (Playback Control), 2 presets:
    ///   - Preset `0x20`: 2 fixed (`0x00` -> `0x20` play/pause, `0x01` -> `0x21` next track), 0 custom
    ///   - Preset `0xFF` (NO_FUNCTION): 0 fixed, 0 custom
    static let sampleF103Fixture: [UInt8] = [
        0xF1, 0x03, 0x02,
        // Key 0
        0x00, 0x00, 0x00, 0x02,
            0x00, 0x01, 0x00, 0x00, 0x01,
            0x71, 0x00, 0x02,
                0x00, 0x20, 0x03, 0x20, 0x21, 0x99,
                0x10, 0x01, 0x03, 0x00, 0x01, 0x30,
        // Key 1
        0x01, 0x01, 0x20, 0x02,
            0x20, 0x02, 0x00, 0x00, 0x20, 0x01, 0x21,
            0xFF, 0x00, 0x00,
    ]

    // MARK: - 4.1 Typed Tables, Denylist & SonyBool

    @Test func typedTablesDeriveFrameTypeAndDenylistBlocksUnsafeOpcodes() throws {
        // Table 2 multipoint opcode 0x36 MUST encode with frame type 0x0E.
        let t2Encoded = try SonySafetyGuard.encode(SonyMultipoint.getDeviceList(type: 0x02), sequence: 0)
        let t2Decoded = try SonyFrameCodec.decode(t2Encoded)
        #expect(t2Decoded.type == SonyFrame.mdrNo2) // 0x0E
        #expect([UInt8](t2Decoded.payload) == [0x36, 0x02])

        // Table 1 firmware (0x30..0x3F), factory reset (F8 09), GET_TEST (0x0F), power off (24 03), and test modes are blocked.
        let forbiddenT1: [[UInt8]] = [
            [0x30, 0x00], [0x36, 0x02], [0x3F, 0x00],
            [0xF8, 0x09, 0x01],
            [0x0F, 0x00],
            [0x24, 0x03, 0x00],
            [0x68, 0x40, 0x00],
            [0xF8, 0x0B, 0x00],
            [0xF8, 0x10, 0x00],
            [0xF8, 0x08, 0x00],
        ]
        for payload in forbiddenT1 {
            #expect(throws: DriverError.self) {
                _ = try SonySafetyGuard.encode(SonyCommand<SonyTable1>(payload), sequence: 0)
            }
        }
    }

    @Test func sonyBoolUsesInvertedPolarityConsistently() {
        #expect(SonyBool.encode(true) == 0x00)
        #expect(SonyBool.encode(false) == 0x01)
        #expect(SonyBool.decode(0x00) == true)
        #expect(SonyBool.decode(0x01) == false)
        #expect(SonyBool.decode(0x02) == nil)
    }

    // MARK: - 4.2 & 4.3 WH-ULT900N Discovery, Dynamic EQ & Late Read-Back

    @Test func ult900nDiscoveryUses0600HidesUltButtonAndReadsClearBassFirst() async throws {
        let fake = FakeULT900NHeadset()
        let d = SonyMDRDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        await d.waitForCompleteDiscovery()

        let caps = try await d.readCapabilities()
        let visible = Set(caps.userVisibleFeatures)
        #expect(visible.contains(.ultMode))
        #expect(visible.contains(.equalizerPresets))
        #expect(visible.contains(.customEqualizer))
        #expect(visible.contains(.gestureConfiguration))
        #expect(visible.contains(.multipoint))
        #expect(visible.contains(.wearDetection))
        #expect(visible.contains(.speakToChat))
        #expect(visible.contains(.automaticPowerOff))
        #expect(visible.contains(.codecPriority))
        #expect(visible.contains(.upscaling))
        #expect(visible.contains(.safeListening))
        // FunctionType 0x58 is NOT advertised on WH-ULT900N -> hidden & never probed!
        #expect(!visible.contains(.buttonSoundEffects))
        // Voice assistant (0xF4) is Likely -> .experimental (hidden from userVisibleFeatures).
        #expect(caps.support(for: .voicePromptLanguage)?.confidence == .experimental)
        #expect(!visible.contains(.voicePromptLanguage))

        #expect(caps.equalizerBandLabels == ["Clear Bass", "400 Hz", "1 kHz", "2.5 kHz", "6.3 kHz", "16 kHz"])
        #expect(caps.equalizerRange == IntegerRange(minimum: -10, maximum: 10))

        // Verify 56 40 / 56 0C were NEVER sent during connect!
        let sent = await fake.sentFrames
        #expect(!sent.contains { $0.payload.count >= 2 && $0.payload[0] == 0x56 && ($0.payload[1] == 0x40 || $0.payload[1] == 0x0C) })

        let snap = try await d.readSnapshot()
        #expect(snap.identity.model == "WH-ULT900N")
        #expect(snap.firmwareVersion == "1.2.3")
    }

    @Test func eqAndUltWritesSurviveLateApplyAndDynamicOffsetWorksForNonTenModels() async throws {
        // Test 1: WH-ULT900N with 2 stale read-backs after write.
        let ultFake = FakeULT900NHeadset(writeLag: 2)
        let d = SonyMDRDriver(timeout: .seconds(2)) { _ in ultFake }
        try await d.connect(to: identity)

        try await d.perform(.setUltMode(.ult2))
        #expect(await ultFake.sentFrames.last { $0.payload.first == 0x58 }?.payload == [0x58, 0x03, 0x00, 0x02, 0x00])
        #expect(try await d.readSnapshot().ultMode == .ult2)

        try await d.perform(.setEqualizerBands([4, -3, 0, 2, 5, -1]))
        #expect(await ultFake.sentFrames.last { $0.payload.first == 0x58 }?.payload == [0x58, 0x03, 0xA0, 0x02, 0x06, 14, 7, 10, 12, 15, 9])
        #expect(try await d.readSnapshot().equalizer?.bands == [4, -3, 0, 2, 5, -1])

        // Test 2: 5-band model with levelSteps=13 (offset=+6, range -6..+6) and custom preset 0xA1 (no 0xA0).
        let fiveBandFake = FakeULT900NHeadset(
            eqBandCount: 5,
            eqLevelSteps: 13,
            eqPresets: [(0x00, "Off"), (0xA1, "User 1")]
        )
        let d2 = SonyMDRDriver(timeout: .seconds(2)) { _ in fiveBandFake }
        try await d2.connect(to: identity)
        let caps2 = try await d2.readCapabilities()
        #expect(caps2.equalizerBandCount == 5)
        #expect(caps2.equalizerRange == IntegerRange(minimum: -6, maximum: 6))

        try await d2.perform(.setEqualizerBands([6, -6, 0, 3, -2]))
        // offset = (13 - 1)/2 = 6 -> wire = [12, 0, 6, 9, 4], preset = 0xA1!
        #expect(await fiveBandFake.sentFrames.last { $0.payload.first == 0x58 }?.payload == [0x58, 0x03, 0xA1, 0x01, 0x05, 12, 0, 6, 9, 4])
        #expect(try await d2.readSnapshot().equalizer?.bands == [6, -6, 0, 3, -2])
    }

    // MARK: - 4.4 Buttons (`F1 03`, `F8 03` all keys in order, unknown IDs preserved)

    @Test func buttonsParseF103KeepUnknownIDsAndWriteAllKeysInOrder() async throws {
        let parsed = try #require(SonyButtons.parseCapability(Self.sampleF103Fixture))
        #expect(parsed.count == 2)
        let caps = SonyButtons.toButtonCapabilities(parsed)
        let custom1 = try #require(caps[0].presets?.first { $0.id == "custom1" })
        // Unknown function 0x99 MUST become .custom, never dropped!
        let singleTapAllowed = custom1.customizableGestures.first { $0.gesture == .singleTap }?.allowedActions ?? []
        #expect(singleTapAllowed.contains(.custom(id: "sony_fn_0x99", title: "Function 0x99")))

        let fake = FakeULT900NHeadset()
        let d = SonyMDRDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        await d.waitForCompleteDiscovery()

        // Switch key 0 ("left_side") to "custom1" (0x71) while key 1 stays 0x20 -> F8 03 02 71 20!
        try await d.perform(.setButtonPreset(keyID: "left_side", presetID: "custom1"))
        let presetWrite = await fake.sentFrames.last { $0.payload.first == 0xF8 && $0.payload[1] == 0x03 }
        #expect(presetWrite?.type == SonyTable1.frameType)
        #expect(presetWrite?.payload == [0xF8, 0x03, 0x02, 0x71, 0x20])
        #expect(try await d.readSnapshot().buttonPresets?["left_side"] == "custom1")

        // Override single tap on CUSTOM1 to Next Track (0x21) -> FC 03!
        try await d.perform(.setButtonBinding(ButtonBinding(side: .left, input: .touchSurface, gesture: .singleTap, action: .nextTrack)))
        let customWrite = await fake.sentFrames.last { $0.payload.first == 0xFC }
        #expect(customWrite?.type == SonyTable1.frameType)
        #expect(try await d.readSnapshot().buttonBindings?.contains { $0.gesture == .singleTap && $0.action == .nextTrack } == true)
    }

    // MARK: - 4.5 & 4.6 & 4.7 Table 2 Multipoint, Wear Auto-Pause, Audio & Safe Listening

    @Test func multipointUsesTable2FramesOnlyAndSwitchesSource() async throws {
        let fake = FakeULT900NHeadset()
        let d = SonyMDRDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        await d.waitForCompleteDiscovery()

        let before = try await d.readSnapshot().multipoint
        #expect(before?.enabled == true)
        #expect(before?.devices.count == 3)
        #expect(before?.devices[0].isCurrentSource == true)

        try await d.perform(.multipointAction(.switchSource, deviceID: "11:22:33:44:55:02"))
        let after = try await d.readSnapshot().multipoint
        #expect(after?.devices[1].isCurrentSource == true)

        // Verify EVERY 30..3F command went out with frame type 0x0E (Table 2), NEVER 0x0C (Table 1)!
        let allMultipointFrames = await fake.sentFrames.filter { (0x30...0x3F).contains($0.payload.first ?? 0) }
        #expect(!allMultipointFrames.isEmpty)
        #expect(allMultipointFrames.allSatisfy { $0.type == SonyFrame.mdrNo2 })

        // Verify General Setting multipoint toggle uses SonyBool (false -> 0x01).
        try await d.perform(.setMultipointEnabled(false))
        #expect(await fake.sentFrames.last { $0.payload.first == 0xD8 }?.payload == [0xD8, 0xD1, 0x00, 0x01])
    }

    @Test func wearingPushTriggersUnsolicitedUpdateAndAutoPauseStateMachine() async throws {
        let fake = FakeULT900NHeadset()
        let box = Box<HeadphoneSnapshot>()
        let d = SonyMDRDriver(timeout: .seconds(2), onUnsolicited: { box.set($0) }) { _ in fake }
        try await d.connect(to: identity)

        await fake.pushWearingStatus(0x04) // BOTH_NOT_WEAR
        for _ in 0..<40 where box.value?.wearStatus != .notWorn {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(box.value?.wearStatus == .notWorn)

        // AutoPauseStateMachine: default-off does nothing; enabled pauses on worn->notWorn and resumes ONLY if pausedByApp.
        var sm = AutoPauseStateMachine()
        #expect(sm.handle(status: .worn, enabled: false) == .none)
        #expect(sm.handle(status: .notWorn, enabled: false) == .none)

        sm.reset()
        #expect(sm.handle(status: .notWorn, enabled: true) == .none) // never worn yet -> no pause
        #expect(sm.handle(status: .worn, enabled: true) == .none)    // app didn't pause -> no resume
        #expect(sm.handle(status: .notWorn, enabled: true) == .pause)
        #expect(sm.pausedByApp == true)
        #expect(sm.handle(status: .worn, enabled: true) == .resume)
        #expect(sm.pausedByApp == false)
    }

    @Test func undecodableEqPushTriggersAReReadInsteadOfGoingStale() async throws {
        let fake = FakeULT900NHeadset()
        let d = SonyMDRDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        await d.waitForCompleteDiscovery()
        let before = await fake.sentFrames.count

        await fake.pushRaw(type: SonyTable1.frameType, payload: [0x59, SonyEqualizer.typePresetEqAndUlt]) // truncated: cannot parse
        for _ in 0..<60 where await fake.sentFrames.count == before {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await fake.sentFrames.count > before)
    }

    @Test func ultPowerSoundOnlyOnUltClassHeadsets() async throws {
        // ULT WEAR: ULT mode offered, even if the user renamed it (the headset still reports its model).
        let ult = SonyMDRDriver(timeout: .seconds(2)) { _ in FakeULT900NHeadset() }
        try await ult.connect(to: DeviceIdentity(displayName: "My Headphones", brand: .sony))
        await ult.waitForCompleteDiscovery()
        #expect(try await ult.readCapabilities().support(for: .ultMode) != nil)

        // A non-ULT Sony that shares the EQ+ULT command: no ULT card.
        let xm = SonyMDRDriver(timeout: .seconds(2)) { _ in FakeULT900NHeadset(modelName: "WH-1000XM5") }
        try await xm.connect(to: DeviceIdentity(displayName: "WH-1000XM5", brand: .sony))
        await xm.waitForCompleteDiscovery()
        #expect(try await xm.readCapabilities().support(for: .ultMode) == nil)
        #expect(try await xm.readCapabilities().support(for: .equalizerPresets) != nil)   // EQ itself is unaffected
    }

    @Test func speakToChatAutoPowerOffAudioSafeListeningAndLRBatteryVectors() async throws {
        let fake = FakeULT900NHeadset()
        let d = SonyMDRDriver(timeout: .seconds(2)) { _ in fake }
        try await d.connect(to: identity)
        await d.waitForCompleteDiscovery()

        try await d.perform(.setSpeakToChat(true))
        #expect(await fake.sentFrames.last { $0.payload.first == 0xF8 && $0.payload[1] == 0x02 }?.payload == [0xF8, 0x02, 0x00, 0x01])

        try await d.perform(.setAutomaticPowerOff(minutes: 60))
        #expect(await fake.sentFrames.last { $0.payload.first == 0x28 }?.payload == [0x28, 0x04, 0x02, 0x02])

        try await d.perform(.setCodecPriority(prioritizeQuality: false))
        #expect(await fake.sentFrames.last { $0.payload.first == 0xE8 && $0.payload[1] == 0x00 }?.payload == [0xE8, 0x00, 0x01])

        try await d.perform(.setUpscaling(true))
        #expect(await fake.sentFrames.last { $0.payload.first == 0xE8 && $0.payload[1] == 0x01 }?.payload == [0xE8, 0x01, 0x01])

        try await d.perform(.setSafeListeningLimit(enabled: true, limitDb: 3))
        #expect(await fake.sentFrames.last { $0.type == SonyTable2.frameType && $0.payload.first == 0x54 }?.payload == [0x54, 0x05, 0x00])
        #expect(await fake.sentFrames.last { $0.type == SonyTable2.frameType && $0.payload.first == 0x58 }?.payload == [0x58, 0x05, 0x03])

        let liveDb = try await d.readLiveSoundPressureDb()
        #expect(liveDb == 76)

        // LR & Cradle battery parser golden vectors (`23 01` & `23 02`).
        let lr = SonySystemAndAudio.parseBattery([0x23, 0x01, 90, 0x01, 85, 0x00])
        let merged = SonySystemAndAudio.parseBattery([0x23, 0x02, 60, 0x01], merging: lr)
        #expect(merged?.left == 90)
        #expect(merged?.isLeftCharging == true)   // 0x01 = charging
        #expect(merged?.right == 85)
        #expect(merged?.caseLevel == 60)
        #expect(merged?.isCaseCharging == true)   // 0x01 = charging
    }

    @Test func batteryChargingByteValues() {
        // 0 = not charging, 1 = charging, 2 = unknown, 3 = charged (full, still on cable)
        let single = SonySystemAndAudio.parseBattery([0x23, 0x00, 100, 0x03])
        #expect(single?.device == 100)
        #expect(single?.isCharging == false)   // 0x03 charged -> not charging
        let charging = SonySystemAndAudio.parseBattery([0x23, 0x00, 100, 0x01])
        #expect(charging?.isCharging == true)  // 0x01 = charging
        let unknown = SonySystemAndAudio.parseBattery([0x23, 0x00, 100, 0x02])
        #expect(unknown?.isCharging == false)  // 0x02 unknown -> not charging
        let notCharging = SonySystemAndAudio.parseBattery([0x23, 0x00, 100, 0x00])
        #expect(notCharging?.isCharging == false) // 0x00 = not charging
    }

    @Test func parseProtocolInfoULTCapture() throws {
        let info = try #require(SonyDiscovery.parseProtocolInfo([0x01, 0x00, 0x03, 0x00, 0x20, 0x02, 0x00, 0x00]))
        #expect(info.version == 0x0300_2002)
        #expect(info.supportsTable1 && info.supportsTable2)
        let noT2 = try #require(SonyDiscovery.parseProtocolInfo([0x01, 0x00, 0x03, 0x00, 0x00, 0x15, 0x00, 0x01]))
        #expect(noT2.supportsTable1 && !noT2.supportsTable2)
        #expect(SonyDiscovery.parseProtocolInfo([0x01, 0x00, 0x02, 0x00, 0x01, 0x01]) == nil)
    }

    @Test func parseActionResultRejectsShortFrames() {
        #expect(SonyMultipoint.parseActionResult([]) == nil)
        #expect(SonyMultipoint.parseActionResult([0x3D]) == nil)
        #expect(SonyMultipoint.parseActionResult([0x3D, 0x00, 0x00]) == nil)
    }

    @Test func parseActionResultActionLayout() throws {
        // Connect result: 3D <type=00> <action=0x01> <result=0x00> <MAC 17 bytes>
        let mac = "AA:BB:CC:DD:EE:FF"
        let pkt: [UInt8] = [0x3D, 0x00, 0x01, 0x00] + Array(mac.utf8)
        let parsed = try #require(SonyMultipoint.parseActionResult(pkt))
        #expect(parsed.type == 0x00)
        #expect(parsed.resultCode == 0x00)
        #expect(parsed.mac == mac.uppercased())
        #expect(parsed.succeeded == true)

        // Failure result code
        let failPkt: [UInt8] = [0x3D, 0x02, 0x00, 0x01] + Array(mac.utf8)
        let fail = try #require(SonyMultipoint.parseActionResult(failPkt))
        #expect(fail.resultCode == 0x01)
        #expect(fail.succeeded == false)

        // Too short for the action layout (need 21 bytes)
        #expect(SonyMultipoint.parseActionResult([0x3D, 0x00, 0x01]) == nil)
    }

    @Test func parseActionResultSourceSwitchLayout() throws {
        // Source switch: 3D <type=01> <result=0x00> <MAC 17 bytes> (p[2] is result, no action byte)
        let mac = "11:22:33:44:55:01"
        let pkt: [UInt8] = [0x3D, 0x01, 0x00] + Array(mac.utf8)
        let parsed = try #require(SonyMultipoint.parseActionResult(pkt))
        #expect(parsed.type == 0x01)
        #expect(parsed.resultCode == 0x00)
        #expect(parsed.mac == mac.uppercased())
        #expect(parsed.succeeded == true)

        // Non-zero result still fails for source switch
        let failPkt: [UInt8] = [0x3D, 0x01, 0x01] + Array(mac.utf8)
        let fail = try #require(SonyMultipoint.parseActionResult(failPkt))
        #expect(fail.succeeded == false)
    }

    @Test func ncAmbButtonCycle6630And6830GoldenVectors() {
        #expect(SonyButtons.getNcAmbToggle.payload == [0x66, 0x30])
        #expect(SonyButtons.setNcAmbToggle(0x01)?.payload == [0x68, 0x30, 0x01])
        #expect(SonyButtons.setNcAmbToggle(0x02)?.payload == [0x68, 0x30, 0x02])
        #expect(SonyButtons.setNcAmbToggle(0x05) == nil)
        #expect(SonyButtons.parseNcAmbToggle([0x67, 0x30, 0x01]) == 0x01)
        #expect(SonyButtons.parseNcAmbToggle([0x69, 0x30, 0x02]) == 0x02)
        #expect(SonyButtons.parseNcAmbToggle([0x67, 0x30, 0xFF]) == nil)
        #expect(SonyButtons.ncAmbToggleCapability.presets?.map(\.id) == ["nc_asm_off", "nc_asm", "nc_off", "asm_off"])
    }
}
