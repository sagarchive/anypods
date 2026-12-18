#if os(macOS)
import Foundation
import CoreAudio
import AudioToolbox
import Observation

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32
    let hasOutput: Bool
    let hasInput: Bool
    let sampleRate: Double

    var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth ||
        transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    var isBuiltIn: Bool {
        transportType == kAudioDeviceTransportTypeBuiltIn
    }

    /// Detects HFP/SCO low-bandwidth call mode (8 kHz or 16 kHz) vs crisp A2DP stereo (44.1 / 48 kHz).
    var isLowBandwidthCallProfile: Bool {
        isBluetooth && sampleRate > 0 && sampleRate <= 24_000
    }
}

/// Real-time CoreAudio controller: tracks output/input routes, live volume/mute, and optional
/// "Keep Mac Mic" stereo protection that prevents macOS from dropping Bluetooth audio to mono HFP.
@MainActor
@Observable
final class AudioRouteManager {
    static let shared = AudioRouteManager()

    private(set) var outputDevices: [AudioDeviceInfo] = []
    private(set) var inputDevices: [AudioDeviceInfo] = []
    private(set) var defaultOutputID: AudioDeviceID = 0
    private(set) var defaultInputID: AudioDeviceID = 0
    private(set) var outputVolume: Float = 0.5
    private(set) var isMuted: Bool = false
    private(set) var canControlVolume: Bool = false

    @ObservationIgnored private var started = false
    @ObservationIgnored private var watchedVolumeDevice: AudioDeviceID = 0
    @ObservationIgnored private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    @ObservationIgnored private var volumeListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    @ObservationIgnored var onInputChanged: ((AudioDeviceInfo?) -> Void)?

    var defaultOutput: AudioDeviceInfo? { outputDevices.first { $0.id == defaultOutputID } }
    var defaultInput: AudioDeviceInfo? { inputDevices.first { $0.id == defaultInputID } }

    /// True when the active macOS input is a Bluetooth headset mic (which typically downgrades A2DP stereo to HFP mono).
    var isBluetoothMicActive: Bool { defaultInput?.isBluetooth == true }

    func start() {
        guard !started else { return }
        started = true
        refreshAll()
        installSystemListeners()
    }

    func refreshAll() {
        let all = enumerateDevices()
        outputDevices = all.filter(\.hasOutput)
        inputDevices = all.filter(\.hasInput)
        defaultOutputID = readDefaultDevice(selector: kAudioHardwarePropertyDefaultOutputDevice)
        defaultInputID = readDefaultDevice(selector: kAudioHardwarePropertyDefaultInputDevice)
        watchVolume(on: defaultOutputID)
        readVolumeAndMute(for: defaultOutputID)
    }

    // MARK: Matching Bluetooth devices to CoreAudio

    func outputDevice(matchingName name: String, address: String?) -> AudioDeviceInfo? {
        match(in: outputDevices, name: name, address: address)
    }

    func inputDevice(matchingName name: String, address: String?) -> AudioDeviceInfo? {
        match(in: inputDevices, name: name, address: address)
    }

    func isActiveOutput(name: String, address: String?) -> Bool {
        guard let dev = outputDevice(matchingName: name, address: address) else { return false }
        return dev.id == defaultOutputID
    }

    func isActiveInput(name: String, address: String?) -> Bool {
        guard let dev = inputDevice(matchingName: name, address: address) else { return false }
        return dev.id == defaultInputID
    }

    private func match(in devices: [AudioDeviceInfo], name: String, address: String?) -> AudioDeviceInfo? {
        if let address, !address.isEmpty {
            let normDash = address.lowercased().replacingOccurrences(of: ":", with: "-")
            let normColon = address.lowercased().replacingOccurrences(of: "-", with: ":")
            let normRaw = normDash.replacingOccurrences(of: "-", with: "")
            if let byUID = devices.first(where: {
                let uid = $0.uid.lowercased()
                return uid.contains(normDash) || uid.contains(normColon) || uid.contains(normRaw)
            }) {
                return byUID
            }
        }
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return nil }
        return devices.first(where: { $0.isBluetooth && $0.name.lowercased() == target })
            ?? devices.first(where: { $0.name.lowercased() == target })
            ?? devices.first(where: { $0.isBluetooth && $0.name.lowercased().contains(target) })
    }

    // MARK: Route Switching & Stereo Mic Protection

    @discardableResult
    func setDefaultOutput(_ deviceID: AudioDeviceID) -> Bool {
        var id = deviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &id
        )
        if status == noErr {
            refreshAll()
            return true
        }
        return false
    }

    @discardableResult
    func setDefaultInput(_ deviceID: AudioDeviceID) -> Bool {
        var id = deviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &id
        )
        if status == noErr {
            refreshAll()
            return true
        }
        return false
    }

    /// Switches macOS input back to the Mac's built-in microphone (or another non-BT mic) to prevent HFP stereo quality drop.
    @discardableResult
    func enforceNonBluetoothMic() -> Bool {
        guard isBluetoothMicActive else { return false }
        guard let preferred = inputDevices.first(where: { $0.isBuiltIn })
                ?? inputDevices.first(where: { !$0.isBluetooth }) else {
            return false
        }
        trace("Stereo lock: switching input from BT mic to \(preferred.name)")
        return setDefaultInput(preferred.id)
    }

    // MARK: Volume & Mute Control

    func setVolume(_ newVolume: Float, on deviceID: AudioDeviceID? = nil) {
        let target = deviceID ?? defaultOutputID
        guard target != 0 else { return }
        var clamped = min(max(newVolume, 0), 1)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(target, &addr) {
            let status = AudioObjectSetPropertyData(
                target, &addr, 0, nil,
                UInt32(MemoryLayout<Float32>.size), &clamped
            )
            if status == noErr { outputVolume = clamped }
        }
    }

    func setMuted(_ muted: Bool, on deviceID: AudioDeviceID? = nil) {
        let target = deviceID ?? defaultOutputID
        guard target != 0 else { return }
        var value: UInt32 = muted ? 1 : 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(target, &addr) {
            let status = AudioObjectSetPropertyData(
                target, &addr, 0, nil,
                UInt32(MemoryLayout<UInt32>.size), &value
            )
            if status == noErr { isMuted = muted }
        }
    }

    func volume(for deviceID: AudioDeviceID) -> Float? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr else { return nil }
        return vol
    }

    // MARK: CoreAudio Queries & Listeners

    private func installSystemListeners() {
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultInputDevice
        ]
        for sel in selectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    let prevInput = self.defaultInputID
                    self.refreshAll()
                    if self.defaultInputID != prevInput {
                        self.onInputChanged?(self.defaultInput)
                    }
                }
            }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block) == noErr {
                systemListeners.append((addr, block))
            }
        }
    }

    private func watchVolume(on deviceID: AudioDeviceID) {
        guard deviceID != watchedVolumeDevice else { return }
        if watchedVolumeDevice != 0 {
            for (var addr, block) in volumeListeners {
                AudioObjectRemovePropertyListenerBlock(watchedVolumeDevice, &addr, DispatchQueue.main, block)
            }
            volumeListeners.removeAll()
        }
        watchedVolumeDevice = deviceID
        guard deviceID != 0 else { return }

        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            kAudioDevicePropertyMute,
            kAudioDevicePropertyNominalSampleRate
        ]
        for sel in selectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: sel == kAudioDevicePropertyNominalSampleRate ? kAudioObjectPropertyScopeGlobal : kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectHasProperty(deviceID, &addr) else { continue }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.readVolumeAndMute(for: self.defaultOutputID)
                    if sel == kAudioDevicePropertyNominalSampleRate {
                        self.refreshAll()
                    }
                }
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.main, block) == noErr {
                volumeListeners.append((addr, block))
            }
        }
    }

    private func readVolumeAndMute(for deviceID: AudioDeviceID) {
        guard deviceID != 0 else {
            canControlVolume = false
            return
        }
        if let vol = volume(for: deviceID) {
            outputVolume = vol
            canControlVolume = true
        } else {
            canControlVolume = false
        }
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &muteAddr) {
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &size, &muted) == noErr {
                isMuted = muted != 0
            }
        } else {
            isMuted = false
        }
    }

    private func readDefaultDevice(selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else {
            return 0
        }
        return id
    }

    private func enumerateDevices() -> [AudioDeviceInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }

        return ids.compactMap { id -> AudioDeviceInfo? in
            let name = readStringProperty(deviceID: id, selector: kAudioObjectPropertyName) ?? ""
            let uid = readStringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID) ?? ""
            guard !name.isEmpty else { return nil }
            let transport = readUInt32Property(deviceID: id, selector: kAudioDevicePropertyTransportType) ?? 0
            let hasOutput = channelCount(deviceID: id, scope: kAudioDevicePropertyScopeOutput) > 0
            let hasInput = channelCount(deviceID: id, scope: kAudioDevicePropertyScopeInput) > 0
            let rate = readDoubleProperty(deviceID: id, selector: kAudioDevicePropertyNominalSampleRate) ?? 0
            return AudioDeviceInfo(
                id: id,
                uid: uid,
                name: name,
                transportType: transport,
                hasOutput: hasOutput,
                hasInput: hasInput,
                sampleRate: rate
            )
        }
    }

    private func readStringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    private func readUInt32Property(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func readDoubleProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func channelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let listPtr = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return listPtr.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
#endif
