import Testing
@testable import AnyPodsCore

@Suite struct EnergyPolicyTests {
    private func listen(popups: Bool = true, connected: Bool = false, asleep: Bool = false, screen: Bool = false, low: Bool = false) -> Bool {
        EnergyPolicy.shouldListenForAdverts(popupsOn: popups, headphonesConnected: connected, asleep: asleep, screenAsleep: screen, lowPower: low)
    }

    @Test func listensOnlyWhenACardCouldShow() {
        #expect(listen())
        #expect(!listen(popups: false))
        #expect(!listen(connected: true))
        #expect(!listen(asleep: true))
        #expect(!listen(screen: true))
        #expect(!listen(low: true))
    }

    @Test func retriesStop() {
        var delay = 3.0, waits: [Double] = []
        while let wait = EnergyPolicy.retryWait(delay) { waits.append(wait); delay *= 2 }
        #expect(waits == [3, 6, 12, 24, 48])
    }

    @Test func aHeadsetLeftInPairingModeIsSearchedForLessAndLess() {
        var gap = 25.0, last = -10_000.0, started: [Double] = []
        for now in stride(from: 0.0, through: 3600, by: 30) {   // an advert seen every 30 s for an hour
            let step = EnergyPolicy.inquiryGap(current: gap, sinceLast: now - last)
            gap = step.nextGap
            if step.mayStart { started.append(now); last = now }
        }
        #expect(started.count < 12)                 // was about 120 searches an hour
        #expect(started.first == 0)                 // the first one is still immediate
    }
}
