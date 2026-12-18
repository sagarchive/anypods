#if os(macOS)
import Foundation
import IOBluetooth
import Observation
import AnyPodsCore

/// A paired Bluetooth audio device known to macOS, enriched with form factor, CoreAudio route, and battery.
struct PairedAudioDevice: Identifiable, Hashable {
    let id: String // normalized Bluetooth address
    let name: String
    let address: String
    let brand: HeadphoneBrand
    let formFactor: DeviceFormFactor
    var isConnected: Bool
    var isConnecting: Bool = false
    var rssi: Int?
    var battery: BatterySnapshot?
    var batterySource: String?
    var isActiveOutput: Bool = false
    var audioSampleRate: Double?

    var identity: DeviceIdentity {
        DeviceIdentity(displayName: name, bluetoothAddress: address, brand: brand, formFactor: formFactor)
    }

    var isLowBandwidthHFP: Bool {
        guard let rate = audioSampleRate else { return false }
        return rate > 0 && rate <= 24_000
    }
}

/// The central state coordinator for AnyPods.
/// Manages ALL paired Bluetooth audio devices, instant connect/disconnect notifications, multi-vendor drivers
/// (Sony MDR v2, Nothing NT Link), universal macOS IOKit battery, CoreAudio routing, and live diagnostics.
@MainActor
@Observable
final class HeadphoneStore {
    enum Phase: Equatable { case none, connecting, audioOnly, ready }

    // MARK: Multi-device state
    private(set) var devices: [PairedAudioDevice] = []
    var selectedDeviceID: String?
    var activeSidebarTab: String = "device" // "device", "preferences", "diagnostics"
    var showAllMenuDevices: Bool = false

    // MARK: Active controlled headset state
    private(set) var phase: Phase = .none
    private(set) var name = ""
    private(set) var activeAddress: String?
    private(set) var activeDriverName: String?
    private(set) var activeRFCOMMChannel: UInt8?
    private(set) var discoveredServices: [DiscoveredSDPService] = []
    private(set) var battery: BatterySnapshot?
    private(set) var batterySource: String?
    private(set) var noiseMode: NoiseControlMode?
    private(set) var noiseModes: [NoiseControlMode] = []
    private(set) var ambientRange = 0...20
    private(set) var voiceFocus: Bool = false
    private(set) var supportsVoiceFocus: Bool = false
    private(set) var lowLatency: Bool = false
    private(set) var supportsLowLatency: Bool = false

    // Equalizer: presets and a custom curve, both kept. `eqBands` is bass first, then the graphic bands.
    private(set) var eqPresets: [EqualizerPreset] = []
    private(set) var eqBandLabels: [String] = []
    private(set) var eqRange: ClosedRange<Int> = -10...10
    private(set) var eqPreset: String?
    var eqBands: [Int] = []
    /// Band currently being dragged (UI state; kept here because this toolchain can't expand SwiftUI's @State macro).
    var eqActiveBand: Int?
    var supportsEqualizer: Bool { !eqPresets.isEmpty }

    // ULT Power Sound (Sony ULT-class headphones): mode, and the sound effects the ULT button cycles through.
    private(set) var ultMode: UltMode?
    private(set) var ultSlots: [SoundEffectSlot] = []
    private(set) var supportsUltMode = false
    private(set) var supportsUltButton = false
    private(set) var notice: String?
    private(set) var verifiedOnThisModel = true
    var ambientLevel = 10

    let audio = AudioRouteManager.shared
    let settings = AppSettings.shared
    let diagnostics = DiagnosticLog.shared

    var activeDevice: PairedAudioDevice? {
        if let activeAddress, let dev = devices.first(where: { $0.id == Self.normalize(activeAddress) }) {
            return dev
        }
        return devices.first(where: \.isConnected)
    }

    var selectedDevice: PairedAudioDevice? {
        if let selectedDeviceID, let dev = devices.first(where: { $0.id == selectedDeviceID }) {
            return dev
        }
        return activeDevice ?? devices.first
    }

    var connectedDevices: [PairedAudioDevice] { devices.filter(\.isConnected) }
    var disconnectedDevices: [PairedAudioDevice] { devices.filter { !$0.isConnected } }

    @ObservationIgnored private var activeDriver: (any HeadphoneDriver)?
    @ObservationIgnored private var skipAddress: String?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var ambientTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var inflight = 0
    @ObservationIgnored private var ticking = false
    @ObservationIgnored private var driverGeneration = 0
    @ObservationIgnored private var commandSerial = 0
    @ObservationIgnored private var voiceHold = Hold<Bool>()
    @ObservationIgnored private var lowLatencyHold = Hold<Bool>()
    @ObservationIgnored private var ambientHold = Hold<Int>()
    @ObservationIgnored private var eqPresetHold = Hold<String>()
    @ObservationIgnored private var eqBandsHold = Hold<[Int]>()
    @ObservationIgnored private var ultHold = Hold<UltMode>()
    @ObservationIgnored private var ultSlotsHold = Hold<[SoundEffectSlot]>()
    @ObservationIgnored private var eqEditing = false
    @ObservationIgnored private var eqTask: Task<Void, Never>?
    private var busy: Bool { inflight > 0 }
    @ObservationIgnored private var demo = false
    @ObservationIgnored private var connectToken: IOBluetoothUserNotification?
    @ObservationIgnored private var disconnectTokens: [String: IOBluetoothUserNotification] = [:]
    @ObservationIgnored private var lowBatteryNotifiedAddresses: Set<String> = []
    @ObservationIgnored private var connectingIDs: Set<String> = []

    let nearby = NearbyPairing()

    func start() {
        guard loop == nil else { return }
        audio.start()
        audio.onInputChanged = { [weak self] _ in
            guard let self else { return }
            if self.settings.preserveStereoAudio && self.audio.isBluetoothMicActive {
                self.audio.enforceNonBluetoothMic()
                self.show("Kept Mac microphone to preserve stereo audio")
            }
            self.refreshDeviceList()
        }

        setupHotkeys()

        if ProcessInfo.processInfo.environment["ANYPODS_DEMO"] != nil {
            loadDemo()
            return
        }

        registerBluetoothNotifications()
        refreshDeviceList()

        nearby.onCandidate = { [weak self] headset in
            guard let self, self.settings.showConnectionHUD else { return }
            ConnectionMonitor.shared.showHUD(store: self, reason: .nearby(headset))
        }
        nearby.onPaired = { [weak self] device in
            self?.selectedDeviceID = Self.normalize(device.addressString ?? "")
            self?.show("Paired with \(device.name ?? "your headphones")")
        }
        nearby.start()

        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    // MARK: Global Hotkeys

    private func setupHotkeys() {
        HotkeyManager.shared.onCycleNoiseMode = { [weak self] in
            self?.cycleNoiseMode()
        }
        HotkeyManager.shared.onShowHUD = { [weak self] in
            guard let self else { return }
            ConnectionMonitor.shared.showHUD(store: self, reason: .manual)
        }
        HotkeyManager.shared.setEnabled(settings.globalHotkeysEnabled)
    }

    func cycleNoiseMode() {
        guard phase == .ready, !noiseModes.isEmpty else {
            ConnectionMonitor.shared.showHUD(store: self, reason: .manual)
            return
        }
        let next: NoiseControlMode
        if let current = noiseMode, let idx = noiseModes.firstIndex(of: current) {
            next = noiseModes[(idx + 1) % noiseModes.count]
        } else {
            next = noiseModes[0]
        }
        select(next)
        ConnectionMonitor.shared.showHUD(store: self, reason: .modeChanged(next))
    }

    // MARK: Demo Mode (ANYPODS_DEMO=1)

    private func loadDemo() {
        demo = true
        let ultID = "aa-bb-cc-dd-ee-01"
        let podsID = "aa-bb-cc-dd-ee-02"
        let nothingID = "aa-bb-cc-dd-ee-03"
        let speakerID = "aa-bb-cc-dd-ee-04"

        let ultBattery = BatterySnapshot(device: 78, isCharging: false)
        let podsBattery = BatterySnapshot(left: 92, right: 88, caseLevel: 64, isCaseCharging: true)

        devices = [
            PairedAudioDevice(id: ultID, name: "ULT WEAR", address: ultID, brand: .sony, formFactor: .overEar,
                              isConnected: true, rssi: -52, battery: ultBattery, batterySource: "Sony MDR v2",
                              isActiveOutput: true, audioSampleRate: 48_000),
            PairedAudioDevice(id: podsID, name: "AirPods Pro", address: podsID, brand: .apple, formFactor: .earbuds,
                              isConnected: false, battery: podsBattery, batterySource: "macOS Bluetooth"),
            PairedAudioDevice(id: nothingID, name: "Nothing Ear (a)", address: nothingID, brand: .nothing, formFactor: .earbuds,
                              isConnected: false),
            PairedAudioDevice(id: speakerID, name: "Xiaomi Sound Outdoor", address: speakerID, brand: .other, formFactor: .speaker,
                              isConnected: false),
        ]
        supportsUltMode = true; supportsUltButton = true
        ultMode = .ult1
        ultSlots = [SoundEffectSlot(id: "ult", title: "ULT", enabled: true), SoundEffectSlot(id: "ult1", title: "ULT 1", enabled: true),
                    SoundEffectSlot(id: "ult2", title: "ULT 2", enabled: false), SoundEffectSlot(id: "flat", title: "Flat", enabled: true)]
        eqPresets = SonyV2.eqPresetTable.filter { !SonyV2.eqHiddenPresetIds.contains($0.id) }.map { EqualizerPreset(id: $0.id, title: $0.title) }
        eqBandLabels = SonyV2.eqBandLabels
        eqPreset = "custom"
        eqBands = [5, 3, 0, -2, 1, 4]
        selectedDeviceID = ultID
        activeAddress = ultID
        name = "ULT WEAR"
        activeDriverName = "Sony (MDR v2)"
        activeRFCOMMChannel = 18
        battery = ultBattery
        batterySource = "Sony MDR v2"
        noiseModes = [.off, .noiseCancellation, .transparency]
        noiseMode = .noiseCancellation
        ambientLevel = 12
        supportsVoiceFocus = true
        voiceFocus = false
        verifiedOnThisModel = false
        discoveredServices = [
            DiscoveredSDPService(name: "Sony MDR v2 Control", uuids: [SonyFrameCodec.serviceUUIDv2], rfcommChannel: 18, l2capPSM: nil),
            DiscoveredSDPService(name: "Advanced Audio Distribution", uuids: ["0000110b-0000-1000-8000-00805f9b34fb"], rfcommChannel: nil, l2capPSM: 0x19),
            DiscoveredSDPService(name: "Hands-Free Audio", uuids: ["0000111e-0000-1000-8000-00805f9b34fb"], rfcommChannel: 2, l2capPSM: nil),
        ]
        phase = .ready
    }

    // MARK: Instant Bluetooth Notifications

    private func registerBluetoothNotifications() {
        let proxy = BluetoothNotificationProxy { [weak self] connectedDevice in
            Task { @MainActor [weak self] in
                await self?.handleDeviceConnected(connectedDevice)
            }
        } onDisconnect: { [weak self] address in
            Task { @MainActor [weak self] in
                await self?.handleDeviceDisconnected(address: address)
            }
        }
        notificationProxy = proxy
        connectToken = IOBluetoothDevice.register(forConnectNotifications: proxy,
                                                  selector: #selector(BluetoothNotificationProxy.deviceConnected(_:device:)))
    }

    @ObservationIgnored private var notificationProxy: BluetoothNotificationProxy?

    private func handleDeviceConnected(_ device: IOBluetoothDevice) async {
        guard Self.isAudioBluetoothDevice(device) else { return }
        let addr = device.addressString ?? ""
        let norm = Self.normalize(addr)
        let devName = device.name ?? "Headphones"
        trace("OS connect event: \(devName)")

        if let proxy = notificationProxy, disconnectTokens[norm] == nil {
            disconnectTokens[norm] = device.register(forDisconnectNotification: proxy,
                                                     selector: #selector(BluetoothNotificationProxy.deviceDisconnected(_:device:)))
        }

        connectingIDs.remove(norm)
        if skipAddress == addr { skipAddress = nil }
        refreshDeviceList()

        if selectedDeviceID == nil || devices.first(where: { $0.id == selectedDeviceID })?.isConnected != true {
            selectedDeviceID = norm
        }

        // macOS already knows the battery: show it in the notification now instead of waiting for the headset's own reply.
        if selectedDeviceID == norm, let known = SystemBatteryReader.readBattery(forAddress: addr, name: devName) {
            battery = known
            batterySource = "macOS Bluetooth"
        }

        if settings.showConnectionHUD {
            ConnectionMonitor.shared.showHUD(store: self, reason: .connected(name: devName, formFactor: DeviceFormFactor.infer(name: devName, minorClass: UInt32(device.deviceClassMinor))))
        }

        // CoreAudio publishes the new route a moment after the link comes up: poll for it instead of a fixed wait.
        Task { @MainActor [weak self] in
            for _ in 0..<12 {
                guard let self else { return }
                self.audio.refreshAll()
                if self.audio.outputDevice(matchingName: devName, address: addr) != nil { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard let self else { return }
            if self.settings.autoSwitchAudioOutput,
               let outDev = self.audio.outputDevice(matchingName: devName, address: addr) {
                self.audio.setDefaultOutput(outDev.id)
            }
            if self.settings.preserveStereoAudio && self.audio.isBluetoothMicActive {
                self.audio.enforceNonBluetoothMic()
            }
            self.refreshDeviceList()
        }

        await tick()
    }

    private func handleDeviceDisconnected(address: String) async {
        let norm = Self.normalize(address)
        disconnectTokens.removeValue(forKey: norm)
        lowBatteryNotifiedAddresses.remove(norm)
        trace("OS disconnect event")
        if let activeAddress, Self.normalize(activeAddress) == norm {
            await lostHeadset()
        }
        refreshDeviceList()
        await tick()
    }

    // MARK: Device Enumeration & One-Click Connect / Disconnect

    func refreshDeviceList() {
        guard !demo else { return }
        // No audio.refreshAll() here: CoreAudio change listeners already keep it current, and this runs ~20 places
        // (every poll and notification), each time enumerating every audio device on the main thread.
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        var list: [PairedAudioDevice] = []
        var seen = Set<String>()

        for dev in paired {
            guard Self.isAudioBluetoothDevice(dev) else { continue }
            guard let rawAddr = dev.addressString, !rawAddr.isEmpty else { continue }
            let norm = Self.normalize(rawAddr)
            guard seen.insert(norm).inserted else { continue }

            let devName = dev.name ?? "Bluetooth Audio"
            let connected = dev.isConnected()
            let formFactor = DeviceFormFactor.infer(name: devName, minorClass: UInt32(dev.deviceClassMinor))
            let brand = HeadphoneBrand.infer(fromName: devName)
            let rssiVal: Int? = connected ? {
                let r = Int(dev.rawRSSI())
                return (r < 0 && r > -127) ? r : nil
            }() : nil

            let audioOut = audio.outputDevice(matchingName: devName, address: rawAddr)
            let isOut = audioOut?.id == audio.defaultOutputID && audioOut != nil

            // Battery: prefer active vendor driver battery for the active headset, otherwise macOS IOKit battery.
            var bat: BatterySnapshot?
            var src: String?
            if let activeAddress, Self.normalize(activeAddress) == norm, let driverBat = battery {
                bat = driverBat
                src = batterySource
            } else if connected, let sysBat = SystemBatteryReader.readBattery(forAddress: rawAddr, name: devName) {
                bat = sysBat
                src = "macOS Bluetooth"
            }

            if connected, let proxy = notificationProxy, disconnectTokens[norm] == nil {
                disconnectTokens[norm] = dev.register(forDisconnectNotification: proxy,
                                                      selector: #selector(BluetoothNotificationProxy.deviceDisconnected(_:device:)))
            }

            list.append(PairedAudioDevice(
                id: norm,
                name: devName,
                address: rawAddr,
                brand: brand,
                formFactor: formFactor,
                isConnected: connected,
                isConnecting: connectingIDs.contains(norm),
                rssi: rssiVal,
                battery: bat,
                batterySource: src,
                isActiveOutput: isOut,
                audioSampleRate: audioOut?.sampleRate
            ))
        }

        // Sort: connected + active output first, then connected, then alphabetical.
        list.sort { a, b in
            if a.isConnected != b.isConnected { return a.isConnected }
            if a.isActiveOutput != b.isActiveOutput { return a.isActiveOutput }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        devices = list

        // Keep active headset's fallback battery updated even for audio-only devices (AirPods/Beats/realme).
        if let active = activeDevice, phase == .audioOnly || battery == nil, let sysBat = active.battery {
            battery = sysBat
            batterySource = active.batterySource
        }
        checkLowBattery()
    }

    func connectDevice(_ target: PairedAudioDevice) {
        guard !demo else {
            if let idx = devices.firstIndex(where: { $0.id == target.id }) {
                devices[idx].isConnected = true
                selectedDeviceID = target.id
            }
            return
        }
        guard !target.isConnected else {
            selectedDeviceID = target.id
            routeAudioTo(target)
            return
        }
        connectingIDs.insert(target.id)
        selectedDeviceID = target.id
        refreshDeviceList()
        trace("User requested connect: \(target.name)")

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.connectingIDs.remove(target.id)
                self.refreshDeviceList()
            }
            guard let btDev = RFCOMMTransport.pairedDevice(forAddress: target.address) else {
                self.show("Could not find paired device \(target.name)")
                return
            }

            // Attempt openConnection (with one retry on transient paging failure, matching PodSwitch reliability).
            // openConnection() blocks until paging finishes (seconds when the headset is away), so never on the main thread.
            let status: IOReturn = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var result = btDev.openConnection()
                    if result != kIOReturnSuccess && !btDev.isConnected() { // one retry on a transient paging failure
                        Thread.sleep(forTimeInterval: 0.5)
                        result = btDev.openConnection()
                    }
                    continuation.resume(returning: btDev.isConnected() ? kIOReturnSuccess : result)
                }
            }

            if status != kIOReturnSuccess {
                trace("openConnection failed for \(target.name) (\(status))")
                self.show("Couldn't reach \(target.name) — make sure it's powered on")
                return
            }

            trace("openConnection succeeded for \(target.name)")
            if self.skipAddress == target.address { self.skipAddress = nil }
            try? await Task.sleep(for: .milliseconds(700))
            self.audio.refreshAll()
            if self.settings.autoSwitchAudioOutput {
                self.routeAudioTo(target)
            }
            if self.settings.preserveStereoAudio && self.audio.isBluetoothMicActive {
                self.audio.enforceNonBluetoothMic()
            }
            self.refreshDeviceList()
            await self.tick()
        }
    }

    func disconnectDevice(_ target: PairedAudioDevice) {
        guard !demo else {
            if let idx = devices.firstIndex(where: { $0.id == target.id }) {
                devices[idx].isConnected = false
            }
            return
        }
        trace("User requested disconnect: \(target.name)")
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let activeAddress = self.activeAddress, Self.normalize(activeAddress) == target.id {
                await self.lostHeadset()
            }
            if let btDev = RFCOMMTransport.pairedDevice(forAddress: target.address) {
                _ = btDev.closeConnection()
            }
            try? await Task.sleep(for: .milliseconds(350))
            self.refreshDeviceList()
        }
    }

    func routeAudioTo(_ target: PairedAudioDevice) {
        guard !demo else {
            for i in devices.indices { devices[i].isActiveOutput = (devices[i].id == target.id) }
            return
        }
        audio.refreshAll()
        if let outDev = audio.outputDevice(matchingName: target.name, address: target.address) {
            if audio.setDefaultOutput(outDev.id) {
                show("Audio output switched to \(target.name)")
            }
            refreshDeviceList()
        } else {
            show("\(target.name) audio output isn't ready yet")
        }
    }

    func toggleStereoProtection() {
        settings.preserveStereoAudio.toggle()
        if settings.preserveStereoAudio && audio.isBluetoothMicActive {
            if audio.enforceNonBluetoothMic() {
                show("Switched mic to Mac — stereo audio restored")
            }
        }
        refreshDeviceList()
    }

    func retryControlChannel() {
        skipAddress = nil
        Task { @MainActor in
            await activeDriver?.disconnect()
            activeDriver = nil
            await tick()
        }
    }

    // MARK: Driver Supervision Loop

    private func tick() async {
        guard !busy, !demo, !ticking else { return }
        ticking = true
        defer { ticking = false }
        refreshDeviceList()

        guard let device = preferredConnectedBluetoothDevice() else {
            await lostHeadset()
            return
        }

        let newAddress = device.addressString ?? ""
        let devName = device.name ?? "Headphones"
        if newAddress != activeAddress {
            await lostHeadset()
            activeAddress = newAddress
            name = devName
            if selectedDeviceID == nil { selectedDeviceID = Self.normalize(newAddress) }
        }

        if newAddress == skipAddress {
            phase = .audioOnly
            if let sysBat = SystemBatteryReader.readBattery(forAddress: newAddress, name: devName) {
                battery = sysBat
                batterySource = "macOS Bluetooth"
            }
            refreshDeviceList()
            return
        }

        let driverConnected: Bool
        if let drv = activeDriver as? SonyMDRDriver {
            driverConnected = await drv.isConnected
        } else if let drv = activeDriver as? NothingNTLinkDriver {
            driverConnected = await drv.isConnected
        } else {
            driverConnected = false
        }

        if !driverConnected {
            phase = .connecting
            do {
                try await attachMatchingDriver(for: device, address: newAddress, name: devName)
            } catch LinkError.noControlService {
                trace("no supported vendor control service -> audio only")
                skipAddress = newAddress
                activeDriverName = nil
                activeRFCOMMChannel = nil
                phase = .audioOnly
                if let sysBat = SystemBatteryReader.readBattery(forAddress: newAddress, name: devName) {
                    battery = sysBat
                    batterySource = "macOS Bluetooth"
                }
                refreshDeviceList()
                return
            } catch {
                trace("connect failed (will retry): \(error)")
                // Show macOS battery if available while retrying control channel.
                if let sysBat = SystemBatteryReader.readBattery(forAddress: newAddress, name: devName) {
                    battery = sysBat
                    batterySource = "macOS Bluetooth"
                }
                return
            }
        }
        await refreshSnapshot()
    }

    private func attachMatchingDriver(for device: IOBluetoothDevice, address: String, name: String) async throws {
        driverGeneration += 1
        let generation = driverGeneration
        let services = try await RFCOMMTransport.discoverServices(address: address)
        guard driverGeneration == generation else { throw CancellationError() } // headset went away while we were looking
        discoveredServices = services
        let allUUIDs = Set(services.flatMap(\.uuids).map { $0.lowercased() })

        trace("SDP discovered \(services.count) service(s) for \(name)")
        for svc in services {
            let chDesc = svc.rfcommChannel.map { "RFCOMM ch \($0)" } ?? (svc.l2capPSM.map { "L2CAP 0x\(String($0, radix: 16))" } ?? "no channel")
            trace("  service '\(svc.name)' (\(chDesc)): \(svc.uuids.joined(separator: ", "))")
        }

        let identity = DeviceIdentity(
            displayName: name,
            bluetoothAddress: address,
            formFactor: DeviceFormFactor.infer(name: name, minorClass: UInt32(device.deviceClassMinor))
        )

        let driver: any HeadphoneDriver
        let matchedChannel: UInt8?

        if allUUIDs.contains(SonyFrameCodec.serviceUUIDv2) {
            matchedChannel = services.first(where: { $0.rfcommChannel != nil && $0.uuids.contains(SonyFrameCodec.serviceUUIDv2) })?.rfcommChannel
            driver = SonyMDRDriver(
                onTrace: { msg in trace("sony: \(msg)") },
                onUnsolicited: { [weak self] snap in
                    Task { @MainActor [weak self] in
                        if let self, self.driverGeneration == generation { self.applyUnsolicitedSnapshot(snap) }
                    }
                },
                transportFactory: { id in
                    guard let addr = id.bluetoothAddress else { throw DriverError.transportUnavailable("no address") }
                    return try await RFCOMMTransport.open(address: addr, serviceUUID: SonyFrameCodec.serviceUUIDv2, prediscovered: services)
                }
            )
        } else if allUUIDs.contains(NothingFrameCodec.serviceUUID) {
            matchedChannel = services.first(where: { $0.rfcommChannel != nil && $0.uuids.contains(NothingFrameCodec.serviceUUID) })?.rfcommChannel
            driver = NothingNTLinkDriver(
                onTrace: { msg in trace("nothing: \(msg)") },
                onUnsolicited: { [weak self] snap in
                    Task { @MainActor [weak self] in
                        if let self, self.driverGeneration == generation { self.applyUnsolicitedSnapshot(snap) }
                    }
                },
                transportFactory: { id in
                    guard let addr = id.bluetoothAddress else { throw DriverError.transportUnavailable("no address") }
                    return try await RFCOMMTransport.open(address: addr, serviceUUID: NothingFrameCodec.serviceUUID, prediscovered: services)
                }
            )
        } else {
            throw LinkError.noControlService
        }

        let caps: HeadphoneCapabilities
        do {
            try await driver.connect(to: identity)
            caps = try await driver.readCapabilities()
        } catch {
            await driver.disconnect() // never leave a half-open control channel behind
            throw error
        }
        guard driverGeneration == generation else {
            await driver.disconnect() // disconnected while connecting: don't resurrect it
            throw CancellationError()
        }
        activeDriver = driver
        activeDriverName = driver.displayName
        activeRFCOMMChannel = matchedChannel
        noiseModes = caps.noiseModes
        ambientRange = (caps.ambientLevelRange?.minimum ?? 0)...(caps.ambientLevelRange?.maximum ?? 20)
        supportsVoiceFocus = caps.support(for: .ambientVoiceFocus) != nil
        supportsLowLatency = caps.support(for: .lowLatencyMode) != nil
        supportsUltMode = caps.support(for: .ultMode) != nil
        supportsUltButton = caps.support(for: .buttonSoundEffects) != nil
        eqPresets = caps.equalizerPresets
        eqBandLabels = caps.equalizerBandLabels
        eqRange = (caps.equalizerRange?.minimum ?? -10)...(caps.equalizerRange?.maximum ?? 10)
        verifiedOnThisModel = !caps.features.contains { $0.confidence == .protocolKnown }
        trace("driver attached: \(driver.displayName), modes=\(noiseModes.map(\.rawValue))")
    }

    private func refreshSnapshot() async {
        guard let activeDriver else { return }
        do {
            let snapshot = try await activeDriver.readSnapshot()
            applySnapshot(snapshot)
            phase = .ready
            refreshDeviceList()
        } catch {
            trace("snapshot refresh failed: \(error)")
            await activeDriver.disconnect()
            self.activeDriver = nil
            phase = .connecting
        }
    }

    private func applySnapshot(_ snapshot: HeadphoneSnapshot) {
        if let bat = snapshot.battery {
            battery = bat
            batterySource = activeDriverName ?? "Headset"
        } else if let addr = activeAddress, let sysBat = SystemBatteryReader.readBattery(forAddress: addr, name: name) {
            battery = sysBat
            batterySource = "macOS Bluetooth"
        }
        if acceptsReported(snapshot.noiseMode) {
            noiseMode = snapshot.noiseMode
            if snapshot.noiseMode == .transparency, let level = snapshot.ambientLevel, ambientTask == nil, ambientHold.accepts(level) {
                ambientLevel = level
            }
        }
        if let eq = snapshot.equalizer {
            if eqPresetHold.accepts(eq.preset) { eqPreset = eq.preset }
            if !eqEditing, eqTask == nil, eqBandsHold.accepts(eq.bands) { eqBands = eq.bands }
        }
        if let ult = snapshot.ultMode, ultHold.accepts(ult) {
            // Changed on the headset itself (its button), not by this app: tell the user, as for a noise-mode change.
            let changedOnHeadset = ultMode != nil && ultMode != ult
            ultMode = ult
            if changedOnHeadset, settings.showConnectionHUD { ConnectionMonitor.shared.showHUD(store: self, reason: .ultChanged(ult)) }
        }
        if let slots = snapshot.ultButton, ultSlotsHold.accepts(slots) { ultSlots = slots }
        if let vf = snapshot.voiceFocus, voiceHold.accepts(vf) { voiceFocus = vf }
        if let ll = snapshot.lowLatency, lowLatencyHold.accepts(ll) { lowLatency = ll }
        checkLowBattery()
    }

    private func applyUnsolicitedSnapshot(_ snapshot: HeadphoneSnapshot) {
        let prevMode = noiseMode
        applySnapshot(snapshot)
        refreshDeviceList()
        if let newMode = noiseMode, newMode != prevMode, settings.showConnectionHUD {
            ConnectionMonitor.shared.showHUD(store: self, reason: .modeChanged(newMode))
        }
    }

    private func checkLowBattery() {
        guard settings.lowBatteryAlerts,
              let addr = activeAddress,
              let level = battery?.primaryLevel,
              !(battery?.anyCharging ?? false),
              level <= settings.lowBatteryThreshold else { return }
        let norm = Self.normalize(addr)
        guard lowBatteryNotifiedAddresses.insert(norm).inserted else { return }
        ConnectionMonitor.shared.showHUD(store: self, reason: .lowBattery(level: level))
    }

    private func lostHeadset() async {
        driverGeneration += 1
        await activeDriver?.disconnect()
        activeDriver = nil
        activeDriverName = nil
        activeRFCOMMChannel = nil
        discoveredServices = []
        activeAddress = nil
        skipAddress = nil
        battery = nil
        batterySource = nil
        noiseMode = nil
        noiseModes = []
        supportsVoiceFocus = false
        supportsLowLatency = false
        eqPresets = []; eqBandLabels = []; eqPreset = nil; eqBands = []
        ultMode = nil; ultSlots = []; supportsUltMode = false; supportsUltButton = false
        phase = .none
    }

    private func preferredConnectedBluetoothDevice() -> IOBluetoothDevice? {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let audio = paired.filter { $0.isConnected() && Self.isAudioBluetoothDevice($0) }
        if let selectedDeviceID,
           let match = audio.first(where: { Self.normalize($0.addressString ?? "") == selectedDeviceID }) {
            return match
        }
        if let activeAddress,
           let match = audio.first(where: { Self.normalize($0.addressString ?? "") == Self.normalize(activeAddress) }) {
            return match
        }
        return audio.first
    }

    static func isAudioBluetoothDevice(_ device: IOBluetoothDevice) -> Bool {
        if device.deviceClassMajor == 0x04 { return true }
        // Some BLE/hybrid audio devices report unspecified major class; check audio name keywords as fallback.
        let n = (device.name ?? "").lowercased()
        let audioHints = ["airpods", "beats", "ult wear", "wh-", "wf-", "buds", "ear (", "headphone", "quietcomfort", "speaker", "sound outdoor", "px7", "px8"]
        return audioHints.contains { n.contains($0) }
    }

    static func normalize(_ address: String) -> String {
        address.lowercased().replacingOccurrences(of: ":", with: "-")
    }

    // MARK: Intent hold
    // After you pick a mode the headset takes a moment to switch, and during that window the 4-second poll and the
    // headset's own notifications still report the OLD mode. Applying those makes the selector jump back and forth.
    // So your choice is held until the headset reports it (or the hold expires, or the write fails).

    @ObservationIgnored private var heldMode: NoiseControlMode?
    @ObservationIgnored private var holdExpires = Date.distantPast

    private func hold(_ mode: NoiseControlMode?, for seconds: TimeInterval) {
        heldMode = mode
        holdExpires = Date().addingTimeInterval(seconds)
    }

    /// True when a reported mode may overwrite what the screen shows.
    private func acceptsReported(_ reported: NoiseControlMode?) -> Bool {
        guard let held = heldMode, Date() < holdExpires else { heldMode = nil; return true }
        if reported == held { heldMode = nil; return true }
        return false
    }

    // MARK: Commands (optimistic UI, rolled back if the headset doesn't confirm)

    func select(_ mode: NoiseControlMode) {
        guard mode != noiseMode else { return }
        let previous = noiseMode
        noiseMode = mode
        hold(mode, for: 4)
        if demo { return }
        run(rollback: { self.heldMode = nil; self.noiseMode = previous }, settled: { self.hold(mode, for: 0.8) }) { driver in
            try await driver.perform(.setNoiseMode(mode))
        }
    }

    func commitAmbientLevel() {
        ambientTask?.cancel()
        let level = ambientLevel
        let previous = noiseMode
        noiseMode = .transparency
        hold(.transparency, for: 4)
        if demo { return }
        ambientTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.ambientHold.set(level, for: 4)
            self.run(rollback: { self.heldMode = nil; self.ambientHold.clear(); self.noiseMode = previous },
                     settled: { self.hold(.transparency, for: 0.8); self.ambientHold.set(level, for: 0.8) }) { driver in
                try await driver.perform(.setAmbientLevel(level))
            }
            self.ambientTask = nil
        }
    }

    func setUlt(_ mode: UltMode) {
        guard mode != ultMode else { return }
        let previous = ultMode
        ultMode = mode
        ultHold.set(mode, for: 4)
        if demo { return }
        run(rollback: { self.ultHold.clear(); self.ultMode = previous }, settled: { self.ultHold.set(mode, for: 0.8) }) { driver in
            try await driver.perform(.setUltMode(mode))
        }
    }

    func setUltSlot(_ id: String, enabled: Bool) {
        guard let index = ultSlots.firstIndex(where: { $0.id == id }), ultSlots[index].enabled != enabled else { return }
        let previous = ultSlots
        ultSlots[index].enabled = enabled
        let wanted = ultSlots
        ultSlotsHold.set(wanted, for: 4)
        if demo { return }
        run(rollback: { self.ultSlotsHold.clear(); self.ultSlots = previous }, settled: { self.ultSlotsHold.set(wanted, for: 0.8) }) { driver in
            try await driver.perform(.setButtonSoundEffect(id: id, enabled: enabled))
        }
    }

    func selectEqPreset(_ id: String) {
        guard id != eqPreset else { return }
        let previous = (eqPreset, eqBands)
        eqPreset = id
        eqPresetHold.set(id, for: 4)
        if demo { return }
        run(rollback: { self.eqPresetHold.clear(); (self.eqPreset, self.eqBands) = previous },
            settled: { self.eqPresetHold.set(id, for: 0.8) }) { driver in
            try await driver.perform(.setEqualizerPreset(id))
        }
    }

    /// Live edit while dragging: moves one band and flips the preset to Custom. Nothing is sent until `commitEqBands`.
    func setEqBand(_ index: Int, to value: Int) {
        guard eqBands.indices.contains(index) else { return }
        let clamped = min(max(value, eqRange.lowerBound), eqRange.upperBound)
        guard eqBands[index] != clamped else { return }
        eqEditing = true
        eqBands[index] = clamped
        eqPreset = "custom"
    }

    func commitEqBands() {
        eqEditing = false
        let bands = eqBands
        eqTask?.cancel()
        eqPresetHold.set("custom", for: 4)
        eqBandsHold.set(bands, for: 4)
        if demo { return }
        let previous = (eqPreset, eqBands)
        eqTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220)) // let a quick series of drags become one write
            guard !Task.isCancelled, let self else { return }
            self.run(rollback: { self.eqPresetHold.clear(); self.eqBandsHold.clear(); (self.eqPreset, self.eqBands) = previous },
                     settled: { self.eqPresetHold.set("custom", for: 0.8); self.eqBandsHold.set(bands, for: 0.8) }) { driver in
                try await driver.perform(.setEqualizerBands(bands.map(Double.init)))
            }
            self.eqTask = nil
        }
    }

    func resetEqBands() {
        eqBands = Array(repeating: 0, count: eqBands.count)
        eqPreset = "custom"
        commitEqBands()
    }

    func setVoiceFocus(_ enabled: Bool) {
        let previous = voiceFocus
        voiceFocus = enabled
        if demo { return }
        voiceHold.set(enabled, for: 4)
        run(rollback: { self.voiceHold.clear(); self.voiceFocus = previous }, settled: { self.voiceHold.set(enabled, for: 0.8) }) { driver in
            try await driver.perform(.setVoiceFocus(enabled))
        }
    }

    func setLowLatency(_ enabled: Bool) {
        let previous = lowLatency
        lowLatency = enabled
        if demo { return }
        lowLatencyHold.set(enabled, for: 4)
        run(rollback: { self.lowLatencyHold.clear(); self.lowLatency = previous }, settled: { self.lowLatencyHold.set(enabled, for: 0.8) }) { driver in
            try await driver.perform(.setLowLatency(enabled))
        }
    }

    private func run(rollback: @escaping () -> Void, settled: (() -> Void)? = nil,
                     _ work: @escaping (any HeadphoneDriver) async throws -> Void) {
        guard !demo else { return }
        guard let driver = activeDriver else { rollback(); return }
        commandSerial += 1
        let serial = commandSerial
        Task {
            inflight += 1
            defer { inflight -= 1 }
            do {
                try await work(driver)
                settled?() // the driver already read the new state back from the headset; absorb one late notification
                await refreshSnapshot()
            } catch {
                if serial == commandSerial { rollback() } // a newer choice must not be undone by an older failure
                show(error.localizedDescription)
            }
        }
    }

    func show(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.notice = nil }
        }
    }
}

/// Objective-C target for IOBluetooth connect & disconnect callbacks.
private final class BluetoothNotificationProxy: NSObject {
    private let onConnect: (IOBluetoothDevice) -> Void
    private let onDisconnect: (String) -> Void

    init(onConnect: @escaping (IOBluetoothDevice) -> Void, onDisconnect: @escaping (String) -> Void) {
        self.onConnect = onConnect
        self.onDisconnect = onDisconnect
    }

    @objc func deviceConnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onConnect(device)
    }

    @objc func deviceDisconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onDisconnect(device.addressString ?? "")
    }
}

/// "I just asked for this" memory. Until the headset reports the requested value (or it expires), stale reports are
/// ignored so a control doesn't flicker back to its old state while the headset is still switching.
private struct Hold<T: Equatable> {
    private var value: T?
    private var expires = Date.distantPast

    mutating func set(_ v: T, for seconds: TimeInterval) { value = v; expires = Date().addingTimeInterval(seconds) }
    mutating func clear() { value = nil }

    /// True when a reported value may overwrite what's on screen.
    mutating func accepts(_ reported: T?) -> Bool {
        guard let held = value, Date() < expires else { value = nil; return true }
        if reported == held { value = nil; return true }
        return false
    }
}
#endif
