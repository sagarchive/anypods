import Foundation

/// Marker protocol binding every Sony MDR v2 command to its exact wire frame table (`0x0C` vs `0x0E`).
/// Making the table part of the type prevents sending a Table 2 multipoint opcode (`0x30..0x3F`)
/// inside a Table 1 frame (where `0x30..0x3F` is firmware update `UPDT_*`).
public protocol SonyCommandTable: Sendable {
    static var frameType: UInt8 { get }
}

/// Sony MDR v2 Command Table 1 (`SonyFrame.mdr = 0x0C`): connect, power, EQ/ULT, NC/ASM, audio, general settings, system/buttons.
public enum SonyTable1: SonyCommandTable {
    public static let frameType: UInt8 = SonyFrame.mdr
}

/// Sony MDR v2 Command Table 2 (`SonyFrame.mdrNo2 = 0x0E`): connect T2, multipoint (`PERI`), safe listening, wearing status.
public enum SonyTable2: SonyCommandTable {
    public static let frameType: UInt8 = SonyFrame.mdrNo2
}

/// A strongly-typed Sony command payload whose frame `dataType` is derived solely from `Table`.
public struct SonyCommand<Table: SonyCommandTable>: Equatable, Sendable {
    public let payload: [UInt8]

    public var frameType: UInt8 { Table.frameType }
    public var opcode: UInt8? { payload.first }
    public var inquiredType: UInt8? { payload.count > 1 ? payload[1] : nil }

    public init(_ payload: [UInt8]) {
        self.payload = payload
    }
}

/// Single source of truth for Sony's inverted boolean enums (`OnOffSettingValue`, `EnableDisable`, `CommonStatus`).
/// In Sony MDR v2, `0x00` means ON / ENABLE and `0x01` means OFF / DISABLE (`docs/re/sony.md` Section B).
public enum SonyBool {
    public static let onByte: UInt8 = 0x00
    public static let offByte: UInt8 = 0x01

    public static func encode(_ value: Bool) -> UInt8 {
        value ? onByte : offByte
    }

    public static func decode(_ byte: UInt8) -> Bool? {
        switch byte {
        case onByte: true
        case offByte: false
        default: nil
        }
    }
}

/// Explicit transport-boundary denylist blocking firmware updates, factory reset, test modes, and power-off.
public enum SonySafetyGuard {

    /// Validates a Table 1 command before frame encoding. Throws `DriverError.unsupportedCommand` if blocked.
    public static func validate(_ command: SonyCommand<SonyTable1>) throws {
        guard let op = command.opcode else {
            throw DriverError.unsupportedCommand("empty Sony Table 1 payload")
        }
        let sub = command.inquiredType

        // [T1] 0x30..0x3F = UPDT_* firmware flashing commands (CRITICAL — never send).
        if (0x30...0x3F).contains(op) {
            throw DriverError.unsupportedCommand("blocked Sony Table 1 firmware opcode 0x\(String(format: "%02X", op))")
        }
        // [T1] 0x0F = GET_TEST internal engineering command.
        if op == 0x0F {
            throw DriverError.unsupportedCommand("blocked Sony GET_TEST opcode 0x0F")
        }
        // [T1] F8 09 = Reset / Factory Reset.
        if op == 0xF8, sub == 0x09 {
            throw DriverError.unsupportedCommand("blocked Sony factory reset opcode F8 09")
        }
        // [T1] 24 03 = POWER_OFF (Likely; never power off headset unexpectedly).
        if op == 0x24, sub == 0x03 {
            throw DriverError.unsupportedCommand("blocked Sony power-off opcode 24 03")
        }
        // [T1] Test modes: NC_TEST_MODE (66/68 40), FACE_TAP_TEST_MODE (F6/F8 0B),
        // HEAD_GESTURE_TRAINING (F6/F8 10), CALL_SETTINGS test sound (F8 08).
        if (op == 0x66 || op == 0x68), sub == 0x40 {
            throw DriverError.unsupportedCommand("blocked Sony NC_TEST_MODE opcode")
        }
        if (op == 0xF6 || op == 0xF8), (sub == 0x0B || sub == 0x10) {
            throw DriverError.unsupportedCommand("blocked Sony system test mode opcode")
        }
        if op == 0xF8, sub == 0x08 {
            throw DriverError.unsupportedCommand("blocked Sony call test sound opcode F8 08")
        }
    }

    /// Validates a Table 2 command before frame encoding.
    public static func validate(_ command: SonyCommand<SonyTable2>) throws {
        guard command.opcode != nil else {
            throw DriverError.unsupportedCommand("empty Sony Table 2 payload")
        }
    }

    /// Encodes a validated Table 1 command, deriving `frame.type = 0x0C` from the command type.
    public static func encode(_ command: SonyCommand<SonyTable1>, sequence: UInt8) throws -> Data {
        try validate(command)
        return SonyFrameCodec.encode(SonyFrame(type: SonyTable1.frameType, sequence: sequence, payload: Data(command.payload)))
    }

    /// Encodes a validated Table 2 command, deriving `frame.type = 0x0E` from the command type.
    public static func encode(_ command: SonyCommand<SonyTable2>, sequence: UInt8) throws -> Data {
        try validate(command)
        return SonyFrameCodec.encode(SonyFrame(type: SonyTable2.frameType, sequence: sequence, payload: Data(command.payload)))
    }
}
