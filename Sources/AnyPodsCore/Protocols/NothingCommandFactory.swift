import Foundation

public enum NothingANCStrength: UInt8, CaseIterable, Sendable {
    case high = 0x01
    case mid = 0x02
    case low = 0x03
    case adaptive = 0x04
}

public enum NothingListeningMode: Equatable, Sendable {
    case noiseCancellation(NothingANCStrength)
    case off
    case transparency

    fileprivate var deviceValue: UInt8 {
        switch self {
        case .noiseCancellation(let strength): strength.rawValue
        case .off: 0x05
        case .transparency: 0x07
        }
    }
}

/// Publicly documented Nothing X command IDs wrapped in NT Link frames.
/// This creates frames only; session initialization, ACKs, events and read-back
/// verification must be handled by the future Nothing driver.
public enum NothingCommandFactory {
    public static func getDeviceInfo() -> NothingFrameCodec.Frame {
        .init(command: 0xC006)
    }

    public static func getBattery() -> NothingFrameCodec.Frame {
        .init(command: 0xC007)
    }

    public static func getNoiseControl() -> NothingFrameCodec.Frame {
        .init(command: 0xC01E)
    }

    public static func setNoiseControl(_ mode: NothingListeningMode) -> NothingFrameCodec.Frame {
        .init(command: 0xF00F, payload: Data([0x01, mode.deviceValue, 0x00]))
    }

    public static func getLowLatency() -> NothingFrameCodec.Frame {
        .init(command: 0xC041)
    }

    public static func setLowLatency(enabled: Bool) -> NothingFrameCodec.Frame {
        .init(command: 0xF040, payload: Data([enabled ? 0x01 : 0x02]))
    }
}
