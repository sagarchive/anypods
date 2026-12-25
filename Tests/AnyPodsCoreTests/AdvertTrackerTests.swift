import Foundation
import Testing
@testable import AnyPodsCore

/// Signal levels below assume TX -13 dBm (realme Buds Air 5 Pro): 1 m is about -54, the "close" line is -60, "certain" is -51.
@Suite struct AdvertTrackerTests {
    private let mine = UUID(), other = UUID()
    private let battery = BatterySnapshot(left: 90, right: 80, caseLevel: 70)
    private var open: FastPairAdvert { .accountData(showUI: true, battery: battery) }
    private var closed: FastPairAdvert { .accountData(showUI: false, battery: battery) }
    private let pairing = FastPairAdvert.pairingMode(modelID: 0xF78624)

    @Test func aStrongFirstPacketIsEnough() {
        var tracker = AdvertTracker()
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 0) == .caseOpen(battery))
        #expect(tracker.receive(pairing, from: other, rssi: -45, txPower: -13, at: 0) == .pairing(modelID: 0xF78624))
    }

    @Test func aMiddlingSignalNeedsThreeInARow() {
        var tracker = AdvertTracker()
        #expect(tracker.receive(open, from: mine, rssi: -57, txPower: -13, at: 0) == nil)
        #expect(tracker.listening(at: 0).everyPacket)                                       // look closer, for a few seconds
        #expect(tracker.receive(open, from: mine, rssi: -57, txPower: -13, at: 0.3) == nil)
        #expect(tracker.receive(open, from: mine, rssi: -58, txPower: -13, at: 0.6) == .caseOpen(battery))
        #expect(!tracker.listening(at: 0.6).everyPacket)

        var broken = AdvertTracker()
        for (i, rssi) in [-57, -70, -57, -57, -70].enumerated() {
            #expect(broken.receive(open, from: mine, rssi: rssi, txPower: -13, at: Double(i) * 0.3) == nil)
        }
    }

    @Test func oneCardPerLidOpen() {
        var tracker = AdvertTracker()
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 0) != nil)
        for t in stride(from: 2.0, through: 600, by: 14) {                                  // left open on the desk
            #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: t) == nil)
        }
        #expect(tracker.receive(closed, from: mine, rssi: -45, txPower: -13, at: 604) == nil)
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 606) != nil) // opened again
    }

    @Test func aPacketWithoutBatteryIsNotALidClosing() {
        var tracker = AdvertTracker()
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 0) != nil)
        #expect(tracker.receive(.accountData(showUI: true, battery: nil), from: mine, rssi: -45, txPower: -13, at: 30) == nil)
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 32) == nil)
    }

    @Test func aCardThatIsStillUpIsNotShownAgain() {
        var tracker = AdvertTracker()
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 0) != nil)
        #expect(tracker.receive(open, from: other, rssi: -45, txPower: -13, at: 1) == nil)       // the other bud of the same pair
        #expect(tracker.receive(closed, from: mine, rssi: -45, txPower: -13, at: 2) == nil)
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 3) == nil)        // a bud lifted out and put back
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 20) == nil)       // and not late, either
        let theirs = FastPairAdvert.accountData(showUI: true, battery: BatterySnapshot(left: 40, right: 50, caseLevel: 60))
        #expect(tracker.receive(theirs, from: UUID(), rssi: -45, txPower: -13, at: 4) != nil)    // different earbuds never wait
        #expect(tracker.receive(pairing, from: mine, rssi: -45, txPower: -13, at: 5) != nil)     // nor does pairing mode
        #expect(tracker.receive(pairing, from: other, rssi: -45, txPower: -13, at: 6) == nil)
    }

    @Test func aHeadsetThatLeftAndCameBackIsNew() {
        var tracker = AdvertTracker()
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 0) != nil)
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 40) == nil)   // a quiet spell, not an absence
        #expect(tracker.receive(open, from: mine, rssi: -45, txPower: -13, at: 90) != nil)
    }

    @Test func missingReadingsAreIgnored() {
        var tracker = AdvertTracker()
        for rssi in [127, 0] { #expect(tracker.receive(open, from: mine, rssi: rssi, txPower: -13, at: 0) == nil) }
        #expect(tracker.listening(at: 0) == .init(everyPacket: false, reviewAfter: nil))
    }

    @Test func aHeadsetLeftOpenAcrossTheRoomStopsCosting() {
        var tracker = AdvertTracker(), close = 0
        for t in stride(from: 0.0, to: 600, by: 0.25) {
            if tracker.listening(at: t).everyPacket { close += 1 }
            _ = tracker.receive(open, from: other, rssi: Int(t * 4).isMultiple(of: 7) ? -58 : -66, txPower: -13, at: t)
        }
        #expect(Double(close) * 0.25 <= Double(AdvertTracker.maxCloseLooks) * AdvertTracker.closeLook + 1)
        #expect((tracker.listening(at: 600).reviewAfter ?? 0) >= 15)
    }

    /// The fault this type exists for: the listener used to go deaf for 5 to 45 s after any packet, so other people's
    /// earbuds hid yours. A radio model (path loss, 5 dB fading, 30% of packets heard, 250 ms between them) replays a lid
    /// opened half a metre away among other headsets, driving the tracker the way `AdvertScanner` does.
    @Test(arguments: [0, 5, 10]) func aCrowdedRoomDoesNotDelayTheCard(others: Int) {
        var delays: [Double] = []
        for seed in 0..<200 {
            var random = SplitMix64(state: UInt64(seed) &* 7919 &+ 1)
            let opensAt = 20 + 10 * random.unit()
            var devices = [(id: UUID(), metres: 0.5, from: opensAt, advert: open)]
            for _ in 0..<others { devices.append((UUID(), 2 + 6 * random.unit(), 0, closed)) }
            var packets: [(at: Double, device: Int)] = []
            for (i, d) in devices.enumerated() {
                var t = d.from + 0.25 * random.unit()
                while t < 60 { if random.unit() < 0.3 { packets.append((t, i)) }; t += 0.25 + 0.01 * random.unit() }
            }
            packets.sort { $0.at < $1.at }

            var tracker = AdvertTracker(), everyPacket = false, reviewAt = Double.infinity, reported = Set<Int>()
            var shownAt = Double.infinity
            for packet in packets where shownAt == .infinity {
                func listen(restart: Bool, at now: Double) {
                    let next = tracker.listening(at: now)
                    if restart || next.everyPacket != everyPacket { everyPacket = next.everyPacket; reported = []; reviewAt = .infinity }
                    if let wait = next.reviewAfter { reviewAt = min(reviewAt, now + wait) }
                }
                if packet.at >= reviewAt { listen(restart: true, at: reviewAt) }
                guard everyPacket || reported.insert(packet.device).inserted else { continue }
                let d = devices[packet.device]
                let rssi = Int((-54 - 20 * log10(d.metres) + 5 * random.gaussian()).rounded())
                if tracker.receive(d.advert, from: d.id, rssi: rssi, txPower: -13, at: packet.at) != nil { shownAt = packet.at }
                listen(restart: false, at: packet.at)
            }
            delays.append(shownAt - opensAt)
        }
        delays.sort()
        #expect(delays[100] < 1.2, "median \(delays[100]) s with \(others) other headsets")
        #expect(delays[190] < 6, "95th percentile \(delays[190]) s with \(others) other headsets")
    }
}

@Suite struct FastPairModelNameTests {
    @Test func advertisedModelIDsResolveToNames() {
        #expect(ModelProfileLoader.modelName(fastPairID: 0xF78624) == "realme Buds Air 5 Pro")   // captured from the real earbuds
        #expect(ModelProfileLoader.modelName(fastPairID: 0xACC520) == "Nothing Ear (2)")
        #expect(ModelProfileLoader.modelName(fastPairID: 0x000001) == nil)
    }

    @Test func onlyTheSameModelIsRecognised() {
        #expect(ModelProfileLoader.isSameModel("realme Buds Air 5 Pro", "realme Buds Air 5 Pro"))
        #expect(ModelProfileLoader.isSameModel("realme Buds Air 5 Pro", "Buds Air5 Pro"))
        #expect(ModelProfileLoader.isSameModel("Nothing Ear (2)", "Ear (2)"))
        #expect(!ModelProfileLoader.isSameModel("CMF Buds", "CMF Buds Pro"))      // pressing Pair on one must never pair the other
        #expect(!ModelProfileLoader.isSameModel("Nothing Ear (2)", "Nothing Ear (a)"))
        #expect(!ModelProfileLoader.isSameModel("realme Buds Air 5 Pro", nil))
        #expect(!ModelProfileLoader.isSameModel(nil, nil))
        #expect(!ModelProfileLoader.isSameModel("realme Buds Air 5 Pro", "Pro"))
    }
}

private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gaussian() -> Double { (-2 * log(max(unit(), 1e-12))).squareRoot() * cos(2 * .pi * unit()) }
}
