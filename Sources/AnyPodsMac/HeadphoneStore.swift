#if os(macOS)
import AppKit
import Foundation
@preconcurrency import IOBluetooth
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
    private(set) var activeTransportKind: TransportKind?
    private(set) var activeRFCOMMChannel: UInt8?
    private(set) var discoveredServices: [DiscoveredSDPService] = []
    private(set) var battery: BatterySnapshot?
    private(set) var batterySource: String?
    private(set) var noiseMode: NoiseControlMode?
    private(set) var noiseModes: [NoiseControlMode] = []
    private(set) var ambientRange = 0...20
    private(set) var voiceFocus: Bool = false
    private(set) var supportsAmbientLevel = false
    private(set) var supportsVoiceFocus: Bool = false
    private(set) var lowLatency: Bool = false
    private(set) var supportsLowLatency: Bool = false

    // Equalizer: presets and a custom curve, both kept. `eqBands` is bass first, then the graphic bands.
    private(set) var eqPresets: [EqualizerPreset] = []
    private(set) var eqBandLabels: [String] = []
    private(set) var eqRange: ClosedRange<Int> = -10...10
    var eqPreset: String?   // set by preset picks, band edits and sound profiles
    var eqBands: [Int] = []
    /// Band currently being dragged (UI state; kept here because this toolchain can't expand SwiftUI's @State macro).
    var eqActiveBand: Int?
    var supportsEqualizer: Bool { deviceControls.equalizerConfiguration != nil || !eqPresets.isEmpty }

    // ULT Power Sound (Sony ULT-class headphones).
    private(set) var ultMode: UltMode?
    private(set) var ultSlots: [SoundEffectSlot] = []
    private(set) var supportsUltMode = false
    private(set) var supportsUltButton = false

    private(set) var notice: String?
    private(set) var verifiedOnThisModel = true
    var ambientLevel = 10

    let deviceControls = DeviceControlsState()

    let audio = AudioRouteManager.shared
    let settings = AppSettings.shared
    let diagnostics = DiagnosticLog.shared

    var activeDevice: PairedAudioDevice? {
        if let activeAddress, let dev = devices.first(where: { $0.id == Self.normalize(activeAddress) }) {
            return dev
        }
        return devices.first(where: \.isConnected)
    }

    /// True when the UI should show nothing headset-related: the setting is on and no paired device is connected.
    var hidesHeadset: Bool { settings.hideWhenDisconnected && !devices.contains(where: \.isConnected) }

    /// The device the Settings window is about: none while `hidesHeadset`, so no stale paired device with a Connect button.
    var shownDevice: PairedAudioDevice? { hidesHeadset ? nil : selectedDevice }

    var selectedDevice: PairedAudioDevice? {
        if let selectedDeviceID, let dev = devices.first(where: { $0.id == selectedDeviceID }) {
            return dev
        }
        return activeDevice ?? devices.first
    }

    var connectedDevices: [PairedAudioDevice] { devices.filter(\.isConnected) }
    var disconnectedDevices: [PairedAudioDevice] { devices.filter { !$0.isConnected } }

    @ObservationIgnored private var activeDriver: (any HeadphoneDriver)?
    @ObservationIgnored private let driverCoordinator = DriverCoordinator()
    @ObservationIgnored private var skipAddress: String?
    @ObservationIgnored private var started = false
    /// One-shot reconnect timer. There is no repeating timer anywhere: nothing runs while nothing is happening.
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var retryDelay: Double = 3
    @ObservationIgnored private var lastPoll = Date.distantPast
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var screenAsleep = false
    @ObservationIgnored private var lastCaps: HeadphoneCapabilities?
    var currentCapabilities: HeadphoneCapabilities? { lastCaps }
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
    var isDemoMode: Bool { demo }
    @ObservationIgnored private var connectToken: IOBluetoothUserNotification?
    @ObservationIgnored private var disconnectTokens: [String: IOBluetoothUserNotification] = [:]
    @ObservationIgnored private var connectingIDs: Set<String> = []

    let nearby = NearbyPairing()
    /// The paired device whose case just opened, while it is still expected to connect without being asked.
    private var waitingForAutoConnect: String?
    func isWaitingForAutoConnect(_ device: PairedAudioDevice) -> Bool { waitingForAutoConnect == device.id && !device.isConnected }
    let sceneStore = SceneStore()
    let batteryMonitor = BatteryAlertMonitor()

    func start() {
        guard !started else { return }
        started = true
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
        settings.onPopupsChanged = { [weak self] in self?.updateNearbyScanning() }

        if ProcessInfo.processInfo.environment["ANYPODS_DEMO"] != nil {
            loadDemo(DemoFixtures.make())
            return
        }

        registerBluetoothNotifications()
        refreshDeviceList()

        nearby.onCandidate = { [weak self] headset in
            guard let self, self.settings.showConnectionHUD else { return }
            ConnectionMonitor.shared.showHUD(store: self, reason: .nearby(headset))
        }
        nearby.onWithdrawn = { ConnectionMonitor.shared.dismissNearby() }
        nearby.onPaired = { [weak self] device in
            self?.selectedDeviceID = Self.normalize(device.addressString ?? "")
            self?.show("Paired with \(device.name ?? "your headphones")")
        }
        nearby.onCaseOpened = { [weak self] name, battery in
            guard let self, self.settings.showConnectionHUD else { return }
            self.refreshDeviceList()   // the cached list can be a few seconds old; ask the system now
            if self.pairedDevice(matching: name)?.isConnected == true { return }   // already connected: nothing to offer
            // A paired device usually connects by itself about a second after the lid opens. Its card is up from the first
            // moment, says so, and turns into the connected card. Connect is offered only if that has not happened.
            let paired = self.pairedDevice(matching: name)
            self.waitingForAutoConnect = paired?.id
            ConnectionMonitor.shared.showHUD(store: self, reason: .caseOpened(name: name, battery: battery))
            guard let paired else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(2600))
                guard let self, self.waitingForAutoConnect == paired.id else { return }
                self.refreshDeviceList()
                self.waitingForAutoConnect = nil
            }
        }
        observeSleepAndWake()
        updateNearbyScanning()
        tickSoon(after: 0)   // first attach; from here on, only events wake this up
    }

    // MARK: Global Hotkeys

    private func setupHotkeys() {
        HotkeyManager.shared.onCycleNoiseMode = { [weak self] in
            self?.cycleNoiseMode()
        }
        HotkeyManager.shared.onShowHUD = { [weak self] in
            guard let self else { return }
            ConnectionMonitor.shared.showHUD(store: self, reason: .manual, userInitiated: true)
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
        ConnectionMonitor.shared.showHUD(store: self, reason: .modeChanged(next), userInitiated: true)
    }

    private func loadDemo(_ fixture: DemoFixtures.State) {
        demo = true
        devices = fixture.devices
        applyCapabilities(fixture.capabilities)
        ultMode = fixture.ultMode
        ultSlots = fixture.ultSlots
        eqPreset = fixture.eqPreset
        eqBands = fixture.eqBands
        deviceControls.setDemoData(bindings: fixture.buttonBindings, multipoint: fixture.multipoint, bassBoost: fixture.bassBoost)
        if ProcessInfo.processInfo.environment["ANYPODS_DEMO_PEQ"] != nil {
            deviceControls.parametricBands = [
                PEQBand(filterType: .lowShelf, frequencyHz: 80, gainDb: 4.5, qFactor: 0.7),
                PEQBand(filterType: .peaking, frequencyHz: 250, gainDb: -2.5, qFactor: 1.2),
                PEQBand(filterType: .peaking, frequencyHz: 1000, gainDb: 1.5, qFactor: 1.0),
                PEQBand(filterType: .peaking, frequencyHz: 3200, gainDb: 3.0, qFactor: 2.0),
                PEQBand(filterType: .peaking, frequencyHz: 6000, gainDb: -4.0, qFactor: 3.5),
                PEQBand(filterType: .highShelf, frequencyHz: 12000, gainDb: 2.0, qFactor: 0.7),
            ]
        }
        deviceControls.setNoiseState(.anc(level: ProcessInfo.processInfo.environment["ANYPODS_DEMO_BUDS"] != nil ? 2 : nil, adaptive: false, windReduction: false))
        selectedDeviceID = fixture.activeID
        activeAddress = fixture.activeID
        name = fixture.activeName
        activeDriverName = fixture.driverName
        activeTransportKind = .rfcomm
        activeRFCOMMChannel = fixture.rfcommChannel
        battery = fixture.battery
        batterySource = fixture.driverName
        noiseMode = .noiseCancellation
        ambientLevel = 12
        voiceFocus = false
        verifiedOnThisModel = false
        discoveredServices = fixture.services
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
    @ObservationIgnored private var lastConnectHUD: [String: Date] = [:]

    // MARK: Last known noise control, per device. The connect card opens with this at once; the real reading replaces it.
    private struct NoiseMemory: Codable { var modes: [String]; var mode: String? }
    @ObservationIgnored private lazy var noiseMemory: [String: NoiseMemory] = {
        (UserDefaults.standard.data(forKey: "hh.noiseMemory")).flatMap { try? JSONDecoder().decode([String: NoiseMemory].self, from: $0) } ?? [:]
    }()

    /// What this device offered and showed the last time it was connected, found by its Bluetooth name.
    func rememberedNoise(forName name: String?) -> (modes: [NoiseControlMode], mode: NoiseControlMode?)? {
        guard let id = pairedDevice(matching: name)?.id, let m = noiseMemory[id], !m.modes.isEmpty else { return nil }
        return (m.modes.compactMap(NoiseControlMode.init(rawValue:)), m.mode.flatMap(NoiseControlMode.init(rawValue:)))
    }

    private func rememberNoise() {
        guard let addr = activeAddress, !noiseModes.isEmpty else { return }
        let entry = NoiseMemory(modes: noiseModes.map(\.rawValue), mode: noiseMode?.rawValue)
        let id = Self.normalize(addr)
        guard noiseMemory[id]?.modes != entry.modes || noiseMemory[id]?.mode != entry.mode else { return }
        noiseMemory[id] = entry
        if let data = try? JSONEncoder().encode(noiseMemory) { UserDefaults.standard.set(data, forKey: "hh.noiseMemory") }
    }
    /// The first reads after a connect (noise mode, ULT) are not changes the user made: they never get their own popup.
    @ObservationIgnored private var lastConnectAt: Date = .distantPast
    @ObservationIgnored private let launchedAt = Date()
    @ObservationIgnored private var secondEventPending = Set<String>()
    private var connectIsSettling: Bool { Date().timeIntervalSince(lastConnectAt) < 12 }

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
        retryDelay = 3   // something happened: retrying is worth it again
        refreshDeviceList()

        if selectedDeviceID == nil || devices.first(where: { $0.id == selectedDeviceID })?.isConnected != true {
            selectedDeviceID = norm
        }

        // macOS already knows the battery: show it in the notification now instead of waiting for the headset's own reply.
        if selectedDeviceID == norm, let known = SystemBatteryReader.readBattery(forAddress: addr, name: devName) {
            battery = known
            batterySource = "macOS Bluetooth"
            trace("battery source: \(batterySource ?? "-") \(String(describing: battery))")
        }

        lastConnectAt = Date()
        // macOS reports one connect event per Bluetooth profile (three within 130 ms for one pair of earbuds): one popup.
        let firstEvent = Date().timeIntervalSince(lastConnectHUD[norm] ?? .distantPast) > 15
        if firstEvent { lastConnectHUD[norm] = Date() }
        // Right after launch macOS replays a connect event for every headset that was already connected: not news.
        let replayedAtLaunch = Date().timeIntervalSince(launchedAt) < 3
        if replayedAtLaunch { trace("connect event is a launch replay: no popup") }
        if settings.showConnectionHUD, firstEvent, !replayedAtLaunch {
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

        // These earbuds only answer on the control channel once macOS reports its SECOND connect event (about 0.6 to 0.9 s
        // after the first). An open before that hangs for 10 s and every retry after it fails until the lid is closed
        // (seen on a real Buds Air 5 Pro). So wait for the second event, or 1.2 s, whichever comes first.
        if HeadphoneBrand.infer(fromName: devName) == .realme {
            let isSecond = secondEventPending.remove(norm) != nil
            if isSecond { await tick() } else {
                secondEventPending.insert(norm)
                tickSoon(after: 1.2)
                Task { @MainActor [weak self] in try? await Task.sleep(for: .seconds(3)); self?.secondEventPending.remove(norm) }
            }
            return
        }
        await tick()
    }

    private func handleDeviceDisconnected(address: String) async {
        let norm = Self.normalize(address)
        disconnectTokens.removeValue(forKey: norm)
        batteryMonitor.reset(for: norm)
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
        if list != devices { devices = list }   // no redraw of every surface for an unchanged list
        updateNearbyScanning()

        // Keep active headset's fallback battery updated even for audio-only devices (AirPods/Beats/realme).
        if let active = activeDevice, phase == .audioOnly || battery == nil, let sysBat = active.battery {
            battery = sysBat
            batterySource = active.batterySource
            trace("battery source: \(batterySource ?? "-") \(String(describing: battery)) (device list fallback)")
        }
        checkLowBattery()
    }

    /// The paired device whose Bluetooth name matches what the earbuds advertise (the advert has no address we can trust).
    func pairedDevice(matching name: String?) -> PairedAudioDevice? {
        guard let name = name?.lowercased(), !name.isEmpty else { return nil }
        return devices.first { $0.name.lowercased() == name }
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
            self.retryDelay = 3
            // CoreAudio publishes the new route a moment after the link comes up: take it as soon as it is there.
            for _ in 0..<15 {
                self.audio.refreshAll()
                if self.audio.outputDevice(matchingName: target.name, address: target.address) != nil { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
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
        retryDelay = 3
        Task { @MainActor in
            await activeDriver?.disconnect()
            activeDriver = nil
            await tick()
        }
    }

    // MARK: Event-driven supervision (no polling)
    //
    // What wakes this up: the OS connect/disconnect notifications, a driver reporting its link dropped, wake from sleep,
    // the user opening the panel or window, and a one-shot exponential-backoff retry after a failed connect.
    // What never does: a repeating timer. A timer that polls keeps the CPU and the Bluetooth radio busy for nothing.

    func tickSoon(after seconds: Double) {
        guard !asleep else { return }
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            // Tolerance lets macOS coalesce this wake-up with others instead of waking the CPU just for us.
            try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(max(0.2, seconds / 4)))
            guard !Task.isCancelled else { return }
            await self?.tick()
        }
    }

    private func scheduleRetry() {
        guard let wait = EnergyPolicy.retryWait(retryDelay) else {
            trace("control channel still refused: no more retries until a connect, wake or panel open")
            phase = .audioOnly   // stop saying "Opening control channel…" (and pulsing) when nothing is being opened
            return
        }
        tickSoon(after: wait)
        retryDelay *= 2
    }

    /// The user looked: refresh once if the data is old. Replaces polling in the background.
    func refreshIfStale() {
        guard !demo, !asleep, Date().timeIntervalSince(lastPoll) > 60 else { return }
        retryDelay = 3
        Task { await tick() }
    }

    private func observeSleepAndWake() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.asleep = true
                self.retryTask?.cancel()
                self.updateNearbyScanning()
            }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.asleep = false
                self.screenAsleep = false
                self.retryDelay = 3
                self.updateNearbyScanning()
                self.tickSoon(after: 2)   // the radio needs a moment after wake; the OS connect event usually beats this
            }
        }
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.screenAsleep = true
                self.updateNearbyScanning()
            }
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.screenAsleep = false
                self.updateNearbyScanning()
            }
        }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateNearbyScanning()
            }
        }
    }

    /// Adverts are listened for only when a card could show (see `EnergyPolicy`); a connected speaker does not count as
    /// headphones. The heavier search for a headset in pairing mode also needs nothing at all to be connected.
    func updateNearbyScanning() {
        nearby.allowsInquiry = !devices.contains { $0.isConnected }
        nearby.setActive(!demo && EnergyPolicy.shouldListenForAdverts(
            popupsOn: settings.showConnectionHUD,
            headphonesConnected: devices.contains { $0.isConnected && $0.formFactor != .speaker },
            asleep: asleep, screenAsleep: screenAsleep, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled))
    }

    // MARK: Driver Supervision

    private func tick() async {
        guard !busy, !demo, !ticking else { return }
        ticking = true
        defer { ticking = false }
        refreshDeviceList()

        guard let device = preferredConnectedBluetoothDevice() else {
            trace("tick: no connected audio device")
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

        let driverConnected = await activeDriver?.isConnected ?? false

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
                trace("connect failed (retry in \(Int(retryDelay))s): \(error)")
                // Show macOS battery if available while retrying control channel.
                if let sysBat = SystemBatteryReader.readBattery(forAddress: newAddress, name: devName) {
                    battery = sysBat
                    batterySource = "macOS Bluetooth"
                }
                scheduleRetry()
                return
            }
        }
        retryDelay = 3
        // Changes arrive as notifications; reading again is only for a first look or after a long gap.
        if phase != .ready || Date().timeIntervalSince(lastPoll) > 60 { await refreshSnapshot() }
    }

    private func attachMatchingDriver(for device: IOBluetoothDevice, address: String, name: String) async throws {
        driverGeneration += 1
        let generation = driverGeneration
        MediaPlaybackController.shared.reset()

        let callbacks = DriverCallbacks(
            trace: { msg in trace("driver: \(msg)") },
            onUnsolicitedSnapshot: { [weak self] snap in
                Task { @MainActor [weak self] in
                    if let self, self.driverGeneration == generation { self.applyUnsolicitedSnapshot(snap) }
                }
            }
        )

        let attached = try await driverCoordinator.attach(
            device: device,
            address: address,
            name: name,
            callbacks: callbacks
        )
        guard driverGeneration == generation else {
            await attached.driver.disconnect()
            throw CancellationError()
        }

        discoveredServices = attached.services
        activeDriver = attached.driver
        activeDriverName = attached.driver.displayName
        activeTransportKind = attached.transportKind
        activeRFCOMMChannel = attached.rfcommChannel
        applyCapabilities(attached.capabilities)
        trace("driver attached via \(attached.transportKind.rawValue): \(attached.driver.displayName), modes=\(noiseModes.map(\.rawValue))")
    }

    private func applyCapabilities(_ caps: HeadphoneCapabilities) {
        lastCaps = caps
        deviceControls.apply(capabilities: caps)
        let visible = Set(caps.userVisibleFeatures)
        noiseModes = caps.noiseModes
        ambientRange = (caps.ambientLevelRange?.minimum ?? 0)...(caps.ambientLevelRange?.maximum ?? 20)
        supportsAmbientLevel = visible.contains(.ambientLevel)
        supportsVoiceFocus = visible.contains(.ambientVoiceFocus)
        supportsLowLatency = visible.contains(.lowLatencyMode)
        supportsUltMode = visible.contains(.ultMode)
        supportsUltButton = visible.contains(.buttonSoundEffects)
        eqPresets = caps.equalizerPresets
        eqBandLabels = caps.equalizerBandLabels
        eqRange = (caps.equalizerRange?.minimum ?? -10)...(caps.equalizerRange?.maximum ?? 10)
        verifiedOnThisModel = !caps.features.contains { $0.confidence == .protocolKnown }
        rememberNoise()
    }

    private func refreshSnapshot() async {
        guard let activeDriver else { return }
        lastPoll = Date()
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
            scheduleRetry()
        }
    }

    private func applySnapshot(_ snapshot: HeadphoneSnapshot) {
        if let bat = snapshot.battery {
            // The driver is the only source while it reports: merge by part with its own earlier reading, never with macOS's.
            let driverSource = activeDriverName ?? "Headset"
            let previous = batterySource == driverSource ? battery : nil
            battery = bat.merged(over: previous)
            batterySource = driverSource
        } else if let addr = activeAddress, let sysBat = SystemBatteryReader.readBattery(forAddress: addr, name: name) {
            battery = sysBat
            batterySource = "macOS Bluetooth"
        }
        trace("battery source: \(batterySource ?? "-") \(String(describing: battery))")
        let acceptedNoise = acceptsReported(snapshot.noiseMode)
        if acceptedNoise {
            noiseMode = snapshot.noiseMode
            if snapshot.noiseMode == .transparency, let level = snapshot.ambientLevel, ambientTask == nil, ambientHold.accepts(level) {
                ambientLevel = level
            }
        }
        if let eq = snapshot.equalizer {
            if eqPresetHold.accepts(eq.preset) { eqPreset = eq.preset }
            if !eqEditing, eqTask == nil, eqBandsHold.accepts(eq.bands) { eqBands = eq.bands }
        }
        deviceControls.apply(snapshot: snapshot, acceptNoise: acceptedNoise)
        rememberNoise()
        if supportsUltMode, let ult = snapshot.ultMode, ultHold.accepts(ult) {
            // Changed on the headset itself (its button), not by this app: tell the user, as for a noise-mode change.
            let changedOnHeadset = ultMode != nil && ultMode != ult
            ultMode = ult
            if changedOnHeadset, settings.showConnectionHUD, !connectIsSettling { ConnectionMonitor.shared.showHUD(store: self, reason: .ultChanged(ult)) }
        }
        if let slots = snapshot.ultButton, ultSlotsHold.accepts(slots) { ultSlots = slots }
        if let vf = snapshot.voiceFocus, voiceHold.accepts(vf) { voiceFocus = vf }
        if let ll = snapshot.lowLatency, lowLatencyHold.accepts(ll) { lowLatency = ll }
        checkLowBattery()
    }

    private func applyUnsolicitedSnapshot(_ snapshot: HeadphoneSnapshot) {
        guard snapshot.connected else {   // the control link dropped: reconnect now, no timer needed to notice
            tickSoon(after: 0.3)
            return
        }
        if let driver = activeDriver {    // background discovery may have added features since attach
            Task { @MainActor [weak self] in
                guard let self, let caps = try? await driver.readCapabilities(), caps != self.lastCaps else { return }
                self.applyCapabilities(caps)
            }
        }
        let prevMode = noiseMode
        applySnapshot(snapshot)
        // The earbuds push every few seconds. Update their row only: rebuilding the list re-reads every paired device.
        if let address = activeAddress, let i = devices.firstIndex(where: { $0.id == Self.normalize(address) }), devices[i].battery != battery {
            devices[i].battery = battery
            devices[i].batterySource = batterySource
        }
        if let newMode = noiseMode, let prevMode, newMode != prevMode, settings.showConnectionHUD, !connectIsSettling {
            ConnectionMonitor.shared.showHUD(store: self, reason: .modeChanged(newMode))
        }
    }

    private func checkLowBattery() {
        guard let addr = activeAddress, let bat = battery, !bat.isEmpty else { return }
        let alerts = batteryMonitor.record(bat, for: addr, lowThreshold: settings.lowBatteryThreshold)
        guard settings.lowBatteryAlerts, let top = alerts.min(by: { $0.percent < $1.percent }) else { return }
        ConnectionMonitor.shared.showHUD(
            store: self,
            reason: .lowBattery(unit: top.unit, level: top.percent, isCritical: top.isCritical)
        )
    }

    private func lostHeadset() async {
        driverGeneration += 1
        await activeDriver?.disconnect()
        activeDriver = nil
        activeDriverName = nil
        activeTransportKind = nil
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
        deviceControls.reset()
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
    @ObservationIgnored private var noiseCommandTask: Task<Void, Never>?
    @ObservationIgnored private var noiseCommandSerial = 0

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
        guard let driver = activeDriver else { heldMode = nil; noiseMode = previous; return }
        noiseCommandTask?.cancel()
        noiseCommandSerial += 1
        let serial = noiseCommandSerial
        noiseCommandTask = Task { [weak self] in
            guard let self else { return }
            self.inflight += 1
            defer { self.inflight -= 1 }
            do {
                try await driver.perform(.setNoiseMode(mode))
                guard !Task.isCancelled, self.noiseCommandSerial == serial else { return }
                self.heldMode = nil // confirmed by headset read-back; let physical button pushes update immediately
                await self.refreshSnapshot()
            } catch is CancellationError {
                return // superseded by a newer click or cycle
            } catch {
                guard self.noiseCommandSerial == serial else { return }
                self.heldMode = nil
                self.noiseMode = previous
                self.show(error.localizedDescription)
            }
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

    func runCommand(
        onSuccess: @escaping () -> Void,
        onFailure: @escaping (String) -> Void,
        _ work: @escaping (any HeadphoneDriver) async throws -> Void
    ) {
        guard !demo else { onSuccess(); return }
        guard let driver = activeDriver else {
            onFailure(DriverError.notConnected.localizedDescription)
            return
        }
        commandSerial += 1
        let serial = commandSerial
        Task {
            inflight += 1
            defer { inflight -= 1 }
            do {
                try await work(driver)
                onSuccess()
                await refreshSnapshot()
            } catch {
                // Always notify the caller so per-row applying states never stay stuck when rapid writes overlap.
                onFailure(error.localizedDescription)
                if serial == commandSerial { show(error.localizedDescription) }
            }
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
