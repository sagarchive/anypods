import Foundation
import Testing
@testable import AnyPodsCore

/// Full-featured fake realme Buds Air 5 Pro exercising Stage 3 EQ, gestures, switches, and multipoint.
private actor FullFakeRealmeBuds: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = RealmeTLReassembler()

    var noise: UInt8 = 0x08
    var eqPreset: UInt8 = 0x01
    var customEq = RealmeTLProtocol.CustomEQProfile(
        isSelected: true,
        minDb: -6,
        maxDb: 6,
        eqID: 1,
        name: "MyEQ",
        frequenciesHz: [62, 250, 1000, 4000, 8000, 16000],
        gainsDb: [2, 1, 0, -1, 1, 2]
    )
    var dynamicBass = RealmeTLProtocol.DynamicBassState(minValue: -5, maxValue: 5, currentValue: 2)
    var gestures: [RealmeTLProtocol.RawKeyFunction] = [
        .init(side: 0x01, button: 0x01, gesture: 0x02, function: 0x01), // L 2x -> play/pause
        .init(side: 0x02, button: 0x01, gesture: 0x02, function: 0x06), // R 2x -> next
        .init(side: 0x01, button: 0x01, gesture: 0x04, function: 0x08), // L hold -> ANC cycle
    ]
    var switches: [RealmeTLProtocol.FeatureSwitch: Bool] = [
        .gameMode: false,
        .dualConnection: true,
        .highQualityAudio: true,
        .windNoiseReduction: false,
        .spatialAudio3D: false,
        .dynamicBass: true,
    ]
    // Stored in forward MAC order; serialized REVERSED on wire per `docs/re/realme.md`!
    var hosts: [(mac: [UInt8], conn: UInt8, flag: UInt8, name: String)] = [
        ([0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33], 2, 1, "MacBook"),
        ([0x10, 0x20, 0x30, 0x40, 0x50, 0x60], 0, 0, "Phone"),
    ]
    var lastMultipointWrite: [UInt8]?

    init() {
        (incoming, out) = AsyncStream<Data>.makeStream()
    }

    func send(_ data: Data) async throws {
        for packet in reassembler.feed(data) {
            let body: [UInt8]
            switch packet.command {
            case RealmeTLProtocol.Cmd.battery:
                body = [0x00, 0x03, 0x01, 88, 0x02, 0xDB /* 0x80|91 */, 0x03, 70]
            case RealmeTLProtocol.Cmd.getNoise:
                body = [0x00, 0x01, 0x01, noise]
            case RealmeTLProtocol.Cmd.setNoise:
                if packet.data.count >= 3 { noise = packet.data[2] }
                body = [0x00]
            case RealmeTLProtocol.Cmd.getEqPreset:
                body = [0x00, eqPreset]
            case RealmeTLProtocol.Cmd.setEqPreset:
                if let v = packet.data.first { eqPreset = v }
                body = [0x00]
            case RealmeTLProtocol.Cmd.getCustomEq:
                let encoded = RealmeTLProtocol.encodeSetCustomEq(action: 1, profile: customEq)
                body = [0x00, 0x01] + encoded
            case RealmeTLProtocol.Cmd.setCustomEq:
                if let parsed = RealmeTLProtocol.parseCustomEq([0x00, 0x01] + packet.data)?.first {
                    customEq = parsed
                }
                body = [0x00]
            case RealmeTLProtocol.Cmd.getDynamicBass:
                body = [0x00] + RealmeTLProtocol.encodeDynamicBass(dynamicBass)
            case RealmeTLProtocol.Cmd.setDynamicBass:
                if let parsed = RealmeTLProtocol.parseDynamicBass([0x00] + packet.data) {
                    dynamicBass = parsed
                }
                body = [0x00]
            case RealmeTLProtocol.Cmd.getGestures:
                var b: [UInt8] = [0x00, UInt8(gestures.count)]
                for g in gestures { b.append(contentsOf: [g.side, g.button, g.gesture, g.function]) }
                body = b
            case RealmeTLProtocol.Cmd.setGestures:
                if packet.data.count >= 5 {
                    let g = RealmeTLProtocol.RawKeyFunction(
                        side: packet.data[1], button: packet.data[2],
                        gesture: packet.data[3], function: packet.data[4]
                    )
                    if let idx = gestures.firstIndex(where: { $0.side == g.side && $0.button == g.button && $0.gesture == g.gesture }) {
                        gestures[idx] = g
                    } else {
                        gestures.append(g)
                    }
                }
                body = [0x00]
            case RealmeTLProtocol.Cmd.getSwitches:
                let reqIds = Array(packet.data.dropFirst())
                var pairs: [UInt8] = []
                var cnt: UInt8 = 0
                for raw in reqIds {
                    if let sw = RealmeTLProtocol.FeatureSwitch(rawValue: raw), let val = switches[sw] {
                        pairs.append(contentsOf: [raw, val ? 0x01 : 0x00])
                        cnt += 1
                    }
                }
                body = [0x00, cnt] + pairs
            case RealmeTLProtocol.Cmd.setSwitch:
                if packet.data.count >= 2, let sw = RealmeTLProtocol.FeatureSwitch(rawValue: packet.data[0]) {
                    switches[sw] = (packet.data[1] != 0)
                }
                body = [0x00]
            case RealmeTLProtocol.Cmd.getMultipointList:
                var b: [UInt8] = [0x00, UInt8(hosts.count)]
                for h in hosts {
                    let nameBytes = [UInt8](h.name.utf8)
                    let rev = Array(h.mac.reversed())
                    b.append(contentsOf: rev + [UInt8(3 + nameBytes.count), h.conn, h.flag, UInt8(nameBytes.count)] + nameBytes)
                }
                body = b
            case RealmeTLProtocol.Cmd.setMultipointAction:
                lastMultipointWrite = packet.data
                if packet.data.count == 8 {
                    let forwardMac = Array(packet.data[1..<7].reversed())
                    let action = packet.data[7]
                    switch action {
                    case 0x00: // disconnect
                        for i in hosts.indices where hosts[i].mac == forwardMac { hosts[i].conn = 0 }
                    case 0x01: // connect
                        for i in hosts.indices where hosts[i].mac == forwardMac { hosts[i].conn = 1 }
                    case 0x02: // delete
                        hosts.removeAll { $0.mac == forwardMac }
                    default: break
                    }
                }
                body = [0x00]
            default:
                body = [0x00]
            }
            out.yield(RealmeTLCodec.encode(.init(command: packet.command | 0x8000, transferID: packet.transferID, data: body)))
        }
    }

    func close() async { out.finish() }
}

struct RealmeStage3Tests {
    private let identity = DeviceIdentity(displayName: "realme Buds Air 5 Pro", brand: .realme, formFactor: .earbuds)

    @Test func safetyGuardBlocksDebugAndSelfTestCommands() {
        #expect(RealmeSafetyGuard.isBlocked(0x012A))
        #expect(RealmeSafetyGuard.isBlocked(0x0F00))
        #expect(RealmeSafetyGuard.isBlocked(0x0F01))
        #expect(RealmeSafetyGuard.isBlocked(0x0F02))
        #expect(!RealmeSafetyGuard.isBlocked(0x040B))
    }

    @Test func multipointActionReversesMACAndUsesConfirmed012ActionCodes() throws {
        let disconnect = try #require(RealmeTLProtocol.encodeMultipointAction(mac: "10:20:30:40:50:60", action: .disconnect))
        let connect = try #require(RealmeTLProtocol.encodeMultipointAction(mac: "10:20:30:40:50:60", action: .connect))
        let delete = try #require(RealmeTLProtocol.encodeMultipointAction(mac: "10:20:30:40:50:60", action: .delete))
        #expect(disconnect == [0x01, 0x60, 0x50, 0x40, 0x30, 0x20, 0x10, 0x00])
        #expect(connect == [0x01, 0x60, 0x50, 0x40, 0x30, 0x20, 0x10, 0x01])
        #expect(delete == [0x01, 0x60, 0x50, 0x40, 0x30, 0x20, 0x10, 0x02])
    }

    @Test func fullStage3DriverControlsEQGesturesSwitchesAndMultipointWithReadBack() async throws {
        let fake = FullFakeRealmeBuds()
        let driver = RealmeTLDriver(timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        let caps = try await driver.readCapabilities()
        #expect(Set(caps.userVisibleFeatures).isSuperset(of: [
            .battery, .noiseControl, .equalizerPresets, .customEqualizer,
            .bassBoost, .gestureConfiguration, .lowLatencyMode, .codecPriority,
            .spatialAudio, .multipoint,
        ]))
        #expect(caps.supportsMultipointList)

        try await driver.perform(.setEqualizerPreset("deep_bass"))
        try await driver.perform(.setEqualizerBands([-4, -2, 0, 2, 4, 6]))
        try await driver.perform(.setBassBoostLevel(4))
        try await driver.perform(.setButtonBinding(ButtonBinding(
            side: .left, input: .touchSurface, gesture: .doubleTap, action: .previousTrack
        )))
        try await driver.perform(.setLowLatency(true))
        try await driver.perform(.setSpatialAudio(.fixed))
        try await driver.perform(.multipointAction(.connect, deviceID: "10:20:30:40:50:60"))
        #expect(await fake.lastMultipointWrite == [0x01, 0x60, 0x50, 0x40, 0x30, 0x20, 0x10, 0x01])

        try await driver.perform(.multipointAction(.forget, deviceID: "10:20:30:40:50:60"))
        #expect(await fake.lastMultipointWrite == [0x01, 0x60, 0x50, 0x40, 0x30, 0x20, 0x10, 0x02])

        let snap = try await driver.readSnapshot()
        #expect(snap.equalizer?.bands == [-4, -2, 0, 2, 4, 6])
        #expect(snap.bassBoostLevel == 4)
        #expect(snap.lowLatency == true)
        #expect(snap.spatialAudio == .fixed)
        #expect(snap.buttonBindings?.contains(ButtonBinding(
            side: .left, input: .touchSurface, gesture: .doubleTap, action: .previousTrack
        )) == true)
        #expect(snap.multipoint?.devices.count == 1)
    }
}
