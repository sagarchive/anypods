import Foundation

/// Parsed advisory hint extracted from a BLE advertisement packet.
///
/// IMPORTANT: Because BLE peripherals use Resolvable Private Addresses (RPAs) on macOS,
/// BLE advertisements are treated strictly as correlation **hints**, never as cryptographic
/// identity or driver-selection truth.
public struct BLEAdvertisementHint: Hashable, Sendable {
    public let brand: HeadphoneBrand
    public let productID: String?
    public let classicMACHint: String?
    public let obfuscatedMACKey: Data?
    public let batteryHint: BatterySnapshot?
    public let isPairingMode: Bool?
    public let fastPairModelID: String?
    public let isBudsDevice: Bool?
    public let confidence: SupportConfidence

    public init(
        brand: HeadphoneBrand,
        productID: String? = nil,
        classicMACHint: String? = nil,
        obfuscatedMACKey: Data? = nil,
        batteryHint: BatterySnapshot? = nil,
        isPairingMode: Bool? = nil,
        fastPairModelID: String? = nil,
        isBudsDevice: Bool? = nil,
        confidence: SupportConfidence = .protocolKnown
    ) {
        self.brand = brand
        self.productID = productID
        self.classicMACHint = classicMACHint
        self.obfuscatedMACKey = obfuscatedMACKey
        self.batteryHint = batteryHint
        self.isPairingMode = isPairingMode
        self.fastPairModelID = fastPairModelID
        self.isBudsDevice = isBudsDevice
        self.confidence = confidence
    }
}

/// Pure, platform-independent BLE advertisement parser & Classic-device correlator.
///
/// Implements Section E vendor advertisement rules from `docs/re/*.md` without requiring CoreBluetooth.
public enum BLEAdvertisementMatcher {

    public enum CompanyID {
        public static let samsung: UInt16 = 0x0075
        public static let bose: UInt16 = 0x009E
        /// Sennheiser Communications A/S Bluetooth SIG Company ID (also GAIA v3 vendor ID `0x0495`, docs/re/sennheiser.md Section E).
        public static let sennheiser: UInt16 = 0x0495
        /// Sonova Consumer Hearing Bluetooth SIG Company ID (docs/re/sennheiser.md Section E; shared across Sonova brands).
        public static let sonova: UInt16 = 0x0BA3
        public static let nothingPrimary: UInt16 = 0x0CCB
        public static let jblHarman: UInt16 = 0x0ECB
        public static let nothingAlt: UInt16 = 0x2CBE
        /// Bluetooth SIG reserved test/internal company ID used by Nothing X (`DeviceParser.parseDeviceAddressFromManufactureData`).
        /// High false-positive risk across non-Nothing BLE devices unless corroborated by a known Nothing OUI or Fast Pair ID.
        public static let nothingCustom: UInt16 = 0xFFFF
    }

    /// Documented Nothing/CMF Classic Bluetooth MAC OUI prefixes (`docs/re/nothing.md` Section E `LOCAL_OUIs`).
    public static let nothingOUIPrefixes: Set<String> = [
        "2C:BE:EB", "3C:B0:ED", "2C:BE:EE", "04:5A:3D"
    ]

    /// Parses a CoreBluetooth-style manufacturer data blob where the first two bytes are the
    /// little-endian Bluetooth SIG Company ID (`[lo, hi]`), followed by vendor payload bytes.
    public static func parseManufacturerData(_ data: Data) -> BLEAdvertisementHint? {
        guard data.count >= 2 else { return nil }
        let bytes = [UInt8](data)
        let companyID = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        let payload = Data(bytes.dropFirst(2))
        return parse(companyID: companyID, payload: payload)
    }

    /// Parses vendor manufacturer payload bytes (excluding the 2-byte Company ID prefix).
    public static func parse(companyID: UInt16, payload: Data) -> BLEAdvertisementHint? {
        switch companyID {
        case CompanyID.nothingCustom:
            return parseNothingManufacturerData(payload)
        case CompanyID.samsung:
            return parseSamsungManufacturerData(payload)
        case CompanyID.jblHarman:
            return parseJBLClassicBroadcast(payload)
        case CompanyID.bose:
            return parseBoseManufacturerData(payload)
        case CompanyID.sonova, CompanyID.sennheiser:
            // Un-decrypted brand hint only: `0x0BA3` is shared across Sonova brands and the 16-byte
            // AES-128-CBC MAC block is not decrypted in Stage 0; `0x0495` has no parsed payload here.
            return BLEAdvertisementHint(brand: .sennheiser, confidence: .experimental)
        default:
            return nil
        }
    }

    /// Parses Google Fast Pair (`0xFE2C`) 3-byte discoverable model ID service data.
    public static func parseFastPairServiceData(_ data: Data) -> BLEAdvertisementHint? {
        guard data.count == 3 else { return nil }
        let modelID = data.map { String(format: "%02X", $0) }.joined()
        return BLEAdvertisementHint(
            brand: .unknown,
            isPairingMode: true,
            fastPairModelID: modelID,
            confidence: .protocolKnown
        )
    }

    // MARK: - Nothing (`0xFFFF`) — docs/re/nothing.md Section E

    /// Nothing X (`DeviceParser.parseDeviceAddressFromManufactureData`):
    /// Manufacturer ID `0xFFFF` (>= 6 bytes) encodes the Classic BR/EDR MAC in its last 6 bytes.
    /// Because `0xFFFF` is the generic SIG test company ID, confidence is `.experimental` unless
    /// the trailing MAC matches a documented Nothing/CMF OUI prefix (`docs/re/nothing.md` Section E).
    public static func parseNothingManufacturerData(_ payload: Data) -> BLEAdvertisementHint? {
        guard payload.count >= 6 else { return nil }
        let tail = [UInt8](payload.suffix(6))
        let mac = formatMAC(tail)
        let oui = String(mac.prefix(8))
        let isKnownNothingOUI = nothingOUIPrefixes.contains(oui)
        return BLEAdvertisementHint(
            brand: .nothing,
            classicMACHint: mac,
            confidence: isKnownNothingOUI ? .protocolKnown : .experimental
        )
    }

    // MARK: - Samsung (`0x0075`) Type-3 — docs/re/samsung.md Sections B & E

    /// Samsung `SamsungMFConverter.convertLEtoBR`:
    /// `br[i] = ble[i] XOR key[5 - i]` for `i in 0..<6` (Confirmed).
    public static func unmaskSamsungMAC(bleMAC: [UInt8], key: [UInt8]) -> [UInt8]? {
        guard bleMAC.count == 6, key.count == 6 else { return nil }
        var br = [UInt8](repeating: 0, count: 6)
        for i in 0..<6 {
            br[i] = bleMAC[i] ^ key[5 - i]
        }
        return br
    }

    /// Parses Samsung `MANUFACTURER_TYPE_SS_LE` (Type 3) payload (bytes after `0x75 0x00`).
    /// Synthetic `SamsungMFFormat` offset `raw[k]` maps to `p[k - 4]`:
    /// `p[1] == 0x09 && p[3] == 0x02` identifies Type 3; `p[4]` is `mFeatures`; sections start at `p[5]`.
    public static func parseSamsungManufacturerData(_ payload: Data, bleMAC: [UInt8]? = nil) -> BLEAdvertisementHint? {
        let p = [UInt8](payload)
        guard p.count >= 5, p[1] == 0x09, p[3] == 0x02 else { return nil }
        let features = p[4]
        var pos = 5

        if (features & 0x01) != 0 { pos += 1 }
        if (features & 0x02) != 0 { pos += 2 }
        if (features & 0x04) != 0 { pos += 6 }
        if (features & 0x08) != 0 { pos += 18 }

        var deviceIDHex: String?
        var isBuds: Bool?
        var obfuscatedKey: Data?
        var unmaskedMAC: String?

        if (features & 0x10) != 0, pos < p.count {
            let sectionLen = Int(p[pos])
            let end = pos + 1 + sectionLen
            if end <= p.count, sectionLen >= 4 {
                let d0 = p[pos + 1]
                let d1 = p[pos + 2]
                deviceIDHex = String(format: "%02X%02X", d0, d1)
                isBuds = (d0 >= 0x01 && d0 <= 0x03)

                let assoc = p[pos + 4]
                if (assoc & 0x08) != 0 {
                    let skip = ((assoc & 0x01) != 0 ? 2 : 0)
                        + ((assoc & 0x02) != 0 ? 6 : 0)
                        + ((assoc & 0x04) != 0 ? 9 : 0)
                    let keyStart = pos + 5 + skip
                    if keyStart + 6 <= end {
                        let keyBytes = Array(p[keyStart..<(keyStart + 6)])
                        obfuscatedKey = Data(keyBytes)
                        if let bleMAC, let br = unmaskSamsungMAC(bleMAC: bleMAC, key: keyBytes) {
                            unmaskedMAC = formatMAC(br)
                        }
                    }
                }
            }
        }

        return BLEAdvertisementHint(
            brand: .samsung,
            productID: deviceIDHex,
            classicMACHint: unmaskedMAC,
            obfuscatedMACKey: obfuscatedKey,
            isBudsDevice: isBuds,
            confidence: .protocolKnown
        )
    }

    // MARK: - JBL (`0x0ECB` / `0xFDDF`) — docs/re/jbl.md Section E

    /// JBL Classic / Smart Case 8-byte broadcast (`Lqi/f$d;->onScanResult`):
    /// `[0..1]` PID (u16LE), `[2..7]` 6-byte Classic/Case MAC address.
    public static func parseJBLClassicBroadcast(_ payload: Data) -> BLEAdvertisementHint? {
        let b = [UInt8](payload)
        guard b.count == 8 else { return nil }
        let pid = UInt16(b[0]) | (UInt16(b[1]) << 8)
        let mac = formatMAC(Array(b[2..<8]))
        return BLEAdvertisementHint(
            brand: .jbl,
            productID: String(format: "%04X", pid),
            classicMACHint: mac,
            confidence: .protocolKnown
        )
    }

    // MARK: - Bose (`0x009E` / `0xFEBE`) — docs/re/bose.md Section E

    /// Parses Bose BMAP 1.1.0 Charging Case Battery (`raw[0] == 0x04`) and BMAP 1.0.4 (`raw[0] in 0x00...0x01`).
    public static func parseBoseManufacturerData(_ payload: Data) -> BLEAdvertisementHint? {
        let b = [UInt8](payload)
        guard b.count >= 4 else { return nil }

        // BMAP 1.1.0 Charging Case Battery Popup (docs/re/bose.md Section E #2)
        if b[0] == 0x04, b.count >= 6 {
            let pid = String(format: "0x%02X", b[1])
            let flags = b[2]
            let caseCharging = (flags & 0x80) != 0
            let casePct = b[3] <= 100 ? Int(b[3]) : nil
            let leftPct = b[4] <= 100 ? Int(b[4]) : nil
            let rightPct = b[5] <= 100 ? Int(b[5]) : nil
            let battery = BatterySnapshot(
                left: leftPct,
                right: rightPct,
                caseLevel: casePct,
                isCaseCharging: caseCharging
            )
            return BLEAdvertisementHint(
                brand: .bose,
                productID: pid,
                batteryHint: battery.isEmpty ? nil : battery,
                confidence: .protocolKnown
            )
        }

        // BMAP 1.0.4 (docs/re/bose.md Section E #1)
        if b[0] == 0x00 || b[0] == 0x01 {
            let pid = String(format: "0x%02X", b[1])
            let pairing = (b[2] & 0x80) != 0
            return BLEAdvertisementHint(
                brand: .bose,
                productID: pid,
                isPairingMode: pairing,
                confidence: .protocolKnown
            )
        }

        return BLEAdvertisementHint(brand: .bose, confidence: .experimental)
    }

    // MARK: - Correlation Hint Helper

    /// Attempts to correlate a BLE advertisement hint to a Classic-paired `DeviceIdentity`.
    ///
    /// Order of precedence:
    /// 1. Exact Classic MAC hint match (normalized, case-insensitive).
    /// 2. Unique case-insensitive local-name match (only when exactly one Classic device matches).
    /// Never matches by BLE peripheral UUID/RPA alone.
    public static func correlate(
        hint: BLEAdvertisementHint?,
        localName: String?,
        against classicDevices: [DeviceIdentity]
    ) -> DeviceIdentity? {
        if let macHint = hint?.classicMACHint {
            let normalizedHint = normalizeMAC(macHint)
            if !normalizedHint.isEmpty,
               let match = classicDevices.first(where: {
                   guard let addr = $0.bluetoothAddress else { return false }
                   return normalizeMAC(addr) == normalizedHint
               }) {
                return match
            }
        }

        if let name = localName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let lower = name.lowercased()
            let matches = classicDevices.filter { $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower }
            if matches.count == 1 {
                return matches[0]
            }
        }

        return nil
    }

    // MARK: - Formatting

    public static func formatMAC(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    public static func normalizeMAC(_ address: String) -> String {
        address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
            .uppercased()
    }
}
