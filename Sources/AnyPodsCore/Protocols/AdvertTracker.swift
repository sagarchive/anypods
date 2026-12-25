import Foundation

/// Turns the stream of Fast Pair adverts into one card per lid-open or pairing session, without switching the listener off.
///
/// A packet from one headset must never delay another one: earbuds in use nearby advertise all day, so a rule like "pause
/// after a packet" leaves the listener deaf most of the time. Instead every headset has its own small history here, and the
/// listener stays on. macOS reports a known headset once per scan, which keeps wake-ups rare; `Listening` says when to look
/// again, and when to ask for every packet for a few seconds because a headset is deciding whether it is close.
///
/// Times are seconds on any clock that only moves forward.
public struct AdvertTracker: Sendable {
    public enum Card: Equatable, Sendable {
        case pairing(modelID: UInt32)
        case caseOpen(BatterySnapshot)
    }

    public struct Listening: Equatable, Sendable {
        /// Ask for repeated packets, to read the signal more than once.
        public let everyPacket: Bool
        /// Seconds until the scan should restart, so that known headsets are reported again. `nil`: nothing to look at.
        public let reviewAfter: Double?
    }

    /// Bluetooth lets a device stay silent for up to 10.24 s between packets, and a known headset can wait `farReview` for
    /// its turn. Only a longer silence means it left.
    static let gone = 45.0
    static let closeLook = 5.0
    static let maxCloseLooks = 3
    static let samplesNeeded = 3
    static let sampleWindow = 3.0
    static let nearReview = 2.0
    static let farReview = 15.0...30.0
    /// About as long as a card is on screen.
    static let cardLifetime = 10.0

    private enum Kind: Sendable { case pairing, caseOpen }

    private struct Headset: Sendable {
        var lastSeen: Double
        var lastChange: Double
        var samples: [(at: Double, close: Bool)] = []
        var shown: Kind?
        var closeLookFrom: Double?
        var closeLooks = 0

        func looksClosely(at now: Double) -> Bool {
            shown == nil && closeLookFrom.map { now - $0 < AdvertTracker.closeLook } ?? false
        }
    }

    private var headsets: [UUID: Headset] = [:]
    private var lastCard: [Kind: (card: Card, id: UUID, at: Double)] = [:]

    public init() {}

    /// Records one packet. Returns a card the first time a headset is both worth showing and close.
    public mutating func receive(_ advert: FastPairAdvert, from id: UUID, rssi: Int, txPower: Int?, at now: Double) -> Card? {
        guard rssi < 0 else { return nil }   // 127 and 0 mean "no reading"
        headsets = headsets.filter { now - $0.value.lastSeen <= Self.gone }

        var headset = headsets[id] ?? Headset(lastSeen: now, lastChange: now)
        defer { headsets[id] = headset }
        headset.lastSeen = now
        let close = FastPairAdvert.isClose(rssi: rssi, txPower: txPower)
        headset.samples = headset.samples.filter { now - $0.at < Self.sampleWindow }.suffix(Self.samplesNeeded - 1) + [(now, close)]

        let kind: Kind, card: Card
        switch advert {
        case .pairingMode(let modelID): (kind, card) = (.pairing, .pairing(modelID: modelID))
        case .accountData(showUI: true, let battery?): (kind, card) = (.caseOpen, .caseOpen(battery))
        case .accountData(showUI: true, battery: nil):   // says nothing either way
            return nil
        case .accountData:   // lid closed, or buds in use: the next lid-open is a new one
            if headset.shown != nil || headset.closeLookFrom != nil { headset.lastChange = now }
            headset.shown = nil
            headset.closeLookFrom = nil
            headset.closeLooks = 0
            return nil
        }

        guard headset.shown != kind else { return nil }
        headset.shown = nil

        // One strong packet is proof. A middling one is not: reflections lift a headset at 3 m over the line now and then,
        // so it takes three in a row.
        let certain = FastPairAdvert.isClose(rssi: rssi, txPower: txPower, margin: -3)
        if certain || (headset.samples.count == Self.samplesNeeded && headset.samples.allSatisfy(\.close)) {
            headset.shown = kind
            headset.lastChange = now
            headset.closeLookFrom = nil
            // The same card is still up: a bud was lifted out and put back, or the other bud of the pair advertises too.
            if let last = lastCard[kind], now - last.at < Self.cardLifetime, last.id == id || last.card == card { return nil }
            lastCard[kind] = (card, id, now)
            return card
        }
        if !headset.looksClosely(at: now), headset.closeLooks == 0 || (close && headset.closeLooks < Self.maxCloseLooks) {
            headset.closeLookFrom = now
            headset.closeLooks += 1
        }
        return nil
    }

    public func listening(at now: Double) -> Listening {
        let present = headsets.values.filter { now - $0.lastSeen <= Self.gone }
        guard !present.isEmpty else { return Listening(everyPacket: false, reviewAfter: nil) }
        let lookEnds = present.filter { $0.looksClosely(at: now) }.compactMap(\.closeLookFrom).map { $0 + Self.closeLook }
        if let end = lookEnds.max() { return Listening(everyPacket: true, reviewAfter: end - now) }
        // A headset within reach that just changed is likely to change again (lid closed, reopened). The rest can wait,
        // longer the more of them there are, so a crowded room costs no more than a quiet one.
        let lively = present.contains { $0.samples.last?.close == true && now - $0.lastChange < 30 }
        let far = min(max(Self.farReview.lowerBound, 3 * Double(present.count)), Self.farReview.upperBound)
        return Listening(everyPacket: false, reviewAfter: lively ? Self.nearReview : far)
    }
}
