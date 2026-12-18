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
        // Confirmed in `docs/re/nothing.md`: `01 00` = ON, `02 00` = OFF (2B LE; OFF is 0x02, not 0x00).
        .init(command: 0xF040, payload: Data([enabled ? 0x01 : 0x02, 0x00]))
    }

    public static func getFirmwareVersion() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getFirmwareVersion)
    }

    public static func getEqPreset() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getEqPreset)
    }

    public static func setEqPreset(wireID: UInt8) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setEqPreset, payload: Data([wireID, 0x00]))
    }

    public static func getSimpleEq() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getSimpleEq)
    }

    public static func setSimpleEq(payload: Data) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setSimpleEq, payload: payload)
    }

    public static func getAdvancedEqMode() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getAdvancedEqMode)
    }

    public static func setAdvancedEqMode(enabled: Bool) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setAdvancedEqMode, payload: Data([enabled ? 0x01 : 0x00, 0x00]))
    }

    public static func getAdvancedEqBands(profileIndex: UInt16 = 0x00FF) -> NothingFrameCodec.Frame {
        .init(
            command: NothingProtocol.Cmd.getAdvancedEqBands,
            payload: Data([UInt8(profileIndex & 0xFF), UInt8(profileIndex >> 8)])
        )
    }

    public static func setAdvancedEqBands(payload: Data) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setAdvancedEqBands, payload: payload)
    }

    public static func getGestures() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getGestures)
    }

    public static func setGestures(_ tuples: [NothingProtocol.RawGestureTuple]) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setGestures, payload: NothingProtocol.encodeGestureTuples(tuples))
    }

    public static func getWearDetection() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getWearDetection)
    }

    public static func setWearDetection(enabled: Bool) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setWearDetection, payload: Data([0x01, 0x01, enabled ? 0x01 : 0x00]))
    }

    public static func getMultipointEnabled() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getMultipointEnabled)
    }

    public static func setMultipointEnabled(_ enabled: Bool) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setMultipointEnabled, payload: Data([enabled ? 0x01 : 0x00]))
    }

    public static func getMultipointList(page: UInt16 = 0) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getMultipointList, payload: Data([UInt8(page & 0xFF), UInt8(page >> 8)]))
    }

    public static func setMultipointHost(connect: Bool, mac: String) -> NothingFrameCodec.Frame? {
        guard let payload = NothingProtocol.encodeMultipointHost(connect: connect, mac: mac) else { return nil }
        return .init(command: NothingProtocol.Cmd.setMultipointHost, payload: payload)
    }

    public static func getUltraBass() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getUltraBass)
    }

    public static func setUltraBass(level: Int) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setUltraBass, payload: NothingProtocol.encodeUltraBass(level: level))
    }

    public static func getSpatialAudio() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getSpatialAudio)
    }

    public static func setSpatialAudio(_ mode: SpatialAudioMode) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setSpatialAudio, payload: NothingProtocol.encodeSpatialAudio(mode))
    }

    public static func getHighResCodec() -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.getHighResCodec)
    }

    public static func setHighResCodec(enabled: Bool) -> NothingFrameCodec.Frame {
        .init(command: NothingProtocol.Cmd.setHighResCodec, payload: Data([enabled ? 0x01 : 0x00, 0x00]))
    }

    public static func findEarbuds(side: EarbudSide, ring: Bool = true, isSingleBody: Bool = false) -> NothingFrameCodec.Frame {
        let payload: Data
        if isSingleBody {
            payload = Data([ring ? 0x01 : 0x00])
        } else {
            let target: UInt8 = (side == .right) ? 0x03 : 0x02
            payload = Data([target, ring ? 0x01 : 0x00])
        }
        return .init(command: NothingProtocol.Cmd.setFindEarbuds, payload: payload)
    }
}
