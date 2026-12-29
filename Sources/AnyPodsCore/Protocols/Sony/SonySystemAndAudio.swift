import Foundation

/// Sony MDR v2 Wear Detection, Speak-to-Chat, Auto Power-Off, Audio (LDAC/DSEE), LR/Cradle Battery,
/// Battery Safe Mode, and Safe Listening (`docs/re/sony.md` Sections C.3, C.5, C.6).
public enum SonySystemAndAudio {

    // MARK: - Wearing Status (`[T2] F2 00 -> F3/F5 00 <status>`)

    public static let getWearingStatus = SonyCommand<SonyTable2>([0xF2, 0x00])

    public static func parseWearingStatus(_ p: [UInt8]) -> WearStatus? {
        guard p.count >= 3, (p[0] == 0xF3 || p[0] == 0xF5), p[1] == 0x00 else { return nil }
        return switch p[2] {
        case 0x00: .worn
        case 0x01: .unknown   // ILLEGAL
        case 0x02: .rightOnly // LEFT_NOT_WEAR
        case 0x03: .leftOnly  // RIGHT_NOT_WEAR
        case 0x04: .notWorn   // BOTH_NOT_WEAR
        default: nil
        }
    }

    // MARK: - Speak-to-Chat (`[T1] F6/F8 <02|0C>`)

    public static func getSpeakToChat(type: UInt8 = 0x02) -> SonyCommand<SonyTable1> {
        SonyCommand([0xF6, type])
    }

    public static func setSpeakToChat(type: UInt8 = 0x02, enabled: Bool, preview: Bool = false) -> SonyCommand<SonyTable1> {
        SonyCommand([0xF8, type, SonyBool.encode(enabled), SonyBool.encode(preview)])
    }

    public static func parseSpeakToChat(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3, (p[0] == 0xF7 || p[0] == 0xF9), (p[1] == 0x02 || p[1] == 0x0C) else { return nil }
        return SonyBool.decode(p[2])
    }

    // MARK: - Auto Power-Off (`[T1] 26/28 <04|05>`)

    public static let autoPowerOffTypeTimer: UInt8 = 0x04
    public static let autoPowerOffTypeWear: UInt8 = 0x05

    /// Documented `AutoPowerOffElements` table (`docs/re/sony.md` Section C.6).
    public static let autoPowerOffTable: [(byte: UInt8, minutes: Int?)] = [
        (0x00, 5),
        (0x04, 15),
        (0x01, 30),
        (0x02, 60),
        (0x03, 180),
        (0x11, nil), // DISABLE
    ]

    public static func getAutoPowerOff(type: UInt8 = autoPowerOffTypeTimer) -> SonyCommand<SonyTable1> {
        SonyCommand([0x26, type])
    }

    public static func setAutoPowerOff(type: UInt8 = autoPowerOffTypeTimer, minutes: Int?, lastSelectedByte: UInt8 = 0x00) -> SonyCommand<SonyTable1>? {
        guard let elem = autoPowerOffTable.first(where: { $0.minutes == minutes })?.byte else { return nil }
        let remembered = elem == 0x11 ? lastSelectedByte : elem
        return SonyCommand([0x28, type, elem, remembered])
    }

    public static func parseAutoPowerOff(_ p: [UInt8]) -> (minutes: Int?, elemByte: UInt8, lastSelectedByte: UInt8)? {
        guard p.count >= 4, (p[0] == 0x27 || p[0] == 0x29),
              (p[1] == autoPowerOffTypeTimer || p[1] == autoPowerOffTypeWear),
              let entry = autoPowerOffTable.first(where: { $0.byte == p[2] }) else { return nil }
        return (entry.minutes, p[2], p[3])
    }

    // MARK: - Battery (`[T1] 22 00 / 22 01 / 22 02`, notify `25`) & Battery Safe Mode (`26/28 0B`)

    public static let getSingleBattery = SonyCommand<SonyTable1>([0x22, 0x00])
    public static let getLRBattery = SonyCommand<SonyTable1>([0x22, 0x01])
    public static let getCradleBattery = SonyCommand<SonyTable1>([0x22, 0x02])
    public static let getBatterySafeMode = SonyCommand<SonyTable1>([0x26, 0x0B])

    public static func setBatterySafeMode(enabled: Bool, effectControl: UInt8 = 0x00) -> SonyCommand<SonyTable1> {
        SonyCommand([0x28, 0x0B, SonyBool.encode(enabled), effectControl])
    }

    public static func parseBatterySafeMode(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3, (p[0] == 0x27 || p[0] == 0x29), p[1] == 0x0B else { return nil }
        return SonyBool.decode(p[2])
    }

    /// Parses single (`sub 00`), L/R earbuds (`sub 01`), or cradle (`sub 02`) battery replies (`0x23`) and pushes (`0x25`),
    /// merging into an existing `BatterySnapshot` so L/R and cradle updates preserve one another.
    ///
    /// Sony charging byte values (SonyHeadphonesClient protocol tables, captures from WF-C700N / WF-LC900;
    /// unverified on our side):
    ///   0 = not charging, 1 = charging, 2 = unknown, 3 = charged (full, still on the cable).
    /// Only `1` counts as charging — a full battery on the cable (`3`) must not show a charging bolt.
    public static func parseBattery(_ p: [UInt8], merging existing: BatterySnapshot? = nil) -> BatterySnapshot? {
        guard p.count >= 4, (p[0] == 0x23 || p[0] == 0x25) else { return nil }
        func pct(_ byte: UInt8) -> Int? { byte <= 100 ? Int(byte) : nil }
        func charging(_ byte: UInt8) -> Bool { byte == 1 }
        switch p[1] {
        case 0x00:
            return BatterySnapshot(
                left: existing?.left,
                right: existing?.right,
                caseLevel: existing?.caseLevel,
                device: pct(p[2]),
                isCharging: charging(p[3]),
                isLeftCharging: existing?.isLeftCharging,
                isRightCharging: existing?.isRightCharging,
                isCaseCharging: existing?.isCaseCharging
            )
        case 0x01:
            guard p.count >= 6 else { return nil }
            return BatterySnapshot(
                left: pct(p[2]),
                right: pct(p[4]),
                caseLevel: existing?.caseLevel,
                device: existing?.device,
                isCharging: existing?.isCharging,
                isLeftCharging: charging(p[3]),
                isRightCharging: charging(p[5]),
                isCaseCharging: existing?.isCaseCharging
            )
        case 0x02:
            return BatterySnapshot(
                left: existing?.left,
                right: existing?.right,
                caseLevel: pct(p[2]),
                device: existing?.device,
                isCharging: existing?.isCharging,
                isLeftCharging: existing?.isLeftCharging,
                isRightCharging: existing?.isRightCharging,
                isCaseCharging: charging(p[3])
            )
        default:
            return nil
        }
    }

    // MARK: - Audio: Connection Priority (`E6/E8 00`) & DSEE Upscaling (`E6/E8 01`)

    public static let getConnectionPriority = SonyCommand<SonyTable1>([0xE6, 0x00])
    public static let getUpscaling = SonyCommand<SonyTable1>([0xE6, 0x01])

    /// `0x00` = SOUND_QUALITY_PRIOR (LDAC), `0x01` = CONNECTION_QUALITY_PRIOR. (`0x02` beta low-latency is hidden.)
    public static func setConnectionPriority(prioritizeQuality: Bool) -> SonyCommand<SonyTable1> {
        SonyCommand([0xE8, 0x00, prioritizeQuality ? 0x00 : 0x01])
    }

    public static func parseConnectionPriority(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3, (p[0] == 0xE7 || p[0] == 0xE9), p[1] == 0x00 else { return nil }
        return switch p[2] {
        case 0x00: true  // SOUND_QUALITY_PRIOR
        case 0x01: false // CONNECTION_QUALITY_PRIOR
        default: nil     // 0x02 LOW_LATENCY_PRIOR_BETA hidden
        }
    }

    /// DSEE Upscaling uses `0x00` = OFF, `0x01` = AUTO (`docs/re/sony.md` Section C.6 — distinct from `SonyBool`).
    public static func setUpscaling(enabled: Bool) -> SonyCommand<SonyTable1> {
        SonyCommand([0xE8, 0x01, enabled ? 0x01 : 0x00])
    }

    public static func parseUpscaling(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3, (p[0] == 0xE7 || p[0] == 0xE9), p[1] == 0x01 else { return nil }
        return switch p[2] {
        case 0x00: false
        case 0x01: true
        default: nil
        }
    }

    // MARK: - Safe Listening (`[T2] 50`, `54 05`, `56`, `58`, `5A`)
    // TODO(docs/re/sony.md Open Questions): 12-byte Safe Listening exposure summary in Lwo0/b is an Open Question — do not parse.

    public static let safeListeningMaxVolType: UInt8 = 0x05

    public static func getSafeListeningCapability(type: UInt8) -> SonyCommand<SonyTable2> {
        SonyCommand([0x50, type])
    }

    public static func getSafeListeningToggle(type: UInt8) -> SonyCommand<SonyTable2> {
        SonyCommand([0x56, type])
    }

    public static func setSafeListeningToggle(type: UInt8, enabled: Bool) -> SonyCommand<SonyTable2> {
        let b = SonyBool.encode(enabled)
        return SonyCommand([0x58, type, b, b])
    }

    public static func getMaxVolumeLimitStatus() -> SonyCommand<SonyTable2> {
        SonyCommand([0x52, safeListeningMaxVolType])
    }

    public static func setMaxVolumeLimitEnabled(_ enabled: Bool) -> SonyCommand<SonyTable2> {
        SonyCommand([0x54, safeListeningMaxVolType, SonyBool.encode(enabled)])
    }

    public static func getMaxVolumeLimitLevel() -> SonyCommand<SonyTable2> {
        SonyCommand([0x56, safeListeningMaxVolType])
    }

    public static func setMaxVolumeLimitLevel(_ level: Int) -> SonyCommand<SonyTable2> {
        let clamped = min(max(level, 0), 4)
        return SonyCommand([0x58, safeListeningMaxVolType, UInt8(clamped)])
    }

    /// On-demand live sound pressure query (`[T2] 5A <00..03>`). Never polled in background.
    public static func getLiveSoundPressure(type: UInt8) -> SonyCommand<SonyTable2> {
        SonyCommand([0x5A, type])
    }

    public static func parseSafeListeningToggle(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3, (p[0] == 0x57 || p[0] == 0x59), (0x00...0x03).contains(p[1]) else { return nil }
        return SonyBool.decode(p[2])
    }

    public static func parseMaxVolumeLimitEnabled(_ p: [UInt8]) -> Bool? {
        guard p.count >= 3, (p[0] == 0x53 || p[0] == 0x55), p[1] == safeListeningMaxVolType else { return nil }
        return SonyBool.decode(p[2])
    }

    public static func parseMaxVolumeLimitLevel(_ p: [UInt8]) -> Int? {
        guard p.count >= 3, (p[0] == 0x57 || p[0] == 0x59), p[1] == safeListeningMaxVolType else { return nil }
        let lv = Int(p[2])
        return (0...4).contains(lv) ? lv : nil
    }

    /// Parses `[T2] 5B <00..03> <dB:u8> <errCause:u8>` (`0xFF` = unavailable).
    public static func parseLiveSoundPressure(_ p: [UInt8]) -> Int? {
        guard p.count >= 4, p[0] == 0x5B, (0x00...0x03).contains(p[1]) else { return nil }
        return p[2] == 0xFF ? nil : Int(p[2])
    }
}

/// Pure wear-detection auto-pause state machine: pauses on headset removal when enabled,
/// and resumes when worn again ONLY if AnyPods was the one that paused playback.
public struct AutoPauseStateMachine: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case pause
        case resume
    }

    public private(set) var lastStatus: WearStatus?
    public private(set) var pausedByApp: Bool = false

    public init() {}

    public mutating func handle(status: WearStatus, enabled: Bool) -> Action {
        defer { lastStatus = status }
        guard enabled else {
            pausedByApp = false
            return .none
        }
        guard status != .unknown else { return .none }

        if status == .notWorn, lastStatus?.isWorn == true {
            pausedByApp = true
            return .pause
        }
        if status.isWorn, pausedByApp {
            pausedByApp = false
            return .resume
        }
        return .none
    }

    public mutating func reset() {
        lastStatus = nil
        pausedByApp = false
    }
}
