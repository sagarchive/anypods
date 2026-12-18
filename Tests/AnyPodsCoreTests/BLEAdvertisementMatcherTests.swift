import Foundation
import Testing
@testable import AnyPodsCore

struct BLEAdvertisementMatcherTests {

    @Test func nothingManufacturerDataUsesExperimentalUnlessOUIMatches() throws {
        // Generic 0xFFFF with unknown OUI must be `.experimental` (0xFFFF is SIG reserved test company ID).
        let generic = Data([0xFF, 0xFF, 0x01, 0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
        let genericHint = try #require(BLEAdvertisementMatcher.parseManufacturerData(generic))
        #expect(genericHint.brand == .nothing)
        #expect(genericHint.classicMACHint == "AA:BB:CC:DD:EE:FF")
        #expect(genericHint.confidence == .experimental)

        // Documented Nothing OUI (2C:BE:EB from docs/re/nothing.md Section E) upgrades to `.protocolKnown`.
        let nothingOUI = Data([0xFF, 0xFF, 0x01, 0x02, 0x2C, 0xBE, 0xEB, 0x11, 0x22, 0x33])
        let ouiHint = try #require(BLEAdvertisementMatcher.parseManufacturerData(nothingOUI))
        #expect(ouiHint.brand == .nothing)
        #expect(ouiHint.classicMACHint == "2C:BE:EB:11:22:33")
        #expect(ouiHint.confidence == .protocolKnown)
    }

    @Test func undecryptedSonovaAndSennheiserHintsStayExperimental() throws {
        let sonova = try #require(BLEAdvertisementMatcher.parseManufacturerData(Data([0xA3, 0x0B, 0x00, 0x01])))
        #expect(sonova.brand == .sennheiser)
        #expect(sonova.confidence == .experimental)

        let sennheiser = try #require(BLEAdvertisementMatcher.parseManufacturerData(Data([0x95, 0x04, 0x00, 0x01])))
        #expect(sennheiser.brand == .sennheiser)
        #expect(sennheiser.confidence == .experimental)
    }

    @Test func samsungType3AdvertParsesDeviceIDAndUnmasksClassicMACWithReversedXORKey() throws {
        // Hand-computed golden vector from docs/re/samsung.md Section B:
        // br[i] = ble[i] XOR key[5 - i] for i in 0..5
        let bleMAC: [UInt8] = [0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC]
        let key: [UInt8]    = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06]
        // Expected:
        // i=0: 0x12 ^ 0x06 = 0x14
        // i=1: 0x34 ^ 0x05 = 0x31
        // i=2: 0x56 ^ 0x04 = 0x52
        // i=3: 0x78 ^ 0x03 = 0x7B
        // i=4: 0x9A ^ 0x02 = 0x98
        // i=5: 0xBC ^ 0x01 = 0xBD
        let expectedBR: [UInt8] = [0x14, 0x31, 0x52, 0x7B, 0x98, 0xBD]
        #expect(BLEAdvertisementMatcher.unmaskSamsungMAC(bleMAC: bleMAC, key: key) == expectedBR)

        // Synthetic Type-3 payload (bytes after Company ID 0x0075):
        // p[0]=0x42, p[1]=0x09 (SS), p[2]=0x00, p[3]=0x02 (Type 3 LE), p[4]=0x14 (bits 2+4: DEVICE_TYPE + ASSOCIATED_SERVICE_DATA)
        // Bit 2 (6 bytes): deviceCategory=21 (Headphone), icon=1, status=0, contactHash=0,0,0
        // Bit 4 (1 + 10 bytes): len=10, deviceId=0x01,0x42 (Buds), btType=0x01, assoc=0x08 (haveBRDevice, skip=0), key[0..5]
        let payload = Data([
            0x42, 0x09, 0x00, 0x02, 0x14,
            21, 0x01, 0x00, 0x00, 0x00, 0x00,
            10, 0x01, 0x42, 0x01, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
        ])
        let hint = try #require(BLEAdvertisementMatcher.parseSamsungManufacturerData(payload, bleMAC: bleMAC))
        #expect(hint.brand == .samsung)
        #expect(hint.productID == "0142")
        #expect(hint.isBudsDevice == true)
        #expect(hint.obfuscatedMACKey == Data(key))
        #expect(hint.classicMACHint == "14:31:52:7B:98:BD")
    }

    @Test func jblClassicBroadcastExtractsLittleEndianPIDAndSixByteMAC() throws {
        // Company ID 0x0ECB (LE: CB 0E) + PID 0x20F2 (LE: F2 20 = Tour Pro 3) + 6-byte MAC DE:AD:BE:EF:01:02
        let raw = Data([0xCB, 0x0E, 0xF2, 0x20, 0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02])
        let hint = try #require(BLEAdvertisementMatcher.parseManufacturerData(raw))
        #expect(hint.brand == .jbl)
        #expect(hint.productID == "20F2")
        #expect(hint.classicMACHint == "DE:AD:BE:EF:01:02")
    }

    @Test func boseCaseBatteryPopupAdvertExtractsCaseAndEarbudLevels() throws {
        // Company ID 0x009E (LE: 9E 00) + raw[0]=0x04 (BMAP 1.1.0 case battery) + pid=0x68 (QC Ultra Earbuds)
        // flags=0xC0 (lidOpen + caseCharging) + case=82%, left=95%, right=90%
        let raw = Data([0x9E, 0x00, 0x04, 0x68, 0xC0, 82, 95, 90])
        let hint = try #require(BLEAdvertisementMatcher.parseManufacturerData(raw))
        #expect(hint.brand == .bose)
        #expect(hint.productID == "0x68")
        #expect(hint.batteryHint?.caseLevel == 82)
        #expect(hint.batteryHint?.isCaseCharging == true)
        #expect(hint.batteryHint?.left == 95)
        #expect(hint.batteryHint?.right == 90)
    }

    @Test func fastPairServiceDataParsesThreeByteDiscoverableModelIDOnly() throws {
        let discoverable = try #require(BLEAdvertisementMatcher.parseFastPairServiceData(Data([0xFE, 0xB1, 0xC7])))
        #expect(discoverable.fastPairModelID == "FEB1C7")
        #expect(discoverable.isPairingMode == true)
        #expect(BLEAdvertisementMatcher.parseFastPairServiceData(Data([0x00, 0x11, 0x22, 0x33])) == nil)
    }

    @Test func correlationPrefersMACHintAndRejectsAmbiguousNames() {
        let mac1 = DeviceIdentity(displayName: "ULT WEAR", bluetoothAddress: "AA-BB-CC-DD-EE-01", brand: .sony)
        let mac2 = DeviceIdentity(displayName: "ULT WEAR", bluetoothAddress: "AA-BB-CC-DD-EE-02", brand: .sony)
        let jbl = DeviceIdentity(displayName: "JBL Tour One M3", bluetoothAddress: "DE:AD:BE:EF:01:02", brand: .jbl)

        let macHint = BLEAdvertisementHint(brand: .jbl, classicMACHint: "de-ad-be-ef-01-02")
        #expect(BLEAdvertisementMatcher.correlate(hint: macHint, localName: nil, against: [mac1, mac2, jbl]) == jbl)

        // Ambiguous duplicate Classic names must NOT falsely correlate.
        #expect(BLEAdvertisementMatcher.correlate(hint: nil, localName: "ULT WEAR", against: [mac1, mac2, jbl]) == nil)

        // Unique name hint succeeds.
        #expect(BLEAdvertisementMatcher.correlate(hint: nil, localName: "JBL Tour One M3", against: [mac1, mac2, jbl]) == jbl)
    }
}
