import Foundation

/// Safety guard for JBL Harman Protocol 4 (`0xDD00`) and Protocol 3 (`0xAA`) commands (`docs/re/jbl.md` Risks).
/// Blocks factory reset (`0x00FF`, feature `0x000F`, P3 `AA 95`), manual power-off (`0x0011`, P3 `AA 97`),
/// and all OTA commands (`0x0101..0x0104`, feature `0x1F00`).
public enum JBLSafetyGuard {
    public static let blockedP4HeaderCommands: Set<UInt16> = [
        0x00FF, // RESET_TO_FACTORY_00FF
        0x0101, // START_OTA
        0x0102, // SEND_OTA_DATA
        0x0103, // STOP_OTA
        0x0104, // OTA_NOTIFICATION
    ]

    public static let blockedP4Features: Set<UInt16> = [
        0x0007, // HostNameCRC — blocked by jbl-control; unverified on our side
        0x000F, // FactoryReset
        0x0011, // ManualPowerOff
        0x0032, // TextMessageNotificationRemoveAll — blocked by jbl-control; unverified on our side
        0x0033, // HostBleAddress — blocked by jbl-control; unverified on our side
        0x003E, // AuthenticateDevice — blocked by jbl-control; unverified on our side
        0x004A, // AdvancedAuthenticateDevice — blocked by jbl-control; unverified on our side
        0x004B, // AuthenticateDevice — blocked by jbl-control; unverified on our side
        0x0BA4, // OperatePairedBTDevice — blocked by jbl-control; unverified on our side
        0x1E84, // SafeListeningPinCode — sets an undoable lock; blocked by jbl-control; unverified on our side
        0x1F00, // LaunchOTAMode
    ]

    public static let blockedP3Commands: Set<UInt8> = [
        0x95, // FactoryResetCmd
        0x97, // ShutdownCmd
    ]

    public static func isBlockedP4(commandID: UInt16, featureIDs: [UInt16] = []) -> Bool {
        if blockedP4HeaderCommands.contains(commandID) { return true }
        return featureIDs.contains { blockedP4Features.contains($0) }
    }

    public static func isBlockedP3(commandID: UInt8) -> Bool {
        blockedP3Commands.contains(commandID)
    }

    public static func assertAllowedP4(commandID: UInt16, featureIDs: [UInt16] = []) throws {
        if isBlockedP4(commandID: commandID, featureIDs: featureIDs) {
            throw DriverError.deviceRejected(
                String(format: "Blocked unsafe JBL Protocol 4 command 0x%04X", commandID)
            )
        }
    }

    public static func assertAllowedP3(commandID: UInt8) throws {
        if isBlockedP3(commandID: commandID) {
            throw DriverError.deviceRejected(
                String(format: "Blocked unsafe JBL Protocol 3 command 0xAA %02X", commandID)
            )
        }
    }
}

/// JBL Harman Protocol 4 (`0xDD00` TLV) & Protocol 3 (`0xAA`) codec (`docs/re/jbl.md`).
public enum JBLHarmanCodec {
    public static let bleEndpoint = BLEEndpointDescriptor(
        serviceUUID: "65786365-6C70-6F69-6E74-2E636F6D0000",
        writeCharacteristicUUID: "65786365-6C70-6F69-6E74-2E636F6D0002",
        notifyCharacteristicUUID: "65786365-6C70-6F69-6E74-2E636F6D0001"
    )
    public static let sppServiceUUID = "00001101-0000-1000-8000-00805F9B34FB"

    public enum HeaderCmd {
        public static let getDeviceInfo: UInt16 = 0x0001
        public static let setDeviceInfo: UInt16 = 0x0002
        public static let notificationToApp: UInt16 = 0x0003
    }

    public enum Feature {
        public static let unsupportedFeatureIDList: UInt16 = 0x0000
        public static let deviceName: UInt16 = 0x0006
        public static let firmwareVersion: UInt16 = 0x000C
        public static let leftBattery: UInt16 = 0x000D
        public static let rightBattery: UInt16 = 0x000E
        public static let autoPowerOff: UInt16 = 0x0012
        public static let anc: UInt16 = 0x0018
        public static let ambientAware: UInt16 = 0x0019
        public static let talkThru: UInt16 = 0x001A
        public static let adaptiveAnc: UInt16 = 0x001B
        public static let spatialSoundMode: UInt16 = 0x0021
        public static let sidetone: UInt16 = 0x0023
        public static let maxVolumeLimit: UInt16 = 0x0025
        public static let hiResLDAC: UInt16 = 0x0028
        public static let autoPlayPause: UInt16 = 0x002A
        public static let smartTalk: UInt16 = 0x002B
        public static let pairedBTDevices: UInt16 = 0x0BA3
        public static let operatePairedBTDevice: UInt16 = 0x0BA4
        public static let eqQuery: UInt16 = 0x0E01
        public static let eqInfo: UInt16 = 0x0E02
        public static let inEarStatus: UInt16 = 0x1002
        public static let findMyBuds: UInt16 = 0x100A
        public static let smartSwitch: UInt16 = 0x100F
        public static let caseBattery: UInt16 = 0x1F03
    }

    /// Confirmed from `General4Control` (`docs/re/jbl.md`): 0=Disconnect, 1=Connect, 2=Delete.
    public enum MultipointOp: UInt8, Sendable {
        case disconnect = 0x00
        case connect = 0x01
        case delete = 0x02
    }

    public struct TLV: Equatable, Sendable {
        public let featureID: UInt16
        public let value: [UInt8]

        public init(featureID: UInt16, value: [UInt8]) {
            self.featureID = featureID
            self.value = value
        }
    }

    public struct P4Message: Equatable, Sendable {
        public let identifier: UInt16
        public let commandID: UInt16
        public let statusCode: UInt16?
        public let tlvs: [TLV]

        public init(identifier: UInt16 = 0xDD00, commandID: UInt16, statusCode: UInt16? = nil, tlvs: [TLV] = []) {
            self.identifier = identifier
            self.commandID = commandID
            self.statusCode = statusCode
            self.tlvs = tlvs
        }
    }

    // MARK: - Protocol 4 Encoding

    public static func encodeP4Get(featureIDs: [UInt16], identifier: UInt16 = 0xDD00) -> [Data] {
        var payload: [UInt8] = []
        for id in featureIDs {
            payload.append(UInt8(id & 0xFF))
            payload.append(UInt8(id >> 8))
        }
        return chunkP4(identifier: identifier, commandID: HeaderCmd.getDeviceInfo, payload: payload)
    }

    public static func encodeP4Set(tlvs: [TLV], identifier: UInt16 = 0xDD00) -> [Data] {
        var payload: [UInt8] = []
        for tlv in tlvs {
            payload.append(UInt8(tlv.featureID & 0xFF))
            payload.append(UInt8(tlv.featureID >> 8))
            payload.append(UInt8(tlv.value.count & 0xFF))
            payload.append(UInt8(tlv.value.count >> 8))
            payload.append(contentsOf: tlv.value)
        }
        return chunkP4(identifier: identifier, commandID: HeaderCmd.setDeviceInfo, payload: payload)
    }

    public static func chunkP4(
        identifier: UInt16 = 0xDD00,
        commandID: UInt16,
        payload: [UInt8],
        maxChunkPayload: Int = 497
    ) -> [Data] {
        if payload.isEmpty {
            return [buildFrame(identifier: identifier, commandID: commandID, count: 1, index: 0, payload: [])]
        }
        var chunks: [[UInt8]] = []
        var offset = 0
        while offset < payload.count {
            let end = min(payload.count, offset + maxChunkPayload)
            chunks.append(Array(payload[offset..<end]))
            offset = end
        }
        let total = UInt8(chunks.count)
        return chunks.enumerated().map { idx, chunk in
            buildFrame(identifier: identifier, commandID: commandID, count: total, index: UInt8(idx), payload: chunk)
        }
    }

    public static func buildFrame(
        identifier: UInt16,
        commandID: UInt16,
        count: UInt8,
        index: UInt8,
        payload: [UInt8]
    ) -> Data {
        var out: [UInt8] = [
            UInt8(identifier & 0xFF), UInt8(identifier >> 8),
            UInt8(commandID & 0xFF), UInt8(commandID >> 8),
            count, index,
            UInt8(payload.count & 0xFF), UInt8(payload.count >> 8),
        ]
        out.append(contentsOf: payload)
        return Data(out)
    }

    public static func parseTLVs(_ bytes: [UInt8]) -> [TLV] {
        var result: [TLV] = []
        var idx = 0
        while idx + 4 <= bytes.count {
            let fid = UInt16(bytes[idx]) | (UInt16(bytes[idx + 1]) << 8)
            let len = Int(UInt16(bytes[idx + 2]) | (UInt16(bytes[idx + 3]) << 8))
            idx += 4
            guard idx + len <= bytes.count else { break }
            result.append(TLV(featureID: fid, value: Array(bytes[idx..<(idx + len)])))
            idx += len
        }
        return result
    }

    // MARK: - Protocol 4 Feature Decoders/Encoders

    public static func parseUnsupportedIDs(_ value: [UInt8]) -> Set<UInt16> {
        var ids: Set<UInt16> = []
        var idx = 0
        while idx + 1 < value.count {
            ids.insert(UInt16(value[idx]) | (UInt16(value[idx + 1]) << 8))
            idx += 2
        }
        return ids
    }

    public static func parseBatteryByte(_ byte: UInt8) -> (percent: Int, charging: Bool)? {
        let pct = Int(byte & 0x7F)
        guard pct <= 100 else { return nil }
        return (pct, (byte & 0x80) != 0)
    }

    public static func encodeStatusLevel1(enabled: Bool, level: Int) -> [UInt8] {
        [(enabled ? 0x80 : 0x00) | UInt8(min(127, max(0, level)))]
    }

    public static func parseStatusLevel1(_ value: [UInt8]) -> (enabled: Bool, level: Int)? {
        guard let b = value.first else { return nil }
        return ((b & 0x80) != 0, Int(b & 0x7F))
    }

    public static func encodeStatusLevel2(enabled: Bool, value: Int) -> [UInt8] {
        let v = UInt16(min(0x7FFF, max(0, value))) | (enabled ? 0x8000 : 0)
        return [UInt8(v & 0xFF), UInt8(v >> 8)]
    }

    public static func parseStatusLevel2(_ value: [UInt8]) -> (enabled: Bool, value: Int)? {
        guard value.count >= 2 else { return nil }
        let raw = UInt16(value[0]) | (UInt16(value[1]) << 8)
        return ((raw & 0x8000) != 0, Int(raw & 0x7FFF))
    }

    public static func parseVersionString(_ value: [UInt8]) -> String? {
        guard !value.isEmpty, value.contains(where: { $0 != 0 }) else { return nil }
        return value.map { String(format: "%02X", $0) }.joined(separator: ".")
    }

    // MARK: - Protocol 4 Parametric EQ (`0x0E02`) — `freq` BEFORE `gain`!
    // Category trap confirmed in `docs/re/jbl.md`: wire Custom EQ `0xC1` <-> app `0xE6`.

    public struct P4EQInfo: Equatable, Sendable {
        public let category: UInt8
        public let active: Bool
        public let calibration: Float
        public let sampleRate: UInt32
        public let leftTotalGain: Float
        public let rightTotalGain: Float
        public let bands: [PEQBand]
        public let name: String
    }

    public static let customEQWireCategory: UInt8 = 0xC1
    public static let customEQAppCategory: UInt8 = 0xE6

    public static func mapWireEQCategoryToApp(_ wire: UInt8) -> UInt8 {
        wire == customEQWireCategory ? customEQAppCategory : wire
    }

    public static func mapAppEQCategoryToWire(_ app: UInt8) -> UInt8 {
        app == customEQAppCategory ? customEQWireCategory : app
    }

    public static func parseP4EQInfo(_ value: [UInt8]) -> P4EQInfo? {
        guard value.count >= 19 else { return nil }
        let category = mapWireEQCategoryToApp(value[0])
        let active = value[1] != 0
        let count = Int(value[2])
        guard value.count >= 19 + count * 13 else { return nil }
        let calib = readF32LE(value, at: 3)
        let sr = readU32LE(value, at: 7)
        let lGain = readF32LE(value, at: 11)
        let rGain = readF32LE(value, at: 15)
        var bands: [PEQBand] = []
        for i in 0..<count {
            let base = 19 + i * 13
            let filter = mapFilterType(value[base])
            let freq = Double(readF32LE(value, at: base + 1))
            let gain = Double(readF32LE(value, at: base + 5))
            let q = Double(readF32LE(value, at: base + 9))
            guard freq.isFinite, gain.isFinite, q.isFinite else { return nil }
            bands.append(PEQBand(filterType: filter, frequencyHz: freq, gainDb: gain, qFactor: q))
        }
        let nameStart = 19 + count * 13
        let name = nameStart < value.count
            ? (String(bytes: value[nameStart...], encoding: .utf8) ?? "")
            : ""
        return P4EQInfo(
            category: category, active: active, calibration: calib, sampleRate: sr,
            leftTotalGain: lGain, rightTotalGain: rGain, bands: bands, name: name
        )
    }

    public static func encodeP4EQInfo(_ info: P4EQInfo) throws -> [UInt8] {
        var out: [UInt8] = [
            mapAppEQCategoryToWire(info.category),
            info.active ? 0x01 : 0x00,
            UInt8(info.bands.count),
        ]
        appendF32LE(info.calibration, to: &out)
        appendU32LE(info.sampleRate, to: &out)
        appendF32LE(info.leftTotalGain, to: &out)
        appendF32LE(info.rightTotalGain, to: &out)
        for band in info.bands {
            guard band.frequencyHz.isFinite, band.gainDb.isFinite, band.qFactor.isFinite else {
                throw DriverError.malformedResponse("non-finite JBL P4 EQ float")
            }
            out.append(wireFilterType(band.filterType))
            // P4 order: [type, freq, gain, Q]
            appendF32LE(Float(min(20000.0, max(20.0, band.frequencyHz))), to: &out)
            // jbl.json gain range is ±6 dB (verified by jbl-control on Wave Buds 2 fw 2.7.0).
            // Always clamped to ±6, the narrowest range in jbl.json. Unverified on our side.
            appendF32LE(Float(min(6.0, max(-6.0, band.gainDb))), to: &out)
            appendF32LE(Float(min(20.0, max(0.1, band.qFactor))), to: &out)
        }
        if !info.name.isEmpty {
            out.append(contentsOf: info.name.utf8)
        }
        return out
    }

    // MARK: - Protocol 3 Parametric EQ (`AA 41` / `AA A2`) — `gain` BEFORE `freq` + `Q:u8`!
    // Confirmed from `EQCmd.sendCmd` (`classes3.dex`):
    //   16B header + N × 10B [type:u8, gain:f32LE, freq:f32LE, Q:u8 (Q*10 when subSetCmd10=0x03)].

    public static func encodeP3EQPayload(
        category: UInt8,
        calibration: Float = 0,
        sampleRate: UInt8 = 0,
        leftGain: Float = 0,
        rightGain: Float = 0,
        bands: [PEQBand],
        scaleQBy10: Bool = true
    ) throws -> [UInt8] {
        var out: [UInt8] = [scaleQBy10 ? 0x03 : 0x00, category]
        appendF32LE(calibration, to: &out)
        out.append(sampleRate)
        appendF32LE(leftGain, to: &out)
        appendF32LE(rightGain, to: &out)
        out.append(UInt8(bands.count))
        for band in bands {
            guard band.frequencyHz.isFinite, band.gainDb.isFinite, band.qFactor.isFinite else {
                throw DriverError.malformedResponse("non-finite JBL P3 EQ float")
            }
            out.append(wireFilterType(band.filterType))
            // P3 order: [type, gain, freq, Q:u8] — OPPOSITE of P4!
            // jbl.json gain range is ±6 dB (verified by jbl-control on Wave Buds 2 fw 2.7.0).
            // Always clamped to ±6, the narrowest range in jbl.json. Unverified on our side.
            appendF32LE(Float(min(6.0, max(-6.0, band.gainDb))), to: &out)
            appendF32LE(Float(min(20000.0, max(20.0, band.frequencyHz))), to: &out)
            let qScaled = scaleQBy10 ? (band.qFactor * 10.0) : band.qFactor
            out.append(UInt8(min(255, max(1, Int(qScaled)))))
        }
        return out
    }

    // MARK: - Protocol 4 Gestures (`0x0F00..0x0F0D`)

    public static let p4GestureMap: [(featureID: UInt16, side: ControlSide, input: ControlInput, gesture: ControlGesture)] = [
        (0x0F04, .left, .touchSurface, .singleTap),
        (0x0F05, .left, .touchSurface, .doubleTap),
        (0x0F06, .left, .touchSurface, .tripleTap),
        (0x0F0A, .left, .touchSurface, .hold),
        (0x0F07, .right, .touchSurface, .singleTap),
        (0x0F08, .right, .touchSurface, .doubleTap),
        (0x0F09, .right, .touchSurface, .tripleTap),
        (0x0F0C, .right, .touchSurface, .hold),
    ]

    public static func mapGestureAction(_ byte: UInt8) -> ButtonAction {
        switch byte {
        case 0x00: .none
        case 0x01: .volumeUp
        case 0x02: .volumeDown
        case 0x03, 0x04: .ambientSoundControl
        case 0x05: .nextTrack
        case 0x06: .previousTrack
        case 0x07, 0x09, 0x0B, 0xC3: .noiseControlCycle
        case 0x08, 0x0A: .playPause
        case 0xA1: .voiceAssistant
        case 0xC0: .muteMicrophone
        default: .custom(id: String(format: "0x%02X", byte), title: "JBL Action 0x\(String(format: "%02X", byte))")
        }
    }

    public static func wireGestureAction(_ action: ButtonAction) -> UInt8? {
        switch action {
        case .none: return 0x00
        case .volumeUp: return 0x01
        case .volumeDown: return 0x02
        case .ambientSoundControl: return 0x03
        case .nextTrack: return 0x05
        case .previousTrack: return 0x06
        case .playPause: return 0x08
        case .noiseControlCycle: return 0x09
        case .voiceAssistant: return 0xA1
        case .muteMicrophone: return 0xC0
        case .custom(let id, _):
            if id.lowercased().hasPrefix("0x") { return UInt8(id.dropFirst(2), radix: 16) }
            return UInt8(id)
        default: return nil
        }
    }

    // MARK: - Protocol 4 Multipoint (`0x0BA3` & `0x0BA4`)

    public static func parsePairedDevices(_ value: [UInt8]) -> [MultipointDevice] {
        var devices: [MultipointDevice] = []
        var idx = 0
        while idx + 39 <= value.count {
            let mac = value[idx..<(idx + 6)].map { String(format: "%02X", $0) }.joined(separator: ":")
            let nameSlice = value[(idx + 6)..<(idx + 38)].prefix(while: { $0 != 0 })
            let name = String(bytes: nameSlice, encoding: .utf8) ?? mac
            let flags = value[idx + 38]
            devices.append(MultipointDevice(
                id: mac,
                name: name.isEmpty ? mac : name,
                connected: (flags & 0x80) != 0,
                isCurrentSource: (flags & 0x40) != 0
            ))
            idx += 39
        }
        return devices
    }

    public static func encodeOperatePairedDevice(mac: String, op: MultipointOp) -> [UInt8]? {
        guard let macBytes = NothingProtocol.parseMAC(mac) else { return nil }
        return macBytes + [op.rawValue]
    }

    // MARK: - Helpers

    private static func mapFilterType(_ byte: UInt8) -> PEQFilterType {
        switch byte {
        case 0: .lowShelf
        case 1: .peaking
        case 2: .highShelf
        case 3: .lowPass
        case 4: .highPass
        default: .peaking
        }
    }

    private static func wireFilterType(_ type: PEQFilterType) -> UInt8 {
        switch type {
        case .lowShelf: 0
        case .peaking: 1
        case .highShelf: 2
        case .lowPass: 3
        case .highPass: 4
        }
    }

    private static func readU32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func appendU32LE(_ value: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 24) & 0xFF))
    }

    private static func readF32LE(_ bytes: [UInt8], at offset: Int) -> Float {
        Float(bitPattern: readU32LE(bytes, at: offset))
    }

    private static func appendF32LE(_ value: Float, to out: inout [UInt8]) {
        appendU32LE(value.bitPattern, to: &out)
    }
}

/// Reassembles single- and multi-packet JBL Protocol 4 (`0xDD00`/`0xDD01`) frames.
public struct JBLP4Reassembler: Sendable {
    private var fragments: [UInt32: [UInt8: [UInt8]]] = [:]

    public init() {}

    public mutating func reset() { fragments.removeAll() }

    public mutating func feed(_ frameData: Data) -> [JBLHarmanCodec.P4Message] {
        let bytes = [UInt8](frameData)
        guard bytes.count >= 8 else { return [] }
        let identifier = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        guard identifier == 0xDD00 || identifier == 0xDD01 else { return [] }
        let commandID = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
        let packetCount = bytes[4]
        let packetIndex = bytes[5]
        let payloadSize = Int(UInt16(bytes[6]) | (UInt16(bytes[7]) << 8))
        guard packetCount >= 1, packetIndex < packetCount, bytes.count == 8 + payloadSize else { return [] }

        let payload = Array(bytes[8...])
        let key = (UInt32(identifier) << 16) | UInt32(commandID)
        var bucket = fragments[key] ?? [:]
        bucket[packetIndex] = payload
        if bucket.count < Int(packetCount) {
            fragments[key] = bucket
            return []
        }
        fragments.removeValue(forKey: key)
        var combined: [UInt8] = []
        for idx in 0..<packetCount {
            guard let part = bucket[idx] else { return [] }
            combined.append(contentsOf: part)
        }
        // Replies (`0x0001`, `0x0002`) and notifications (`0x0003`) start with `statusCode: u16LE`.
        guard combined.count >= 2 else {
            return [JBLHarmanCodec.P4Message(identifier: identifier, commandID: commandID, statusCode: nil, tlvs: [])]
        }
        let status = UInt16(combined[0]) | (UInt16(combined[1]) << 8)
        if commandID == JBLHarmanCodec.HeaderCmd.setDeviceInfo || status != 0 {
            return [JBLHarmanCodec.P4Message(identifier: identifier, commandID: commandID, statusCode: status, tlvs: [])]
        }
        let tlvs = JBLHarmanCodec.parseTLVs(Array(combined[2...]))
        return [JBLHarmanCodec.P4Message(identifier: identifier, commandID: commandID, statusCode: status, tlvs: tlvs)]
    }
}
