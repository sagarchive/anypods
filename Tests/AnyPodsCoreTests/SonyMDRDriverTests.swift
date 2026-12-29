import Testing
import Foundation
@testable import AnyPodsCore

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? { lock.withLock { stored } }
    func set(_ v: T) { lock.withLock { stored = v } }
}

/// A headset in a box: ACKs every command with the toggled sequence, answers the v2 inquiries, keeps state.
actor FakeSonyHeadset: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = SonyFrameReassembler()
    private var deviceSequence: UInt8 = 0
    private let answers: Bool
    private let ignoresSets: Bool
    private let plainEq: Bool      // older layout: no type-3 message, `56 00` answers <preset> <count> <bands>
    private let noiseLag: Int
    private var pendingNoise: (on: UInt8, ambient: UInt8, voice: UInt8, level: UInt8)?
    private var staleReads = 0

    private(set) var battery = 80
    private(set) var noise: (on: UInt8, ambient: UInt8, voice: UInt8, level: UInt8) = (1, 0, 0, 0)
    private(set) var eqPreset: UInt8 = 0x00
    private(set) var eqBands = [Int](repeating: 0, count: 6)
    private(set) var ultMode: UInt8 = 1
    private(set) var ultPreset: UInt8 = 0x10
    private(set) var ultBands: [UInt8] = [10, 10, 10, 10, 10, 10]
    private(set) var ultButton: [(effect: UInt8, status: UInt8)] = [(1, 0), (2, 0), (3, 1), (5, 0)]
    private(set) var hostSequences: [UInt8] = []
    private(set) var hostAcks: [UInt8] = []
    private(set) var commands: [[UInt8]] = []

    init(answers: Bool = true, ignoresSets: Bool = false, plainEq: Bool = false, noiseLag: Int = 0) {
        self.plainEq = plainEq
        self.noiseLag = noiseLag
        (incoming, out) = AsyncStream<Data>.makeStream()
        self.answers = answers
        self.ignoresSets = ignoresSets
    }

    func send(_ data: Data) async throws {
        for frame in reassembler.feed(data) {
            if frame.type == SonyFrame.ack { hostAcks.append(frame.sequence); continue }
            let payload = [UInt8](frame.payload)
            hostSequences.append(frame.sequence)
            commands.append(payload)
            guard answers else { continue }
            out.yield(SonyFrameCodec.encode(SonyFrame(type: SonyFrame.ack, sequence: 1 - frame.sequence)))
            if let reply = respond(to: payload) {
                out.yield(SonyFrameCodec.encode(SonyFrame(type: SonyFrame.mdr, sequence: deviceSequence, payload: Data(reply))))
                deviceSequence ^= 1
            }
        }
    }

    func close() async { out.finish() }

    /// The ULT button on the ear cup: the headset switches mode and announces it, unasked.
    func pressUltButton(to mode: UInt8) {
        ultMode = mode
        out.yield(SonyFrameCodec.encode(SonyFrame(type: SonyFrame.mdr, sequence: deviceSequence,
                                                  payload: Data([0x59, 0x03, ultPreset, ultMode, UInt8(ultBands.count)] + ultBands))))
        deviceSequence ^= 1
    }

    private func respond(to p: [UInt8]) -> [UInt8]? {
        switch p.first {
        case 0x00: return [0x01, 0x00, 0x03, 0x00, 0x20, 0x02, 0x00, 0x00] // WH-ULT900N capture
        case 0x02: return [0x03, 0x00, 0x00]
        case 0x04 where p.count > 1 && p[1] == 0x01:
            let bytes = Array("ULT WEAR".utf8)
            return [0x05, 0x01, UInt8(bytes.count)] + bytes
        case 0x04 where p.count > 1 && p[1] == 0x02:
            let bytes = Array("1.1.0".utf8)
            return [0x05, 0x02, UInt8(bytes.count)] + bytes
        case 0x06 where p.count > 1 && p[1] == 0x00:
            // Advertise Table 1 FunctionTypes matching this fake's mode (`plainEq` vs full ULT + ULT button).
            var fns: [UInt8] = [0x20, 0x61]
            if plainEq {
                fns += [0x50, 0x55]
            } else {
                fns += [0x53, 0x58]
            }
            return [0x07, 0x00, UInt8(fns.count)] + fns.flatMap { [$0, 0x00] }
        case 0x22: return [0x23, 0x00, UInt8(battery), 0x00]
        case 0x50 where p.count > 1 && p[1] == 0x03:
            // Captured from a WH-ULT900N: 6 bands, 21 steps, 12 presets (Off, Bright...Speech, A0-A2), no names.
            return [0x51, 0x03, 0x06, 0x15, 0x0a, 0x0c, 0x00, 0x00, 0x10, 0x00, 0x11, 0x00, 0x12, 0x00, 0x13, 0x00, 0x14, 0x00,
                    0x15, 0x00, 0x16, 0x00, 0x17, 0x00, 0xa0, 0x00, 0xa1, 0x00, 0xa2, 0x00]
        case 0x50 where p.count > 1 && p[1] == 0x40:
            return [0x51, 0x40, 0x01, 0x04]
        case 0x5A where p.count > 1 && (p[1] == 0x03 || p[1] == 0x00):
            // Captured WH-ULT900N extended info: Clear Bass, 400, 1000, 2500, 6300, 16000 Hz.
            return [0x5B, p[1], 0x06,
                    0x10, 0x00, 0x01,
                    0x01, 0x01, 0x90,
                    0x01, 0x03, 0xE8,
                    0x01, 0x09, 0xC4,
                    0x01, 0x18, 0x9C,
                    0x01, 0x3E, 0x80]
        case 0x56 where p.count > 1 && p[1] == 0x03:
            return plainEq ? nil : [0x57, 0x03, ultPreset, ultMode, UInt8(ultBands.count)] + ultBands
        case 0x56 where p.count > 1 && p[1] == 0x40:
            return [0x57, 0x40, UInt8(ultButton.count)] + ultButton.flatMap { [$0.effect, $0.status] }
        case 0x56:
            // A WH-ULT900N answers the plain EQ read in the ULT layout (captured: 57 00 00 01 06 0a 0a 0a 0a 0a 0a).
            if plainEq { return [0x57, 0x00, eqPreset, 0x06] + eqBands.map { UInt8($0 + 10) } }
            return [0x57, 0x00, ultPreset, ultMode, UInt8(ultBands.count)] + ultBands
        case 0x58:
            guard !ignoresSets, p.count >= 3 else { return nil }
            if p[1] == 0x03, p.count >= 5 {
                ultPreset = p[2]; ultMode = p[3]
                if p[4] > 0 { ultBands = Array(p[5..<min(p.count, 5 + Int(p[4]))]) } // count 0 = keep the curve (assumed)
            } else if p[1] == 0x40 {
                ultButton = (0..<Int(p[2])).map { (p[3 + $0 * 2], p[4 + $0 * 2]) }
            } else if p.count >= 4 {
                if p[2] == 0xA0, p.count >= 10 { eqPreset = 0xA0; eqBands = (0..<6).map { Int(p[4 + $0]) - 10 } } else { eqPreset = p[2] }
            }
            return nil
        case 0x66:
            // A real headset ACKs the write at once but applies it a moment later: early reads still show the old state.
            if staleReads > 0 { staleReads -= 1 } else if let next = pendingNoise { noise = next; pendingNoise = nil }
            return [0x67, 0x17, 0x01, noise.on, noise.ambient, noise.voice, noise.level]
        case 0x68:
            if !ignoresSets, p.count >= 7 {
                if noiseLag > 0 { pendingNoise = (p[3], p[4], p[5], p[6]); staleReads = noiseLag } else { noise = (p[3], p[4], p[5], p[6]) }
            }
            return nil
        default: return nil
        }
    }
}

struct SonyMDRDriverTests {
    private func driver(_ fake: FakeSonyHeadset, timeout: Duration = .seconds(2)) -> SonyMDRDriver {
        SonyMDRDriver(timeout: timeout) { _ in fake }
    }
    private let identity = DeviceIdentity(displayName: "ULT WEAR", brand: .sony)

    @Test func handlesOnlyServicesCarryingTheV2UUID() {
        let d = driver(FakeSonyHeadset())
        #expect(d.canHandle(identity: identity, serviceUUIDs: ["956C7B26-D49A-4BA8-B03F-B17D393CB6E2"]))
        #expect(!d.canHandle(identity: identity, serviceUUIDs: [SonyFrameCodec.serviceUUIDv1]))
        #expect(!d.canHandle(identity: identity, serviceUUIDs: []))
    }

    @Test func connectProbesAndReportsOnlyWhatTheHeadsetAnswered() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        await d.waitForCompleteDiscovery()
        let caps = try await d.readCapabilities()
        #expect(Set(caps.userVisibleFeatures) == [.firmwareInformation, .battery, .noiseControl, .transparency, .ambientLevel, .ambientVoiceFocus, .equalizerPresets, .customEqualizer, .ultMode, .buttonSoundEffects])
        #expect(caps.noiseModes == [.off, .noiseCancellation, .transparency])
        #expect(caps.ambientLevelRange == IntegerRange(minimum: 0, maximum: 20))
    }

    @Test func voiceFocusUpdatesAndReadsBack() async throws {
        let fake = FakeSonyHeadset()
        let d = driver(fake)
        try await d.connect(to: identity)
        try await d.perform(.setVoiceFocus(true))
        let snap = try await d.readSnapshot()
        #expect(snap.noiseMode == .transparency)
        #expect(snap.voiceFocus == true)
    }

    @Test func connectWritesNothing() async throws {
        let fake = FakeSonyHeadset()
        try await driver(fake).connect(to: identity)
        let sent = await fake.commands.map { $0[0] }
        // Only read-only handshake, 06 00 discovery, capability, and state GET opcodes — never any SET (x4/x8/xC).
        let readOnlyOps: Set<UInt8> = [0x00, 0x02, 0x04, 0x06, 0x22, 0x50, 0x56, 0x5A, 0x66]
        #expect(!sent.isEmpty)
        #expect(sent.allSatisfy { readOnlyOps.contains($0) })
        #expect(sent.contains(0x06))
    }

    @Test func snapshotReflectsDeviceState() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        let s = try await d.readSnapshot()
        #expect(s.connected)
        #expect(s.battery?.device == 80)
        #expect(s.noiseMode == .noiseCancellation)
    }

    @Test func settingAmbientIsReadBackFromTheHeadset() async throws {
        let fake = FakeSonyHeadset()
        let d = driver(fake)
        try await d.connect(to: identity)
        try await d.perform(.setNoiseMode(.transparency))
        #expect(await fake.commands.last { $0[0] == 0x68 } == [0x68, 0x17, 0x01, 0x01, 0x01, 0x00, 0x0A])
        try await d.perform(.setAmbientLevel(14))
        let s = try await d.readSnapshot()
        #expect(s.noiseMode == .transparency)
        #expect(s.ambientLevel == 14)
    }

    @Test func noiseCancellingAndOffEncodeAsDocumented() async throws {
        let fake = FakeSonyHeadset()
        let d = driver(fake)
        try await d.connect(to: identity)
        try await d.perform(.setNoiseMode(.off))
        #expect(await fake.commands.last { $0[0] == 0x68 } == [0x68, 0x17, 0x01, 0x00, 0x00, 0x00, 0x00])
        try await d.perform(.setNoiseMode(.noiseCancellation))
        #expect(await fake.commands.last { $0[0] == 0x68 } == [0x68, 0x17, 0x01, 0x01, 0x00, 0x00, 0x00])
    }

    @Test func aWriteTheHeadsetIgnoresIsReportedNotSwallowed() async throws {
        let d = driver(FakeSonyHeadset(ignoresSets: true))
        try await d.connect(to: identity)
        do {
            try await d.perform(.setNoiseMode(.off))
            Issue.record("expected deviceRejected")
        } catch DriverError.deviceRejected {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test func outOfRangeAmbientLevelIsClamped() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        try await d.perform(.setAmbientLevel(99))
        #expect(try await d.readSnapshot().ambientLevel == 20)
    }

    @Test func unsupportedCommandsAreRefused() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        do {
            try await d.perform(.findEarbuds(side: .both))
            Issue.record("expected unsupportedCommand")
        } catch DriverError.unsupportedCommand {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test func sequenceNumbersFollowTheDevicesAcks() async throws {
        let fake = FakeSonyHeadset()
        try await driver(fake).connect(to: identity)
        let seqs = await fake.hostSequences
        #expect(seqs.count >= 6)
        #expect(seqs == seqs.indices.map { UInt8($0 % 2) }) // device ACK of seq s says "use 1-s next"
    }

    @Test func everyDeviceDataFrameIsAckedWithTheToggledSequence() async throws {
        let fake = FakeSonyHeadset()
        try await driver(fake).connect(to: identity)
        try await Task.sleep(for: .milliseconds(50))
        let acks = await fake.hostAcks
        #expect(acks.count >= 6)
        #expect(acks == acks.indices.map { UInt8(1 - ($0 % 2)) })
    }

    @Test func aSilentHeadsetTimesOutAndLeavesTheDriverDisconnected() async {
        let d = driver(FakeSonyHeadset(answers: false), timeout: .milliseconds(100))
        do {
            try await d.connect(to: identity)
            Issue.record("expected timeout")
        } catch DriverError.timeout {
        } catch {
            Issue.record("wrong error: \(error)")
        }
        #expect(await !d.isConnected)
    }

    @Test func commandsBeforeConnectFailCleanly() async {
        let d = driver(FakeSonyHeadset())
        do {
            _ = try await d.readSnapshot()
            Issue.record("expected notConnected")
        } catch DriverError.notConnected {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    // MARK: Equalizer

    @Test func equalizerCapabilitiesComeFromTheHeadsetAnswering() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        let caps = try await d.readCapabilities()
        #expect(caps.equalizerBandCount == 6)
        #expect(caps.equalizerPresets.map(\.id).contains("bass"))
        #expect(caps.equalizerBandLabels.first == "Clear Bass")
        #expect(caps.equalizerRange == IntegerRange(minimum: -10, maximum: 10))
    }

    @Test func presetIsWrittenAndReadBack() async throws {
        let fake = FakeSonyHeadset(plainEq: true)
        let d = driver(fake, timeout: .milliseconds(150))
        try await d.connect(to: identity)
        try await d.perform(.setEqualizerPreset("bass"))
        #expect(await fake.commands.last { $0[0] == 0x58 } == [0x58, 0x00, 0x16, 0x00])
        #expect(try await d.readSnapshot().equalizer?.preset == "bass")
    }

    @Test func customBandsEncodeWithTheTenOffsetAndReadBack() async throws {
        let fake = FakeSonyHeadset(plainEq: true)
        let d = driver(fake, timeout: .milliseconds(150))
        try await d.connect(to: identity)
        try await d.perform(.setEqualizerBands([3, -2, 0, 5, -10, 10]))
        #expect(await fake.commands.last { $0[0] == 0x58 } == [0x58, 0x00, 0xA0, 0x06, 13, 8, 10, 15, 0, 20])
        let eq = try await d.readSnapshot().equalizer
        #expect(eq?.preset == "custom")
        #expect(eq?.bands == [3, -2, 0, 5, -10, 10])
    }

    @Test func outOfRangeBandsAreClampedNotSentRaw() async throws {
        let fake = FakeSonyHeadset(plainEq: true)
        let d = driver(fake, timeout: .milliseconds(150))
        try await d.connect(to: identity)
        try await d.perform(.setEqualizerBands([99, -99, 0, 0, 0, 0]))
        #expect(await fake.commands.last { $0[0] == 0x58 } == [0x58, 0x00, 0xA0, 0x06, 20, 0, 10, 10, 10, 10])
    }

    @Test func anEqualizerWriteTheHeadsetIgnoresIsReported() async throws {
        let d = driver(FakeSonyHeadset(ignoresSets: true))
        try await d.connect(to: identity)
        do {
            try await d.perform(.setEqualizerPreset("vocal"))
            Issue.record("expected deviceRejected")
        } catch DriverError.deviceRejected {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test func aUltHeadsetKeepsEqualizerAndUltModeInOneMessage() async throws {
        let fake = FakeSonyHeadset()
        let d = driver(fake)
        try await d.connect(to: identity)
        try await d.perform(.setEqualizerPreset("bass"))
        #expect(await fake.commands.last { $0[0] == 0x58 } == [0x58, 0x03, 0x16, 0x01, 0x00]) // preset only, ULT mode echoed
        let eq = try await d.readSnapshot().equalizer
        #expect(eq?.preset == "bass")
        #expect(eq?.bands == [0, 0, 0, 0, 0, 0]) // the curve is kept when a preset is chosen
        try await d.perform(.setEqualizerBands([3, -2, 0, 5, -10, 10]))
        #expect(await fake.commands.last { $0[0] == 0x58 } == [0x58, 0x03, 0xA0, 0x01, 0x06, 13, 8, 10, 15, 0, 20])
        #expect(try await d.readSnapshot().equalizer?.bands == [3, -2, 0, 5, -10, 10])
    }

    @Test func theEqualizerReplyCapturedFromAnUltWearParsesAsSixFlatBands() {
        // Real bytes from a WH-ULT900N: the first versions read "01" as the band count and drew one band.
        let eq = SonyV2.parseEq([0x57, 0x00, 0x00, 0x01, 0x06, 10, 10, 10, 10, 10, 10])
        #expect(eq?.preset == "off")
        #expect(eq?.bands == [0, 0, 0, 0, 0, 0])
    }

    @Test func aWriteTheHeadsetAppliesLateIsStillConfirmed() async throws {
        let d = driver(FakeSonyHeadset(noiseLag: 3))
        try await d.connect(to: identity)
        try await d.perform(.setNoiseMode(.off)) // the first reads still show noise cancelling
        #expect(try await d.readSnapshot().noiseMode == .off)
    }

    @Test func theHeadsetsOwnPresetListIsParsedAndTrimmedToNine() async throws {
        let real: [UInt8] = [0x51, 0x03, 0x06, 0x15, 0x0a, 0x0c, 0x00, 0x00, 0x10, 0x00, 0x11, 0x00, 0x12, 0x00, 0x13, 0x00, 0x14, 0x00,
                             0x15, 0x00, 0x16, 0x00, 0x17, 0x00, 0xa0, 0x00, 0xa1, 0x00, 0xa2, 0x00]
        let capability = SonyV2.parseEqCapability(real)
        #expect(capability?.bandCount == 6)
        #expect(capability?.presets.count == 12)
        #expect(SonyV2.parseEqCapability(Array(real.dropLast(3))) == nil) // truncated

        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        let shown = try await d.readCapabilities().equalizerPresets.map(\.id)
        #expect(shown == ["off", "bright", "excited", "mellow", "vocal", "treble", "bass", "speech", "custom"])
    }

    @Test func aButtonPressOnTheHeadsetReachesTheAppWithoutPolling() async throws {
        let fake = FakeSonyHeadset()
        let got = Box<HeadphoneSnapshot>()
        let d = SonyMDRDriver(timeout: .seconds(2), onUnsolicited: { got.set($0) }) { _ in fake }
        try await d.connect(to: identity)
        await fake.pressUltButton(to: 2)
        for _ in 0..<40 where got.value == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(got.value?.ultMode == .ult2)
    }

    @Test func equalizerParsingAcceptsLongerRepliesAndUnknownPresets() {
        let long: [UInt8] = [0x57, 0x00, 0x01, 0x06, 10, 10, 10, 10, 10, 10, 0x99, 0x99]
        let eq = SonyV2.parseEq(long)
        #expect(eq?.preset == "0x01") // a preset id this app has no name for must not crash or be dropped
        #expect(eq?.bands == [0, 0, 0, 0, 0, 0])
        #expect(SonyV2.parseEq([0x57, 0x00, 0x00, 0x06, 10]) == nil) // truncated
    }

    // MARK: ULT mode and ULT button

    @Test func ultFeaturesAreOfferedOnlyWhenTheHeadsetAnswers() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        let caps = try await d.readCapabilities()
        #expect(caps.support(for: .ultMode) != nil)
        #expect(caps.support(for: .buttonSoundEffects) != nil)
    }

    @Test func snapshotReportsUltModeAndTheButtonCycle() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        let s = try await d.readSnapshot()
        #expect(s.ultMode == .ult1)
        #expect(s.ultButton?.map(\.id) == ["ult", "ult1", "ult2", "flat"])
        #expect(s.ultButton?.first { $0.id == "ult2" }?.enabled == false)
    }

    @Test func changingUltModeSendsBackThePresetAndBandsUntouched() async throws {
        let fake = FakeSonyHeadset()
        let d = driver(fake)
        try await d.connect(to: identity)
        try await d.perform(.setUltMode(.ult2))
        let write = await fake.commands.last { $0.count > 1 && $0[0] == 0x58 && $0[1] == 0x03 }
        // Per docs/re/sony.md (Lj20/h;->s) & Stage 1 Section 4.3: ULT change sends count = 0 so bands stay untouched.
        #expect(write == [0x58, 0x03, 0x10, 0x02, 0x00])
        #expect(try await d.readSnapshot().ultMode == .ult2)
    }

    @Test func togglingAnUltButtonEffectWritesTheWholeListAndReadsItBack() async throws {
        let fake = FakeSonyHeadset()
        let d = driver(fake)
        try await d.connect(to: identity)
        try await d.perform(.setButtonSoundEffect(id: "ult2", enabled: true))
        let write = await fake.commands.last { $0.count > 1 && $0[0] == 0x58 && $0[1] == 0x40 }
        #expect(write == [0x58, 0x40, 4, 1, 0, 2, 0, 3, 0, 5, 0])
        #expect(try await d.readSnapshot().ultButton?.first { $0.id == "ult2" }?.enabled == true)
    }

    @Test func theUltButtonKeepsAtLeastOneEffect() async throws {
        let d = driver(FakeSonyHeadset())
        try await d.connect(to: identity)
        try await d.perform(.setButtonSoundEffect(id: "ult", enabled: false))
        try await d.perform(.setButtonSoundEffect(id: "ult1", enabled: false))
        do {
            try await d.perform(.setButtonSoundEffect(id: "flat", enabled: false)) // would leave an empty cycle
            Issue.record("expected unsupportedCommand")
        } catch DriverError.unsupportedCommand {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test func anUltWriteTheHeadsetIgnoresIsReported() async throws {
        let d = driver(FakeSonyHeadset(ignoresSets: true))
        try await d.connect(to: identity)
        do {
            try await d.perform(.setUltMode(.off))
            Issue.record("expected deviceRejected")
        } catch DriverError.deviceRejected {
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test func ultParsersRejectMalformedReplies() {
        #expect(SonyV2.parseUlt([0x57, 0x03, 0x10, 0x09, 0x00]) == nil)              // ULT value 9 is not a mode
        #expect(SonyV2.parseUlt([0x57, 0x03, 0x10, 0x01, 0x06, 10]) == nil)          // truncated bands
        #expect(SonyV2.parseUltAssign([0x57, 0x40, 0x02, 0x01, 0x00]) == nil)        // truncated pairs
        #expect(SonyV2.parseUltAssign([0x57, 0x40, 0x01, 0x63, 0x00])?.isEmpty == true) // unknown effect dropped, not guessed
    }
}
