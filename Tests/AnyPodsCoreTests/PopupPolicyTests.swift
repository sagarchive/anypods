import Testing
@testable import AnyPodsCore

@Suite struct PopupPolicyTests {
    private func admit(_ visible: PopupKind?, _ incoming: PopupKind, visibleDevice: String? = "realme Buds Air 5 Pro",
                       incomingDevice: String? = "realme Buds Air 5 Pro", user: Bool = false) -> PopupAdmission {
        PopupPolicy.admit(visible: visible, visibleDevice: visibleDevice, incoming: incoming, incomingDevice: incomingDevice, userInitiated: user)
    }

    @Test func nothingOnScreenAlwaysShows() {
        for kind in [PopupKind.nearby, .caseOpened, .connected, .modeChanged, .ultChanged, .sceneApplied, .lowBattery, .manual] {
            #expect(admit(nil, kind) == .show)
        }
    }

    @Test func lidOpenThenConnectIsOneCardThatUpdates() {
        #expect(admit(.caseOpened, .connected) == .morph)
        #expect(admit(.nearby, .connected) == .morph)
        #expect(admit(.caseOpened, .connected, incomingDevice: "Beats") == .show)    // a different device is its own card
        #expect(admit(.caseOpened, .connected, visibleDevice: nil) == .show)         // unknown device: never guess
    }

    @Test func echoesOfTheSameConnectAreDropped() {
        #expect(admit(.connected, .connected) == .drop)
        #expect(admit(.connected, .caseOpened) == .drop)
        #expect(admit(.caseOpened, .caseOpened) == .drop)
        #expect(admit(.caseOpened, .connected, incomingDevice: "REALME BUDS AIR 5 PRO") == .morph)   // names compare without case
    }

    @Test func modeReadsDuringAConnectCardAreDroppedButUserChangesShow() {
        for card in [PopupKind.caseOpened, .nearby, .connected] {
            #expect(admit(card, .modeChanged, incomingDevice: nil) == .drop)
            #expect(admit(card, .ultChanged, incomingDevice: nil) == .drop)
            #expect(admit(card, .modeChanged, incomingDevice: nil, user: true) == .show)
        }
    }

    @Test func importantCardsAreNeverDropped() {
        #expect(admit(.connected, .lowBattery, incomingDevice: nil) == .show)
        #expect(admit(.connected, .manual, incomingDevice: nil) == .show)
        #expect(admit(.modeChanged, .connected) == .show)
    }
}
