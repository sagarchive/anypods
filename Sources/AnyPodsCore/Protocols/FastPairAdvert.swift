import Foundation

/// Google Fast Pair service data (service `0xFE2C`) as seen in BLE advertisements.
/// Layouts from Google's public Fast Pair spec ("Advertising: when discoverable / not discoverable" and
/// "Battery Notification"), and checked against real adverts captured from a realme Buds Air 5 Pro.
///
/// - Discoverable (pairing mode): exactly 3 bytes, a big-endian model id.
/// - Not discoverable: `[version/flags][account-key filter field][salt field][battery field?]`.
///   Each field starts with `0bLLLLTTTT` (length, type). Filter type 0 = show UI, 2 = hide UI (buds back in the case).
///   Battery field type 3 = show UI, 4 = hide UI, `L` values in the order left, right, case; each value is
///   `0bSVVVVVVV` (S = charging, V = 0...100, 0x7F = unknown). The battery bytes are plain: no account key is needed.
public enum FastPairAdvert: Equatable, Sendable {
    case pairingMode(modelID: UInt32)
    case accountData(showUI: Bool, battery: BatterySnapshot?)

    public static let serviceUUID = "FE2C"

    public static func parse(_ data: [UInt8]) -> FastPairAdvert? {
        if data.count == 3 {
            return .pairingMode(modelID: UInt32(data[0]) << 16 | UInt32(data[1]) << 8 | UInt32(data[2]))
        }
        guard data.count >= 4, data[0] & 0x0F == 0 else { return nil }  // version nibble, then reserved flags = 0
        var i = 1

        func field() -> (type: UInt8, body: ArraySlice<UInt8>)? {
            guard i < data.count else { return nil }
            let length = Int(data[i] >> 4), type = data[i] & 0x0F
            guard i + 1 + length <= data.count else { return nil }
            defer { i += 1 + length }
            return (type, data[(i + 1)..<(i + 1 + length)])
        }

        guard let filter = field(), filter.type == 0 || filter.type == 2,
              let salt = field(), salt.type == 1 else { return nil }
        var battery: BatterySnapshot?
        var showUI = filter.type == 0
        if let extra = field(), extra.type == 3 || extra.type == 4, extra.body.count == 3 {
            let v = Array(extra.body)
            func level(_ b: UInt8) -> Int? { b & 0x7F == 0x7F ? nil : Int(b & 0x7F) }
            battery = BatterySnapshot(
                left: level(v[0]), right: level(v[1]), caseLevel: level(v[2]),
                isLeftCharging: level(v[0]) == nil ? nil : v[0] & 0x80 != 0,
                isRightCharging: level(v[1]) == nil ? nil : v[1] & 0x80 != 0,
                isCaseCharging: level(v[2]) == nil ? nil : v[2] & 0x80 != 0
            )
            showUI = showUI && extra.type == 3
        }
        _ = salt
        return .accountData(showUI: showUI, battery: battery?.isEmpty == true ? nil : battery)
    }

    /// Google's guidance: the signal at 1 m is about the advertised TX power minus 41 dB. "Close" means about that
    /// or stronger, with `margin` dB of slack because RSSI jumps around. Without a TX power field, assume -13 dBm,
    /// which is what the realme Buds Air 5 Pro sends.
    public static func isClose(rssi: Int, txPower: Int?, margin: Int = 6) -> Bool {
        rssi < 0 && rssi >= (txPower ?? -13) - 41 - margin
    }
}
