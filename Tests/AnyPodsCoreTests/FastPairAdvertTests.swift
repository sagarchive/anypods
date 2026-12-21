import Foundation
import Testing
@testable import AnyPodsCore

/// Vectors below are real adverts captured from a realme Buds Air 5 Pro on 2026-12-21 (passive scan, no connection).
@Suite struct FastPairAdvertTests {
    private func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map {
            UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16)!
        }
    }

    @Test func pairingModeCarriesTheModelID() {
        #expect(FastPairAdvert.parse(bytes("f78624")) == .pairingMode(modelID: 0xF78624))
    }

    @Test func caseOpenAdvertShowsUIWithPlainBatteryLevels() throws {
        // 00 | 60 filter(6B) | 11 salt(1B) | 33 battery x3 (show UI): 100, 100, 100
        guard case .accountData(let show, let battery?) = FastPairAdvert.parse(bytes("0060c608a6654f80110033646464")) else {
            Issue.record("did not parse"); return
        }
        #expect(show)
        #expect(battery.left == 100 && battery.right == 100 && battery.caseLevel == 100)
        #expect(battery.isLeftCharging == false)
    }

    @Test func hideUIMeansTheBudsWentBackInTheCase() {
        guard case .accountData(let show, _) = FastPairAdvert.parse(bytes("00607c5624391311110034646464")) else {
            Issue.record("did not parse"); return
        }
        #expect(!show)
    }

    @Test func aBudOutOfTheCaseReadsAsUnknownNotZero() throws {
        // 0xFF = charging bit + 0x7F (unknown): that bud is not reporting. It must not become 127% or 0%.
        guard case .accountData(_, let right?) = FastPairAdvert.parse(bytes("0060c4a78a13452e11003364ff64")) else {
            Issue.record("did not parse"); return
        }
        #expect(right.left == 100 && right.right == nil && right.caseLevel == 100)
        guard case .accountData(let show, let left?) = FastPairAdvert.parse(bytes("0060b24661491706110034ff6464")) else {
            Issue.record("did not parse"); return
        }
        #expect(!show && left.left == nil && left.right == 100)
    }

    @Test func malformedOrForeignDataIsRejected() {
        #expect(FastPairAdvert.parse([]) == nil)
        #expect(FastPairAdvert.parse(bytes("0060c608")) == nil)                          // truncated filter
        #expect(FastPairAdvert.parse(bytes("0160c608a6654f80110033646464")) == nil)      // reserved flag bits (low nibble) set
        #expect(FastPairAdvert.parse(bytes("0560c608a6654f8011003364646464")) == nil)    // wrong filter type/length
    }

    @Test func closenessUsesTheAdvertisedTxPower() {
        // The realme sends tx -13 dBm: about 1 m is -54 dBm; with 6 dB slack the cut-off is -60.
        #expect(FastPairAdvert.isClose(rssi: -37, txPower: -13))
        #expect(FastPairAdvert.isClose(rssi: -54, txPower: -13))
        #expect(!FastPairAdvert.isClose(rssi: -75, txPower: -13))
        #expect(!FastPairAdvert.isClose(rssi: -75, txPower: 4))       // a stronger transmitter has a stricter cut-off (-43)
        #expect(FastPairAdvert.isClose(rssi: -40, txPower: 4))
        #expect(!FastPairAdvert.isClose(rssi: 0, txPower: -13))       // 0 means "no reading"
    }
}
