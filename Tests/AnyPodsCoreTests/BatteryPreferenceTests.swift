import Testing
@testable import AnyPodsCore

/// Battery merge rules, using the realme Buds Air 5 Pro values from the field trace:
/// the 0x0106 reply `00 02 01 64 03 00` is L100 / case 0 with no right bud reported.
struct BatteryPreferenceTests {
    private let fullDriverReading = BatterySnapshot(left: 100, right: 90, caseLevel: 100)
    private let partialDriverReading = BatterySnapshot(left: 100, caseLevel: 0)   // device reports no right bud

    @Test func macOSFallbackWithZeroCaseKeepsOnlyTheLeftBud() {
        let macOS = BatterySnapshot(left: 100, caseLevel: 0)
        let fallback = macOS.treatingZeroCaseAsUnknown()
        #expect(fallback.left == 100)
        #expect(fallback.right == nil)
        #expect(fallback.caseLevel == nil)          // 0 from macOS is unknown, not 0%
    }

    @Test func nonZeroCaseIsKeptAsIs() {
        let macOS = BatterySnapshot(left: 80, right: 70, caseLevel: 55)
        #expect(macOS.treatingZeroCaseAsUnknown() == macOS)
    }

    @Test func zeroCaseWithNoEarbudsBecomesEmpty() {
        let macOS = BatterySnapshot(caseLevel: 0).treatingZeroCaseAsUnknown()
        #expect(macOS.isEmpty)
    }

    @Test func driverFullReadingBeatsTheMacOSFallbackAndIsNotMixedWithIt() {
        // Rule (a): the driver's reading is the whole answer; macOS parts never fill its gaps.
        let macOS = BatterySnapshot(left: 100, caseLevel: 0).treatingZeroCaseAsUnknown()
        let shown = fullDriverReading.merged(over: nil)
        #expect(shown.left == 100 && shown.right == 90 && shown.caseLevel == 100)
        #expect(shown != macOS)
        #expect(shown.merged(over: nil) == fullDriverReading)
    }

    @Test func partialDriverUpdateKeepsTheRightBudFromTheEarlierFullReading() {
        // Rule (d): a later reading that lacks the right bud must not erase the 90 reported before.
        let shown = partialDriverReading.merged(over: fullDriverReading)
        #expect(shown.left == 100)
        #expect(shown.right == 90)
        #expect(shown.caseLevel == 0)               // the device's own new value wins for each present part
    }

    @Test func nilPartsStayNilWithoutAnEarlierReading() {
        let shown = partialDriverReading.merged(over: nil)
        #expect(shown.right == nil)
        #expect(shown.caseLevel == 0)
    }

    @Test func mergeFillsChargingFlagsOnlyWhenMissing() {
        let earlier = BatterySnapshot(left: 60, right: 55, isLeftCharging: true, isRightCharging: false)
        let later = BatterySnapshot(left: 62, isLeftCharging: false)
        let shown = later.merged(over: earlier)
        #expect(shown.left == 62 && shown.isLeftCharging == false)   // new reading wins
        #expect(shown.right == 55 && shown.isRightCharging == false) // missing part kept
    }
}
