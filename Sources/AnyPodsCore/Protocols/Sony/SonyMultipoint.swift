import Foundation

/// Sony MDR v2 Multipoint (`[T2] PERI_*` `30..3F` in frame dataType `0x0E`, plus `[T1]` General Setting `D0/D6/D8`).
/// Reference: `docs/re/sony.md` Section C.4.
///
/// SAFETY: Every `PERI_*` command is statically typed as `SonyCommand<SonyTable2>` (`frameType = 0x0E`).
/// It is impossible at compile time to send `30..3F` in a Table 1 (`0x0C`) frame (where `30..3F` is firmware update).
public enum SonyMultipoint {
    public static let typeClassic: UInt8 = 0x00
    public static let typeSourceSwitch: UInt8 = 0x01
    public static let typeClassicWithCoD: UInt8 = 0x02
    public static let typeMusicHandover: UInt8 = 0x03

    public enum ConnectivityAction: UInt8, Sendable {
        case disconnect = 0x00
        case connect = 0x01
        case unpair = 0x02
    }

    public struct Capability: Equatable, Sendable {
        public let inquiredType: UInt8
        public let maxPaired: Int
        public let maxConnected: Int
        public let btModeCapability: UInt8
    }

    public struct DeviceListSnapshot: Equatable, Sendable {
        public let devices: [MultipointDevice]
        public let playbackIndex: UInt8
    }

    // MARK: - Table 2 Command Builders (`0x0E` ONLY)

    public static func getCapability(type: UInt8 = typeClassicWithCoD) -> SonyCommand<SonyTable2> {
        SonyCommand([0x30, type])
    }

    public static func getDeviceList(type: UInt8 = typeClassicWithCoD) -> SonyCommand<SonyTable2> {
        SonyCommand([0x36, type])
    }

    /// Connect, disconnect, or unpair a paired host: `[T2] 3C <00|02> <action> <macAscii17>` (20 bytes).
    public static func setConnectivity(
        type: UInt8 = typeClassicWithCoD,
        action: ConnectivityAction,
        macAddress: String
    ) -> SonyCommand<SonyTable2>? {
        guard let macBytes = encodeAsciiMAC(macAddress) else { return nil }
        return SonyCommand([0x3C, type, action.rawValue] + macBytes)
    }

    /// Switch active audio playback source: `[T2] 3C 01 <macAscii17>` (19 bytes).
    public static func switchSource(macAddress: String) -> SonyCommand<SonyTable2>? {
        guard let macBytes = encodeAsciiMAC(macAddress) else { return nil }
        return SonyCommand([0x3C, typeSourceSwitch] + macBytes)
    }

    /// Reads Source Switch (`0x01`) or Music Handover (`0x03`) toggle on Table 2.
    public static func getToggle(type: UInt8) -> SonyCommand<SonyTable2> {
        SonyCommand([0x36, type])
    }

    /// Sets Source Switch (`0x01`) or Music Handover (`0x03`) toggle on Table 2 using `SonyBool`.
    public static func setToggle(type: UInt8, enabled: Bool) -> SonyCommand<SonyTable2> {
        SonyCommand([0x38, type, SonyBool.encode(enabled)])
    }

    // MARK: - Table 1 General Setting Builders (`D0/D6/D8`, slots `D1..D4`)

    public static func getGeneralSettingInfo(slot: UInt8) -> SonyCommand<SonyTable1> {
        SonyCommand([0xD0, slot])
    }

    public static func getGeneralSetting(slot: UInt8) -> SonyCommand<SonyTable1> {
        SonyCommand([0xD6, slot])
    }

    public static func setGeneralSettingBool(slot: UInt8, enabled: Bool) -> SonyCommand<SonyTable1> {
        SonyCommand([0xD8, slot, 0x00, SonyBool.encode(enabled)])
    }

    // MARK: - Parsers

    /// Parses `[T2] 31 <00|02> <maxPaired> <maxConnected> <btModeCap>`.
    public static func parseCapability(_ p: [UInt8]) -> Capability? {
        guard p.count >= 5, p[0] == 0x31, (p[1] == typeClassic || p[1] == typeClassicWithCoD) else { return nil }
        return Capability(
            inquiredType: p[1],
            maxPaired: Int(p[2]),
            maxConnected: Int(p[3]),
            btModeCapability: p[4]
        )
    }

    /// Parses `[T2] 37/39 <00|02> <cnt> [ <macAscii17> <connOrder:u8> (<btCoD:u24> if 02) <nameLen:u8> <utf8Name> ]×cnt <playbackIdx:u8>`.
    public static func parseDeviceList(_ p: [UInt8]) -> DeviceListSnapshot? {
        guard p.count >= 4, (p[0] == 0x37 || p[0] == 0x39),
              (p[1] == typeClassic || p[1] == typeClassicWithCoD) else { return nil }
        let includesCoD = p[1] == typeClassicWithCoD
        let count = Int(p[2])
        var i = 3

        struct RawEntry {
            let mac: String
            let connOrder: UInt8
            let name: String
        }
        var rawEntries: [RawEntry] = []

        for _ in 0..<count {
            let fixedSize = 17 + 1 + (includesCoD ? 3 : 0) + 1
            guard i + fixedSize <= p.count else { return nil }
            let mac = String(decoding: p[i..<(i + 17)], as: UTF8.self).uppercased()
            i += 17
            let connOrder = p[i]
            i += 1
            if includesCoD { i += 3 }
            let nameLen = Int(p[i])
            i += 1
            guard i + nameLen <= p.count else { return nil }
            let name = String(decoding: p[i..<(i + nameLen)], as: UTF8.self)
            i += nameLen
            rawEntries.append(RawEntry(mac: mac, connOrder: connOrder, name: name))
        }

        guard i < p.count else { return nil }
        let playbackIdx = p[i]

        let devices: [MultipointDevice] = rawEntries.enumerated().map { idx, entry in
            let isConnected = entry.connOrder > 0
            // playbackIdx indexes the active playback host in the list (0xFF = none playing).
            let isSource = isConnected && Int(playbackIdx) == idx
            return MultipointDevice(
                id: entry.mac,
                name: entry.name.isEmpty ? "Bluetooth Device" : entry.name,
                connected: isConnected,
                isCurrentSource: isSource
            )
        }
        return DeviceListSnapshot(devices: devices, playbackIndex: playbackIdx)
    }

    /// Parses `[T2] 3D <type> <action> <result> <macAscii17>` for connect/disconnect/unpair
    /// (types `0x00`, `0x02`), and `[T2] 3D 01 <result> <macAscii17>` for source switch
    /// (type `0x01`, unchanged layout). Returns whether the result code indicates success.
    ///
    /// SonyHeadphonesClient protocol tables, captures from WF-C700N / WF-LC900;
    /// unverified on our side. Success codes: `0x00`, `0x10`, `0x20` for the action types;
    /// `0x00` only for the source-switch type.
    public static func parseActionResult(_ p: [UInt8]) -> (type: UInt8, succeeded: Bool, resultCode: UInt8, mac: String)? {
        guard p.count >= 2, p[0] == 0x3D else { return nil }
        let type = p[1]
        if type == typeSourceSwitch {
            guard p.count >= 20 else { return nil }
            let result = p[2]
            let mac = String(decoding: p[3..<20], as: UTF8.self).uppercased()
            let succeeded = (result == 0x00)
            return (type, succeeded, result, mac)
        }
        // Connect (0x00) / Disconnect (0x02): p[2] is the connectivity action, p[3] the result,
        // p[4..<21] the 17-byte ASCII MAC.
        guard p.count >= 21 else { return nil }
        let result = p[3]
        let mac = String(decoding: p[4..<21], as: UTF8.self).uppercased()
        let succeeded = (result == 0x00 || result == 0x10 || result == 0x20)
        return (type, succeeded, result, mac)
    }

    /// Parses `[T2] 37/39 <01|03> <SonyBool>` toggle state.
    public static func parseToggle(_ p: [UInt8]) -> (type: UInt8, enabled: Bool)? {
        guard p.count >= 3, (p[0] == 0x37 || p[0] == 0x39),
              (p[1] == typeSourceSwitch || p[1] == typeMusicHandover),
              let enabled = SonyBool.decode(p[2]) else { return nil }
        return (p[1], enabled)
    }

    /// Parses `[T1] D1 <slot> ...` General Setting capability payload and checks if its UTF-8 text identifies multipoint.
    public static func parseGeneralSettingTitle(_ p: [UInt8]) -> (slot: UInt8, title: String, isMultipoint: Bool)? {
        guard p.count >= 5, p[0] == 0xD1 else { return nil }
        let slot = p[1]
        // D1 payload carries UTF-8 subject string; scan for readable UTF-8 text inside the capability reply.
        let text = String(decoding: p.dropFirst(2), as: UTF8.self)
        let lower = text.lowercased()
        let isMultipoint = lower.contains("multipoint") || lower.contains("connect to 2") || lower.contains("2 devices")
        return (slot, text, isMultipoint)
    }

    /// Parses `[T1] D7/D9 <slot> 00 <SonyBool>` boolean General Setting value.
    public static func parseGeneralSettingBool(_ p: [UInt8]) -> (slot: UInt8, enabled: Bool)? {
        guard p.count >= 4, (p[0] == 0xD7 || p[0] == 0xD9), p[2] == 0x00,
              let enabled = SonyBool.decode(p[3]) else { return nil }
        return (p[1], enabled)
    }

    // MARK: - Helpers

    /// Normalizes a MAC address string to Sony's exact 17-byte uppercase ASCII format (`"AA:BB:CC:DD:EE:FF"`).
    public static func encodeAsciiMAC(_ mac: String) -> [UInt8]? {
        let normalized = mac.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
            .uppercased()
        let bytes = Array(normalized.utf8)
        guard bytes.count == 17 else { return nil }
        for (idx, b) in bytes.enumerated() {
            if idx % 3 == 2 {
                guard b == 0x3A else { return nil } // ':'
            } else {
                let isHex = (0x30...0x39).contains(b) || (0x41...0x46).contains(b)
                guard isHex else { return nil }
            }
        }
        return bytes
    }
}
