import Foundation
import Testing
@testable import AnyPodsCore

/// Fake Sennheiser MOMENTUM 4 / MTW4 headset speaking GAIA v3 over RFCOMM SPP wrapper.
private actor FakeSennheiserHeadset: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = SennheiserGAIAReassembler(useSPPWrapper: true)

    var ancOn: UInt8 = 1
    var transparencyOn: UInt8 = 0
    /// Order of noise-control write headers sent (0x1A04 ANC, 0x1804 Transparent Hearing).
    private(set) var noiseWriteOrder: [UInt16] = []
    var eqCentibels: [Int8] = [0, 0, 0, 0, 0]
    var bassBoost: UInt8 = 0
    var mmi: [UInt16: UInt8] = [
        0x0101: 0x06, // Left single -> Transparent Hearing
        0x0102: 0x03, // Left double -> Prev
        0x0104: 0x05, // Left hold -> Vol Down
        0x0001: 0x01, // Right single -> Play/Pause
        0x0002: 0x02, // Right double -> Next
        0x0004: 0x04, // Right hold -> Vol Up
    ]
    var touchLocked: UInt8 = 0
    var smartPause: UInt8 = 1
    var autoPowerOffMinutes: UInt16 = 30
    var sidetone: UInt8 = 1
    var lowLatency: UInt8 = 0
    var pairedDevices: [(idx: UInt8, conn: UInt8, name: String)] = [
        (0, 2, "MacBook Pro"),
        (1, 0, "iPhone"),
    ]

    init() {
        (incoming, out) = AsyncStream<Data>.makeStream()
    }

    func send(_ data: Data) async throws {
        for pdu in reassembler.feed(data) {
            let rspHeader = pdu.header | 0x0100 // set pduType = Response (0b10)
            switch (pdu.vendorID, pdu.header) {
            case (0x001D, 0x0000):
                reply(0x001D, rspHeader, [0x03, 0x00])
            case (0x0495, 0x0007):
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1201):
                reply(0x0495, rspHeader, [0x00, 0x05, 0x00, 0x08, 0x00, 0x20]) // 5.8.32
            case (0x0495, 0x0602):
                reply(0x0495, rspHeader, [0x00, 0x01])
            case (0x0495, 0x0603):
                reply(0x0495, rspHeader, [90, 85, 70])
            case (0x0495, 0x0402):
                reply(0x0495, rspHeader, [0x03, 0x03]) // both ON_HEAD
            case (0x0495, 0x1A05):
                reply(0x0495, rspHeader, [ancOn])
            case (0x0495, 0x1A04):
                noiseWriteOrder.append(0x1A04)
                ancOn = pdu.payload.first ?? 0
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1A00):
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1805):
                reply(0x0495, rspHeader, [transparencyOn])
            case (0x0495, 0x1804):
                noiseWriteOrder.append(0x1804)
                transparencyOn = pdu.payload.first ?? 0
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1000):
                reply(0x0495, rspHeader, [5, UInt8(bitPattern: Int8(-60)), 60, 0, 1])
            case (0x0495, 0x1001):
                if pdu.payload.count >= 2, Int(pdu.payload[0]) < eqCentibels.count {
                    eqCentibels[Int(pdu.payload[0])] = Int8(bitPattern: pdu.payload[1])
                }
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1002):
                let idx = Int(pdu.payload.first ?? 0)
                let val = idx < eqCentibels.count ? eqCentibels[idx] : 0
                reply(0x0495, rspHeader, [UInt8(bitPattern: val)])
            case (0x0495, 0x1008):
                bassBoost = pdu.payload.first ?? 0
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1009):
                reply(0x0495, rspHeader, [bassBoost])
            case (0x0495, 0x1601):
                let key = (UInt16(pdu.payload[0]) << 8) | UInt16(pdu.payload[1])
                if let fn = mmi[key] {
                    reply(0x0495, rspHeader, [pdu.payload[0], pdu.payload[1], fn])
                } else {
                    reply(0x0495, pdu.header | 0x0180, [0x01])
                }
            case (0x0495, 0x1600):
                let key = (UInt16(pdu.payload[0]) << 8) | UInt16(pdu.payload[1])
                mmi[key] = pdu.payload[2]
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1606):
                touchLocked = pdu.payload.first ?? 0
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1607):
                reply(0x0495, rspHeader, [touchLocked])
            case (0x0495, 0x080C):
                smartPause = pdu.payload.first ?? 0
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x080D):
                reply(0x0495, rspHeader, [smartPause])
            case (0x0495, 0x0600):
                if pdu.payload.count >= 3, pdu.payload[0] == 0 {
                    autoPowerOffMinutes = (UInt16(pdu.payload[1]) << 8) | UInt16(pdu.payload[2])
                }
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x0601):
                reply(0x0495, rspHeader, [0x00, UInt8(autoPowerOffMinutes >> 8), UInt8(autoPowerOffMinutes & 0xFF)])
            case (0x0495, 0x0805):
                sidetone = pdu.payload.first ?? 0
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x0806):
                reply(0x0495, rspHeader, [sidetone])
            case (0x0495, 0x0817):
                lowLatency = pdu.payload.first ?? 0
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x0818):
                reply(0x0495, rspHeader, [lowLatency])
            case (0x0495, 0x0800):
                reply(0x0495, rspHeader, [0x09]) // aptX Lossless
            case (0x0495, 0x081A):
                reply(0x0495, rspHeader, [0x00, 0x00, 0xAC, 0x44]) // 44100 Hz
            case (0x0495, 0x1400):
                reply(0x0495, rspHeader, [0x00, UInt8(pairedDevices.count)])
            case (0x0495, 0x1401):
                let idx = pdu.payload.first ?? 0
                if let dev = pairedDevices.first(where: { $0.idx == idx }) {
                    reply(0x0495, rspHeader, [dev.idx, 0x01, dev.conn] + Array(dev.name.utf8))
                } else {
                    reply(0x0495, pdu.header | 0x0180, [0x02])
                }
            case (0x0495, 0x1402):
                let idx = pdu.payload.first ?? 0
                for i in pairedDevices.indices where pairedDevices[i].idx == idx { pairedDevices[i].conn = 1 }
                reply(0x0495, rspHeader, [])
            case (0x0495, 0x1405):
                let idx = pdu.payload.first ?? 0
                pairedDevices.removeAll { $0.idx == idx }
                reply(0x0495, rspHeader, [])
            default:
                reply(pdu.vendorID, pdu.header | 0x0180, [0x01])
            }
        }
    }

    private func reply(_ vendor: UInt16, _ header: UInt16, _ payload: [UInt8]) {
        out.yield(SennheiserGAIACodec.encodeSPPFrame(.init(vendorID: vendor, header: header, payload: payload)))
    }

    func setAncOn(_ value: UInt8) { ancOn = value }

    func close() async { out.finish() }
}

struct SennheiserGAIATests {
    private let identity = DeviceIdentity(displayName: "MOMENTUM TW 4", brand: .sennheiser, formFactor: .earbuds)

    @Test func safetyGuardBlocksFactoryResetCalibrationOTAAndDeleteList() {
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x0040))
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x1406))
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x080F))
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x0201))
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x0817)) // low latency set
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x1403)) // multipoint disconnect
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x1405)) // multipoint forget
        #expect(SennheiserSafetyGuard.isBlocked(vendorID: 0x001D, pduHeader: 0x0804))
        #expect(!SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x1600))
        #expect(!SennheiserSafetyGuard.isBlocked(vendorID: 0x0495, pduHeader: 0x1402)) // multipoint connect still allowed
    }

    @Test func autoPowerOffEncodesSecondsAndParsesMinutes() {
        // 30 min -> 1800 s = 0x07 0x08; 15 min -> 900 s = 0x03 0x84
        #expect(SennheiserGAIACodec.encodeAutoPowerOff(minutes: 30) == [0x00, 0x07, 0x08])
        #expect(SennheiserGAIACodec.encodeAutoPowerOff(minutes: 15) == [0x00, 0x03, 0x84])
        #expect(SennheiserGAIACodec.encodeAutoPowerOff(minutes: 60) == [0x00, 0x0E, 0x10])
        #expect(SennheiserGAIACodec.encodeAutoPowerOff(minutes: 0) == [0x00, 0x00, 0x00])
        // Clamped at u16 max: 65535 s -> 1092 min (rounded), payload [0x00, hi, lo]
        #expect(SennheiserGAIACodec.encodeAutoPowerOff(minutes: 1000000) == [0x00, 0xFF, 0xFF])
        // Parse seconds back to minutes, rounded to nearest ((s + 30) / 60)
        #expect(SennheiserGAIACodec.parseAutoPowerOff([0x00, 0x03, 0x84]) == 15) // 900 s
        #expect(SennheiserGAIACodec.parseAutoPowerOff([0x00, 0x07, 0x08]) == 30) // 1800 s
        #expect(SennheiserGAIACodec.parseAutoPowerOff([0x00, 0x00, 0x1D]) == 0)   // 29 s rounds to 0
        #expect(SennheiserGAIACodec.parseAutoPowerOff([0x00, 0x00, 0x1E]) == 1)   // 30 s rounds to 1
        #expect(SennheiserGAIACodec.parseAutoPowerOff([0x00, 0x00, 0x25]) == 1)   // 37 s rounds to 1
    }

    @Test func sppFrameWithXORChecksumRoundTripsAndEnforcesVolumeLongPressConstraint() {
        let pdu = SennheiserGAIACodec.PDU(header: 0x0600, payload: SennheiserGAIACodec.encodeAutoPowerOff(minutes: 60))
        let wire = SennheiserGAIACodec.encodeSPPFrame(pdu, includeChecksum: true)
        #expect(wire[0] == 0xFF && wire[1] == 0x03 && wire[2] == 0x01 && wire[3] == 0x03)
        var r = SennheiserGAIAReassembler(useSPPWrapper: true)
        #expect(r.feed(wire) == [pdu])

        // Confirmed constraint: VOLUME_UP only valid on LONG_PRESS (`0x04`)
        #expect(SennheiserGAIACodec.wireMMIFunction(.volumeUp, gesture: .singleTap) == nil)
        #expect(SennheiserGAIACodec.wireMMIFunction(.volumeUp, gesture: .hold) == 0x04)
    }

    @Test func driverDiscoversAndControlsEQMMIAutoPowerOffAndMultipoint() async throws {
        let fake = FakeSennheiserHeadset()
        let driver = SennheiserGAIADriver(useSPPWrapper: true, timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)

        let caps = try await driver.readCapabilities()
        #expect(Set(caps.userVisibleFeatures).isSuperset(of: [
            .battery, .perEarbudBattery, .caseBattery, .wearDetection, .noiseControl, .transparency,
            .customEqualizer, .bassBoost, .gestureConfiguration, .touchLock, .autoPause,
            .automaticPowerOff, .sidetone, .multipoint, .firmwareInformation,
        ]))

        try await driver.perform(.setNoiseMode(.transparency))
        try await driver.perform(.setEqualizerBands([3.0, 1.0, 0.0, -2.0, 2.0]))
        try await driver.perform(.setBassBoostLevel(1))
        try await driver.perform(.setButtonBinding(ButtonBinding(
            side: .left, input: .touchSurface, gesture: .singleTap, action: .playPause
        )))
        try await driver.perform(.setTouchLock(true))
        try await driver.perform(.setAutomaticPowerOff(minutes: 60))
        try await driver.perform(.multipointAction(.connect, deviceID: "1"))

        let snap = try await driver.readSnapshot()
        #expect(snap.firmwareVersion == "5.8.32")
        #expect(snap.codecInfo?.codecName == "aptX Lossless")
        #expect(snap.codecInfo?.sampleRateHz == 44100)
        #expect(snap.noiseMode == .transparency)
        #expect(snap.equalizer?.bands == [3, 1, 0, -2, 2])
        #expect(snap.bassBoostLevel == 1)
        #expect(snap.touchLocked == true)
        #expect(snap.autoPowerOffMinutes == 60)
        #expect(snap.multipoint?.devices.first(where: { $0.id == "1" })?.connected == true)
    }

    @Test func transparencySwitchesAncOnFirst() async throws {
        let fake = FakeSennheiserHeadset()
        await fake.setAncOn(0) // ANC off initially
        let driver = SennheiserGAIADriver(useSPPWrapper: true, timeout: .seconds(2)) { _ in fake }
        try await driver.connect(to: identity)
        try await driver.perform(.setNoiseMode(.transparency))
        let order = await fake.noiseWriteOrder
        #expect(order == [0x1A04, 0x1804]) // ANC on first, then Transparent Hearing
        #expect(await fake.transparencyOn == 1)
        #expect(await fake.ancOn == 1)
    }
}
