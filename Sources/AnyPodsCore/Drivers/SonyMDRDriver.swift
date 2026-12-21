import Foundation

/// Sony MDR v2 driver (WH-ULT900N / ULT WEAR, WH-1000XM5 era and newer).
///
/// Session rules:
/// - Sequence numbers start at 0; each device ACK carries the next sequence to use.
/// - Every incoming data frame (Table 1 `0x0C` or Table 2 `0x0E`) is ACKed immediately with `1 &- seq`.
/// - Connect performs ONLY read-only inquiries (`00 00`, `02 00`, `04 01`, `04 02`, `[T1] 06 00`, `[T2] 06 00`,
///   and capability/state reads gated strictly on the advertised FunctionType sets).
/// - All writes are serialized, validated through `SonySafetyGuard`, and confirmed via polled read-back.
public actor SonyMDRDriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "sony.mdr.v2"
    public nonisolated let displayName = "Sony (MDR v2)"

    public static let driverDescriptor = DriverDescriptor(
        id: "sony.mdr.v2",
        displayName: "Sony (MDR v2)",
        brand: .sony,
        transportRequirements: [
            .rfcomm(serviceUUIDs: [SonyFrameCodec.serviceUUIDv2])
        ]
    )

    public nonisolated var descriptor: DriverDescriptor { Self.driverDescriptor }

    public static func registration() -> DriverRegistration {
        DriverRegistration(descriptor: driverDescriptor, confidence: .protocolKnown) { transport, callbacks in
            SonyMDRDriver(onTrace: callbacks.trace, onUnsolicited: callbacks.onUnsolicitedSnapshot) { _ in transport }
        }
    }

    enum Expectation {
        case ack
        case reply(table: UInt8, opcode: UInt8, sub: UInt8?)
    }

    private struct Waiter {
        let expectation: Expectation
        let continuation: CheckedContinuation<[UInt8], Error>
    }

    private let makeTransport: TransportFactory
    let timeout: Duration
    private let onTrace: (@Sendable (String) -> Void)?
    private let onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)?

    var transport: (any ByteTransport)?
    var identity: DeviceIdentity?
    var capabilities: HeadphoneCapabilities?
    var discovery = SonyDiscoveryResult()
    /// What the UI needs to appear. `completeDiscovery` adds the rest in the background after attach.
    var draft = CapabilityDraft()
    /// When state was last read in full. A refresh right after connect then costs nothing on the air.
    var lastFullRead = Date.distantPast
    private var rereadTask: Task<Void, Never>?

    private var readerTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var session = 0
    private var reassembler = SonyFrameReassembler()
    private var nextSequence: UInt8 = 0
    private var waiters: [UUID: Waiter] = [:]
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    // Cached state updated on reads, confirmed writes, and unsolicited notifications.
    var lastAmbientLevel = 10
    var lastVoiceFocus = false
    var cachedBattery: BatterySnapshot?
    var cachedNoise: SonyV2.NoiseState?
    var cachedEq: EqualizerState?
    var cachedEqCap: SonyEqualizer.Capability?
    var cachedBandLabels: [String] = []
    var eqPresetBytes: [String: UInt8] = [:]
    var eqViaUlt = false
    var cachedUlt: SonyEqualizer.UltParamState?
    var cachedUltButton: [SoundEffectSlot]?
    var cachedUltButtonCap: SonyEqualizer.UltButtonCapability?

    var buttonInquiredType: UInt8 = SonyButtons.typeStandard
    var cachedButtonKeys: [SonyButtons.KeyCapability] = []
    var cachedButtonPresetBytes: [UInt8] = []
    var cachedButtonCustomOverrides: [SonyButtons.CustomGestureOverride] = []
    var cachedNcAmbToggleByte: UInt8?

    var multipointInquiredType: UInt8 = SonyMultipoint.typeClassicWithCoD
    var multipointGeneralSettingSlot: UInt8?
    var cachedMultipointEnabled: Bool = true
    var cachedMultipointMaxConnected: Int?
    var cachedMultipointDevices: [MultipointDevice] = []

    var cachedWearStatus: WearStatus?
    var speakToChatType: UInt8 = 0x02
    var cachedSpeakToChat: Bool?
    var autoPowerOffType: UInt8 = SonySystemAndAudio.autoPowerOffTypeTimer
    var cachedAutoPowerOffMinutes: Int?
    var cachedAutoPowerOffLastByte: UInt8 = 0x00
    var cachedPrioritizeQuality: Bool?
    var cachedUpscaling: Bool?
    var safeListeningExposureType: UInt8?
    var cachedSafeListening: SafeListeningState?

    static let optionalReadTimeout: Duration = .milliseconds(350)

    public init(
        timeout: Duration = .seconds(3),
        onTrace: (@Sendable (String) -> Void)? = nil,
        onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)? = nil,
        transportFactory: @escaping TransportFactory
    ) {
        self.timeout = timeout
        self.onTrace = onTrace
        self.onUnsolicited = onUnsolicited
        self.makeTransport = transportFactory
    }

    public nonisolated func canHandle(identity: DeviceIdentity, serviceUUIDs: Set<String>) -> Bool {
        serviceUUIDs.contains { $0.lowercased() == SonyFrameCodec.serviceUUIDv2 }
    }

    public var isConnected: Bool { transport != nil }

    // MARK: - Lifecycle

    public func connect(to identity: DeviceIdentity) async throws {
        await disconnect()
        let link = try await makeTransport(identity)
        session += 1
        let mine = session
        transport = link
        self.identity = identity
        reassembler = SonyFrameReassembler()
        nextSequence = 0
        readerTask = Task { [weak self] in
            for await chunk in link.incoming { await self?.ingest(chunk) }
            await self?.linkDropped(session: mine)
        }
        do {
            try await runHandshakeAndDiscovery()
        } catch {
            await disconnect()
            throw error
        }
        discoveryTask = Task { [weak self] in await self?.completeDiscovery(session: mine) }
    }

    /// Awaits completion of background Tier-2 discovery (model/firmware, buttons, multipoint, wear, safe listening).
    public func waitForCompleteDiscovery() async {
        await discoveryTask?.value
    }

    public func disconnect() async {
        session += 1
        discoveryTask?.cancel()
        discoveryTask = nil
        readerTask?.cancel()
        readerTask = nil
        let link = transport
        dropLink()
        await link?.close()
    }

    private func linkDropped(session reader: Int) {
        guard reader == session else { return }
        dropLink()
        // Say so, so the app can reconnect right now instead of finding out on a timer.
        if let id = identity { onUnsolicited?(HeadphoneSnapshot(identity: id, connected: false)) }
    }

    private func dropLink() {
        transport = nil
        capabilities = nil
        for id in Array(waiters.keys) { finish(id, .failure(DriverError.notConnected)) }
    }

    // MARK: - Read-only Handshake & Runtime Capability Discovery

    private func runHandshakeAndDiscovery() async throws {
        let protoReply = try await exchangeT1(SonyDiscovery.getProtocolInfo, expect: .reply(table: SonyTable1.frameType, opcode: 0x01, sub: nil))
        let protoInfo = SonyDiscovery.parseProtocolInfo(protoReply)

        // Each command costs one Bluetooth round trip (~50 ms: the headset ACKs before it answers), so only what decides
        // which controls exist is asked here. Model name, firmware and the optional features load in `completeDiscovery`.
        var t1Functions: Set<UInt8> = []
        if let reply = try? await exchangeT1(SonyDiscovery.getTable1SupportFunctions, expect: .reply(table: SonyTable1.frameType, opcode: 0x07, sub: 0x00), timeout: Self.optionalReadTimeout),
           let parsed = SonyDiscovery.parseSupportFunctions(reply) {
            t1Functions = parsed
        }

        var t2Functions: Set<UInt8> = []
        if protoInfo?.supportsTable2 != false {
            if let reply = try? await exchangeT2(SonyDiscovery.getTable2SupportFunctions, expect: .reply(table: SonyTable2.frameType, opcode: 0x07, sub: 0x00), timeout: Self.optionalReadTimeout),
               let parsed = SonyDiscovery.parseSupportFunctions(reply) {
                t2Functions = parsed
            }
        }

        discovery = SonyDiscoveryResult(
            protocolVersion: protoInfo?.version ?? 0x0200,
            supportsTable1: protoInfo?.supportsTable1 ?? true,
            supportsTable2: !t2Functions.isEmpty || (protoInfo?.supportsTable2 ?? false),
            modelName: nil,
            firmwareVersion: nil,
            table1Functions: t1Functions,
            table2Functions: t2Functions
        )
        capabilities = await buildCapabilitiesFromDiscovery()
    }

    /// Background tier: model/firmware, buttons, multipoint, audio, safe listening. Runs after the UI is already up.
    private func completeDiscovery(session mine: Int) async {
        guard session == mine, transport != nil else { return }
        let started = Date()
        let note = "Sony MDR v2 protocol-known (not yet hardware-verified on this exact model/firmware)."
        var modelName: String?
        if let reply = try? await exchangeT1(SonyDiscovery.getModelName, expect: .reply(table: SonyTable1.frameType, opcode: 0x05, sub: 0x01), timeout: Self.optionalReadTimeout) {
            modelName = SonyDiscovery.parseDeviceInfoString(reply, expectedType: 0x01)
        }
        var fwVersion: String?
        if let reply = try? await exchangeT1(SonyDiscovery.getFirmwareVersion, expect: .reply(table: SonyTable1.frameType, opcode: 0x05, sub: 0x02), timeout: Self.optionalReadTimeout) {
            fwVersion = SonyDiscovery.parseDeviceInfoString(reply, expectedType: 0x02)
        }
        guard session == mine else { return }
        discovery = SonyDiscoveryResult(
            protocolVersion: discovery.protocolVersion, supportsTable1: discovery.supportsTable1, supportsTable2: discovery.supportsTable2,
            modelName: modelName, firmwareVersion: fwVersion,
            table1Functions: discovery.table1Functions, table2Functions: discovery.table2Functions)
        if let id = identity, modelName != nil || fwVersion != nil {
            identity = DeviceIdentity(displayName: id.displayName, manufacturer: "Sony", model: modelName ?? id.model,
                                      bluetoothAddress: id.bluetoothAddress, firmwareVersion: fwVersion ?? id.firmwareVersion,
                                      brand: .sony, formFactor: id.formFactor)
        }
        var features = draft.features
        if fwVersion != nil { features.append(FeatureSupport(.firmwareInformation, confidence: .protocolKnown, notes: note)) }
        // Touch & Button Assignment — gated on T1 0xF3 or 0xFE.
        var buttonCaps: [ButtonCapability] = []
        if discovery.hasT1(.assignableSettings) || discovery.hasT1(.assignableSettingsWithLimitation) {
            let type: UInt8 = discovery.hasT1(.assignableSettings) ? SonyButtons.typeStandard : SonyButtons.typeLimited
            buttonInquiredType = type
            if let reply = try? await exchangeT1(SonyButtons.getCapability(type: type), expect: .reply(table: SonyTable1.frameType, opcode: 0xF1, sub: type)),
               let keys = SonyButtons.parseCapability(reply), !keys.isEmpty {
                cachedButtonKeys = keys
                buttonCaps = SonyButtons.toButtonCapabilities(keys)
                if let pReply = try? await exchangeT1(SonyButtons.getPresets(type: type), expect: .reply(table: SonyTable1.frameType, opcode: 0xF7, sub: type)),
                   let presets = SonyButtons.parseAssignedPresets(pReply) {
                    cachedButtonPresetBytes = presets
                }
                if keys.contains(where: { $0.presets.contains(where: { SonyButtons.isCustomPreset($0.presetByte) }) }),
                   let cReply = try? await exchangeT1(SonyButtons.getCustomActions(type: type), expect: .reply(table: SonyTable1.frameType, opcode: 0xFB, sub: type), timeout: Self.optionalReadTimeout),
                   let overrides = SonyButtons.parseCustomActions(cReply) {
                    cachedButtonCustomOverrides = overrides
                }
                features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
            }
        }

        // Physical NC/AMB button cycle (`FunctionType 0x69` -> `[T1] 66 30` / `68 30`).
        // Confirmed in Sony Sound Connect (`Ltn0/g1$b`, `Lvn0/j;->b`); lets models like WH-ULT900N include Off in the button cycle.
        if discovery.hasT1(.ncAsm69),
           let reply = try? await exchangeT1(SonyButtons.getNcAmbToggle, expect: .reply(table: SonyTable1.frameType, opcode: 0x67, sub: SonyButtons.typeNcAmbToggle), timeout: Self.optionalReadTimeout),
           let fnByte = SonyButtons.parseNcAmbToggle(reply) {
            cachedNcAmbToggleByte = fnByte
            buttonCaps.append(SonyButtons.ncAmbToggleCapability)
            if !features.contains(where: { $0.feature == .gestureConfiguration }) {
                features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
            }
        }

        // Speak-to-Chat — gated on T1 0xF2 / 0xFC.
        if discovery.hasT1(.speakToChat) || discovery.hasT1(.speakToChatAlt) {
            speakToChatType = discovery.hasT1(.speakToChat) ? 0x02 : 0x0C
            if let reply = try? await exchangeT1(SonySystemAndAudio.getSpeakToChat(type: speakToChatType), expect: .reply(table: SonyTable1.frameType, opcode: 0xF7, sub: speakToChatType)),
               let val = SonySystemAndAudio.parseSpeakToChat(reply) {
                cachedSpeakToChat = val
                features.append(FeatureSupport(.speakToChat, confidence: .protocolKnown, notes: note))
            }
        }

        // Voice Assistant — Likely only, marked .experimental (hidden from normal UI).
        if discovery.hasT1(.voiceAssistant) {
            features.append(FeatureSupport(.voicePromptLanguage, confidence: .experimental, notes: "Voice assistant is Likely in docs/re/sony.md; hidden."))
        }

        // Auto Power-Off — gated on T1 0x24 / 0x25.
        var autoPowerOffOptions: [Int] = []
        if discovery.hasT1(.autoPowerOff) || discovery.hasT1(.autoPowerOffWear) {
            autoPowerOffType = discovery.hasT1(.autoPowerOff) ? SonySystemAndAudio.autoPowerOffTypeTimer : SonySystemAndAudio.autoPowerOffTypeWear
            if let reply = try? await exchangeT1(SonySystemAndAudio.getAutoPowerOff(type: autoPowerOffType), expect: .reply(table: SonyTable1.frameType, opcode: 0x27, sub: autoPowerOffType)),
               let parsed = SonySystemAndAudio.parseAutoPowerOff(reply) {
                cachedAutoPowerOffMinutes = parsed.minutes
                cachedAutoPowerOffLastByte = parsed.lastSelectedByte
                autoPowerOffOptions = [5, 15, 30, 60, 180]
                features.append(FeatureSupport(.automaticPowerOff, confidence: .protocolKnown, notes: note))
            }
        }

        // Audio: Connection priority (`0xE1`) and DSEE upscaling (`0xE2`).
        if discovery.hasT1(.connectionMode),
           let reply = try? await exchangeT1(SonySystemAndAudio.getConnectionPriority, expect: .reply(table: SonyTable1.frameType, opcode: 0xE7, sub: 0x00)),
           let prio = SonySystemAndAudio.parseConnectionPriority(reply) {
            cachedPrioritizeQuality = prio
            features.append(FeatureSupport(.codecPriority, confidence: .protocolKnown, notes: note))
        }
        if discovery.hasT1(.upscalingDsee),
           let reply = try? await exchangeT1(SonySystemAndAudio.getUpscaling, expect: .reply(table: SonyTable1.frameType, opcode: 0xE7, sub: 0x01)),
           let on = SonySystemAndAudio.parseUpscaling(reply) {
            cachedUpscaling = on
            features.append(FeatureSupport(.upscaling, confidence: .protocolKnown, notes: note))
        }

        // General Settings (`0xD1..0xD4`) — discover Multipoint ON/OFF slot by title.
        for slot in SonyTable1Function.generalSettingAll where discovery.table1Functions.contains(slot) {
            if let infoReply = try? await exchangeT1(SonyMultipoint.getGeneralSettingInfo(slot: slot), expect: .reply(table: SonyTable1.frameType, opcode: 0xD1, sub: slot), timeout: Self.optionalReadTimeout),
               let parsed = SonyMultipoint.parseGeneralSettingTitle(infoReply), parsed.isMultipoint {
                multipointGeneralSettingSlot = slot
                if let valReply = try? await exchangeT1(SonyMultipoint.getGeneralSetting(slot: slot), expect: .reply(table: SonyTable1.frameType, opcode: 0xD7, sub: slot), timeout: Self.optionalReadTimeout),
                   let boolVal = SonyMultipoint.parseGeneralSettingBool(valReply) {
                    cachedMultipointEnabled = boolVal.enabled
                }
                break
            }
        }

        // Table 2 Multipoint (`0x30` / `0x32`).
        var supportsMultipointList = false
        if let mpType = discovery.multipointInquiredType {
            multipointInquiredType = mpType
            if let capReply = try? await exchangeT2(SonyMultipoint.getCapability(type: mpType), expect: .reply(table: SonyTable2.frameType, opcode: 0x31, sub: mpType), timeout: Self.optionalReadTimeout),
               let cap = SonyMultipoint.parseCapability(capReply) {
                cachedMultipointMaxConnected = cap.maxConnected
            }
            if let listReply = try? await exchangeT2(SonyMultipoint.getDeviceList(type: mpType), expect: .reply(table: SonyTable2.frameType, opcode: 0x37, sub: mpType)),
               let list = SonyMultipoint.parseDeviceList(listReply) {
                cachedMultipointDevices = list.devices
                supportsMultipointList = true
                features.append(FeatureSupport(.multipoint, confidence: .protocolKnown, notes: note))
            }
        }

        // Table 2 Wearing Status (`0xF0`).
        if discovery.hasT2(.wearingStatusChecker),
           let reply = try? await exchangeT2(SonySystemAndAudio.getWearingStatus, expect: .reply(table: SonyTable2.frameType, opcode: 0xF3, sub: 0x00)),
           let wear = SonySystemAndAudio.parseWearingStatus(reply) {
            cachedWearStatus = wear
            features.append(FeatureSupport(.wearDetection, confidence: .protocolKnown, notes: note))
        }

        // Table 2 Safe Listening (`0x50..0x53` / `0x55`).
        if let slType = discovery.safeListeningInquiredType {
            safeListeningExposureType = slType
            _ = try? await exchangeT2(SonySystemAndAudio.getSafeListeningCapability(type: slType), expect: .reply(table: SonyTable2.frameType, opcode: 0x51, sub: slType), timeout: Self.optionalReadTimeout)
        }
        if discovery.hasT2(.safeListeningMaxVolLimit) {
            var enabled = false
            var level: Int?
            if let stReply = try? await exchangeT2(SonySystemAndAudio.getMaxVolumeLimitStatus(), expect: .reply(table: SonyTable2.frameType, opcode: 0x53, sub: SonySystemAndAudio.safeListeningMaxVolType), timeout: Self.optionalReadTimeout),
               let parsed = SonySystemAndAudio.parseMaxVolumeLimitEnabled(stReply) {
                enabled = parsed
            }
            if let lvReply = try? await exchangeT2(SonySystemAndAudio.getMaxVolumeLimitLevel(), expect: .reply(table: SonyTable2.frameType, opcode: 0x57, sub: SonySystemAndAudio.safeListeningMaxVolType), timeout: Self.optionalReadTimeout),
               let parsed = SonySystemAndAudio.parseMaxVolumeLimitLevel(lvReply) {
                level = parsed
            }
            cachedSafeListening = SafeListeningState(limitEnabled: enabled, limitDb: level, currentExposureDb: nil)
            features.append(FeatureSupport(.safeListening, confidence: .protocolKnown, notes: note))
        }

        guard session == mine else { return }
        draft.features = features
        capabilities = makeCapabilities(buttonCaps: buttonCaps, autoPowerOffOptions: autoPowerOffOptions, supportsMultipointList: supportsMultipointList)
        onTrace?("background discovery finished in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        onUnsolicited?(buildSnapshot())   // tells the app to pick up the new capabilities
    }

    /// ULT Power Sound exists only on Sony's ULT-class products. The shared EQ+ULT command (0x53) is not proof on its own,
    /// so require "ULT" in the Bluetooth name or in the model name the headset reports (a renamed headset still counts),
    /// or the ULT-button command (0x58), which only ULT products advertise.
    private var isUltClass: Bool {
        [identity?.displayName, identity?.model].contains { $0?.uppercased().contains("ULT") == true }
            || discovery.hasT1(.ultSoundEffectAssign)
    }

    private func makeCapabilities(buttonCaps: [ButtonCapability], autoPowerOffOptions: [Int], supportsMultipointList: Bool) -> HeadphoneCapabilities {
        let features = isUltClass ? draft.features : draft.features.filter { $0.feature != .ultMode }
        let eqConfig: EqualizerConfiguration? = (!draft.eqPresets.isEmpty && !draft.eqBandLabels.isEmpty && draft.eqRange != nil)
            ? .graphic(bandLabels: draft.eqBandLabels, range: draft.eqRange!, step: 1.0, presets: draft.eqPresets)
            : (!draft.eqPresets.isEmpty ? .presetOnly(presets: draft.eqPresets) : nil)
        return HeadphoneCapabilities(
            features: features,
            noiseModes: draft.modes,
            ambientLevelRange: draft.modes.isEmpty ? nil : IntegerRange(minimum: 0, maximum: SonyV2.maxAmbientLevel),
            equalizerBandCount: draft.eqBandCount,
            equalizerPresets: draft.eqPresets,
            equalizerBandLabels: draft.eqBandLabels,
            equalizerRange: draft.eqRange,
            equalizerConfiguration: eqConfig,
            buttonCapabilities: buttonCaps,
            supportsMultipointList: supportsMultipointList,
            autoPowerOffOptions: autoPowerOffOptions
        )
    }

    private func buildCapabilitiesFromDiscovery() async -> HeadphoneCapabilities {
        let note = "Sony MDR v2 protocol-known (not yet hardware-verified on this exact model/firmware)."
        var features: [FeatureSupport] = []
        var modes: [NoiseControlMode] = []

        // Battery (single / LR / cradle) — gated on T1 0x20 / 0x21 / 0x22.
        if discovery.hasT1(.battery),
           let reply = try? await exchangeT1(SonySystemAndAudio.getSingleBattery, expect: .reply(table: SonyTable1.frameType, opcode: 0x23, sub: 0x00)),
           let bat = SonySystemAndAudio.parseBattery(reply, merging: cachedBattery) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
        }
        if discovery.hasT1(.lrBattery),
           let reply = try? await exchangeT1(SonySystemAndAudio.getLRBattery, expect: .reply(table: SonyTable1.frameType, opcode: 0x23, sub: 0x01)),
           let bat = SonySystemAndAudio.parseBattery(reply, merging: cachedBattery) {
            cachedBattery = bat
            features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: note))
            if !features.contains(where: { $0.feature == .battery }) {
                features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
            }
        }
        if discovery.hasT1(.cradleBattery),
           let reply = try? await exchangeT1(SonySystemAndAudio.getCradleBattery, expect: .reply(table: SonyTable1.frameType, opcode: 0x23, sub: 0x02)),
           let bat = SonySystemAndAudio.parseBattery(reply, merging: cachedBattery) {
            cachedBattery = bat
            features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: note))
        }

        // Noise control — gated on T1 0x61..0x69.
        if discovery.hasAnyNcAsm,
           let reply = try? await exchangeT1(SonyCommand([0x66, SonyV2.noiseType]), expect: .reply(table: SonyTable1.frameType, opcode: 0x67, sub: SonyV2.noiseType)),
           let noise = SonyV2.parseNoise(reply) {
            cachedNoise = noise
            if noise.level > 0 { lastAmbientLevel = noise.level }
            if noise.mode == .transparency { lastVoiceFocus = noise.voiceFocus }
            features += [.noiseControl, .transparency, .ambientLevel, .ambientVoiceFocus].map {
                FeatureSupport($0, confidence: .protocolKnown, notes: note)
            }
            modes = [.off, .noiseCancellation, .transparency]
        }

        // EQ & ULT — gated on T1 0x53 (PRESET_EQ_AND_ULT_MODE) or 0x50/0x55 (PRESET_EQ / CUSTOM_EQ).
        var eqPresets: [EqualizerPreset] = []
        var eqBandCount: Int?
        var eqBandLabels: [String] = []
        var eqRange: IntegerRange?

        if discovery.hasT1(.presetEqAndUltMode) {
            eqViaUlt = true
            await discoverEqualizer(type: SonyEqualizer.typePresetEqAndUlt, features: &features, presets: &eqPresets, bandCount: &eqBandCount, labels: &eqBandLabels, range: &eqRange, note: note)
            if let reply = try? await exchangeT1(SonyEqualizer.getParam(type: SonyEqualizer.typePresetEqAndUlt), expect: .reply(table: SonyTable1.frameType, opcode: 0x57, sub: SonyEqualizer.typePresetEqAndUlt)),
               let ult = SonyEqualizer.parseUltParam(reply) {
                cachedUlt = ult
                cachedEq = SonyEqualizer.equalizerState(from: ult, levelSteps: cachedEqCap?.levelSteps ?? 21)
                if !features.contains(where: { $0.feature == .ultMode }) {
                    features.append(FeatureSupport(.ultMode, confidence: .protocolKnown, notes: note))
                }
            }
        } else if discovery.hasT1(.presetEq) || discovery.hasT1(.customEq) {
            eqViaUlt = false
            await discoverEqualizer(type: SonyEqualizer.typePresetEq, features: &features, presets: &eqPresets, bandCount: &eqBandCount, labels: &eqBandLabels, range: &eqRange, note: note)
            if let reply = try? await exchangeT1(SonyEqualizer.getParam(type: SonyEqualizer.typePresetEq), expect: .reply(table: SonyTable1.frameType, opcode: 0x57, sub: SonyEqualizer.typePresetEq)),
               let eq = SonyEqualizer.parsePlainParam(reply, levelSteps: cachedEqCap?.levelSteps ?? 21) {
                cachedEq = eq
            }
        }

        // ULT button cycle — gated STRICTLY on T1 FunctionType 0x58 (never probed on ULT900N).
        if discovery.hasT1(.ultSoundEffectAssign) {
            if let capReply = try? await exchangeT1(SonyEqualizer.getUltButtonCapability, expect: .reply(table: SonyTable1.frameType, opcode: 0x51, sub: SonyEqualizer.typeUltButtonAssign), timeout: Self.optionalReadTimeout) {
                cachedUltButtonCap = SonyEqualizer.parseUltButtonCapability(capReply)
            }
            if let reply = try? await exchangeT1(SonyEqualizer.getUltButtonAssign, expect: .reply(table: SonyTable1.frameType, opcode: 0x57, sub: SonyEqualizer.typeUltButtonAssign)),
               let slots = SonyEqualizer.parseUltButtonAssign(reply), !slots.isEmpty {
                cachedUltButton = slots
                features.append(FeatureSupport(.buttonSoundEffects, confidence: .protocolKnown, notes: note))
            }
        }

        draft = CapabilityDraft(features: features, modes: modes, eqPresets: eqPresets, eqBandCount: eqBandCount,
                                eqBandLabels: eqBandLabels, eqRange: eqRange)
        lastFullRead = Date()   // battery, noise and EQ/ULT were just read: the first refresh can reuse them
        return makeCapabilities(buttonCaps: [], autoPowerOffOptions: [], supportsMultipointList: false)
    }

    private func discoverEqualizer(
        type: UInt8,
        features: inout [FeatureSupport],
        presets: inout [EqualizerPreset],
        bandCount: inout Int?,
        labels: inout [String],
        range: inout IntegerRange?,
        note: String
    ) async {
        if let capReply = try? await exchangeT1(SonyEqualizer.getCapability(type: type), expect: .reply(table: SonyTable1.frameType, opcode: 0x51, sub: type), timeout: Self.optionalReadTimeout),
           let cap = SonyEqualizer.parseCapability(capReply) {
            cachedEqCap = cap
            bandCount = cap.bandCount
            range = cap.gainRange
            presets = cap.presets.map { entry in
                let id = SonyEqualizer.presetIdentifier(for: entry.byte)
                eqPresetBytes[id] = entry.byte
                return EqualizerPreset(id: id, title: SonyEqualizer.presetTitle(for: entry))
            }
        } else {
            bandCount = SonyV2.eqBandCount
            range = IntegerRange(minimum: SonyV2.eqRange.lowerBound, maximum: SonyV2.eqRange.upperBound)
            presets = SonyV2.eqPresetTable.map {
                eqPresetBytes[$0.id] = $0.byte
                return EqualizerPreset(id: $0.id, title: $0.title)
            }
        }
        let activeCustomID = cachedEqCap?.customPresetByte.map(SonyEqualizer.presetIdentifier(for:))
        presets.removeAll { SonyV2.eqHiddenPresetIds.contains($0.id) && $0.id != activeCustomID }

        if let labelReply = try? await exchangeT1(SonyEqualizer.getBandLabels(type: type), expect: .reply(table: SonyTable1.frameType, opcode: 0x5B, sub: type), timeout: Self.optionalReadTimeout),
           let parsedLabels = SonyEqualizer.parseBandLabels(labelReply) {
            cachedBandLabels = parsedLabels
            labels = parsedLabels
            if bandCount == nil { bandCount = parsedLabels.count }
        } else {
            labels = Array(SonyV2.eqBandLabels.prefix(bandCount ?? SonyV2.eqBandCount))
        }

        if !presets.isEmpty {
            features.append(FeatureSupport(.equalizerPresets, confidence: .protocolKnown, notes: note))
            if cachedEqCap?.customPresetByte != nil || cachedEqCap == nil {
                features.append(FeatureSupport(.customEqualizer, confidence: .protocolKnown, notes: note))
            }
        }
    }

    // MARK: - HeadphoneDriver Reads

    public func readCapabilities() async throws -> HeadphoneCapabilities {
        guard let capabilities else { throw DriverError.notConnected }
        return capabilities
    }

    public func readSnapshot() async throws -> HeadphoneSnapshot {
        guard let capabilities else { throw DriverError.notConnected }
        // State is also pushed by the headset (0x25 / 0x59 / 0x69 / 0xF5 ...), so a read within the last 3 s adds nothing.
        if Date().timeIntervalSince(lastFullRead) < 3 { return buildSnapshot() }
        if discovery.hasT1(.battery),
           let reply = try? await exchangeT1(SonySystemAndAudio.getSingleBattery, expect: .reply(table: SonyTable1.frameType, opcode: 0x23, sub: 0x00)),
           let parsed = SonySystemAndAudio.parseBattery(reply, merging: cachedBattery) {
            cachedBattery = parsed
        }
        if discovery.hasT1(.lrBattery),
           let reply = try? await exchangeT1(SonySystemAndAudio.getLRBattery, expect: .reply(table: SonyTable1.frameType, opcode: 0x23, sub: 0x01)),
           let parsed = SonySystemAndAudio.parseBattery(reply, merging: cachedBattery) {
            cachedBattery = parsed
        }
        if discovery.hasT1(.cradleBattery),
           let reply = try? await exchangeT1(SonySystemAndAudio.getCradleBattery, expect: .reply(table: SonyTable1.frameType, opcode: 0x23, sub: 0x02)),
           let parsed = SonySystemAndAudio.parseBattery(reply, merging: cachedBattery) {
            cachedBattery = parsed
        }
        if capabilities.support(for: .noiseControl) != nil,
           let reply = try? await exchangeT1(SonyCommand([0x66, SonyV2.noiseType]), expect: .reply(table: SonyTable1.frameType, opcode: 0x67, sub: SonyV2.noiseType)),
           let parsed = SonyV2.parseNoise(reply) {
            cachedNoise = parsed
            if parsed.level > 0 { lastAmbientLevel = parsed.level }
            if parsed.mode == .transparency { lastVoiceFocus = parsed.voiceFocus }
        }
        if capabilities.support(for: .equalizerPresets) != nil { _ = try? await readEq() }
        if capabilities.support(for: .buttonSoundEffects) != nil { _ = try? await readUltButton() }
        if capabilities.support(for: .multipoint) != nil { _ = try? await readMultipointList() }
        lastFullRead = Date()
        return buildSnapshot()
    }

    /// On-demand live sound pressure query (`[T2] 5A <00..03>`). Not called during background polling.
    public func readLiveSoundPressureDb() async throws -> Int? {
        guard transport != nil else { throw DriverError.notConnected }
        guard let slType = safeListeningExposureType else {
            throw DriverError.unsupportedCommand("safe listening live dB")
        }
        let reply = try await exchangeT2(
            SonySystemAndAudio.getLiveSoundPressure(type: slType),
            expect: .reply(table: SonyTable2.frameType, opcode: 0x5B, sub: slType)
        )
        return SonySystemAndAudio.parseLiveSoundPressure(reply)
    }

    func buildSnapshot() -> HeadphoneSnapshot {
        let id = identity ?? DeviceIdentity(displayName: "Sony Headphones", brand: .sony)
        let noiseState = cachedNoise.map {
            NoiseControlState(mode: $0.mode, ambientLevel: $0.mode == .transparency ? $0.level : nil, voiceFocus: $0.voiceFocus)
        }
        var presetMap: [String: String]?
        if !cachedButtonKeys.isEmpty, cachedButtonPresetBytes.count == cachedButtonKeys.count {
            var map: [String: String] = [:]
            for (key, byte) in zip(cachedButtonKeys, cachedButtonPresetBytes) {
                map[key.keyID] = SonyButtons.presetIdentifier(for: byte)
            }
            presetMap = map
        }
        if let ncAmb = cachedNcAmbToggleByte {
            var map = presetMap ?? [:]
            map[SonyButtons.ncAmbToggleKeyID] = SonyButtons.ncAmbToggleIdentifier(for: ncAmb)
            presetMap = map
        }
        let customBindings = buildButtonBindingsFromCache()
        let mpState: MultipointState? = capabilities?.support(for: .multipoint) != nil
            ? MultipointState(enabled: cachedMultipointEnabled, maxConnected: cachedMultipointMaxConnected, devices: cachedMultipointDevices)
            : nil
        let codecInfo: CodecInfo? = cachedPrioritizeQuality.map {
            CodecInfo(codecName: $0 ? "LDAC / Quality" : "Stable Connection", sampleRateHz: nil, prioritizeQuality: $0)
        }

        return HeadphoneSnapshot(
            identity: id,
            connected: transport != nil,
            battery: cachedBattery,
            noiseMode: cachedNoise?.mode,
            noiseState: noiseState,
            ambientLevel: cachedNoise.map { $0.mode == .transparency ? $0.level : 0 },
            voiceFocus: cachedNoise?.voiceFocus,
            equalizer: cachedEq,
            ultMode: cachedUlt?.ultMode,
            ultButton: cachedUltButton,
            buttonBindings: customBindings.isEmpty ? nil : customBindings,
            buttonPresets: presetMap,
            multipoint: mpState,
            wearStatus: cachedWearStatus,
            autoPowerOffMinutes: cachedAutoPowerOffMinutes,
            speakToChat: cachedSpeakToChat,
            safeListening: cachedSafeListening,
            codecInfo: codecInfo,
            upscalingEnabled: cachedUpscaling,
            firmwareVersion: discovery.firmwareVersion
        )
    }

    private func buildButtonBindingsFromCache() -> [ButtonBinding] {
        var result: [ButtonBinding] = []
        for (idx, key) in cachedButtonKeys.enumerated() {
            let side = SonyButtons.mapSide(key.keyByte)
            let input = SonyButtons.mapInput(key.hwTypeByte)
            if idx < cachedButtonCustomOverrides.count {
                for (actByte, fnByte) in cachedButtonCustomOverrides[idx].actions {
                    result.append(ButtonBinding(
                        side: side,
                        input: input,
                        gesture: SonyButtons.mapGesture(actByte),
                        action: SonyButtons.mapAction(fnByte)
                    ))
                }
            }
        }
        return result
    }

    // MARK: - Typed Wire Session

    private func acquire() async {
        if busy { await withCheckedContinuation { queue.append($0) } } else { busy = true }
    }

    private func release() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }

    func exchangeT1(_ command: SonyCommand<SonyTable1>, expect: Expectation, timeout override: Duration? = nil) async throws -> [UInt8] {
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }
        let frame = try SonySafetyGuard.encode(command, sequence: nextSequence)
        return try await sendAndWait(frame: frame, on: link, expect: expect, timeout: override ?? self.timeout)
    }

    func exchangeT2(_ command: SonyCommand<SonyTable2>, expect: Expectation, timeout override: Duration? = nil) async throws -> [UInt8] {
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }
        let frame = try SonySafetyGuard.encode(command, sequence: nextSequence)
        return try await sendAndWait(frame: frame, on: link, expect: expect, timeout: override ?? self.timeout)
    }

    private func sendAndWait(frame: Data, on link: any ByteTransport, expect: Expectation, timeout: Duration) async throws -> [UInt8] {
        nextSequence ^= 1
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            waiters[id] = Waiter(expectation: expect, continuation: continuation)
            Task { [weak self] in
                do { try await link.send(frame) } catch { await self?.finish(id, .failure(error)) }
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finish(id, .failure(DriverError.timeout))
            }
        }
    }

    private func finish(_ id: UUID, _ result: Result<[UInt8], Error>) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(with: result)
    }

    private func ingest(_ chunk: Data) async {
        for frame in reassembler.feed(chunk) {
            switch frame.type {
            case SonyFrame.ack:
                nextSequence = frame.sequence
                for (id, waiter) in waiters { if case .ack = waiter.expectation { finish(id, .success([])) } }
            case SonyFrame.mdr, SonyFrame.mdrNo2:
                let ack = SonyFrameCodec.encode(SonyFrame(type: SonyFrame.ack, sequence: 1 &- frame.sequence))
                try? await transport?.send(ack)
                deliver(table: frame.type, payload: [UInt8](frame.payload))
            default:
                break
            }
        }
    }

    private func deliver(table: UInt8, payload: [UInt8]) {
        guard let first = payload.first else { return }
        onTrace?("rx t=\(table == SonyFrame.mdrNo2 ? "T2" : "T1") cmd=0x\(String(format: "%02X", first)) len=\(payload.count)")
        for (id, waiter) in waiters {
            guard case .reply(let expTable, let opcode, let sub) = waiter.expectation,
                  expTable == table, opcode == first else { continue }
            if let sub, payload.count < 2 || payload[1] != sub { continue }
            finish(id, .success(payload))
            return
        }
        handleUnsolicited(table: table, payload: payload)
    }

    private func handleUnsolicited(table: UInt8, payload: [UInt8]) {
        guard identity != nil, let op = payload.first else { return }
        var changed = false
        var unparsed = false   // a state push we know about but could not decode: re-read instead of going stale

        if table == SonyTable1.frameType {
            switch op {
            case 0x25, 0x23:
                if let bat = SonySystemAndAudio.parseBattery(payload, merging: cachedBattery) {
                    cachedBattery = bat; changed = true
                }
            case 0x69, 0x67:
                if let ncAmb = SonyButtons.parseNcAmbToggle(payload) {
                    cachedNcAmbToggleByte = ncAmb
                    changed = true
                } else {
                    var normalized = payload; normalized[0] = 0x67
                    if let noise = SonyV2.parseNoise(normalized) {
                        cachedNoise = noise
                        if noise.level > 0 { lastAmbientLevel = noise.level }
                        if noise.mode == .transparency { lastVoiceFocus = noise.voiceFocus }
                        changed = true
                    } else { unparsed = true }
                }
            case 0x59:
                if eqViaUlt, payload.count > 1, payload[1] == SonyEqualizer.typePresetEqAndUlt,
                   let ult = SonyEqualizer.parseUltParam(payload) {
                    cachedUlt = ult
                    var eq = SonyEqualizer.equalizerState(from: ult, levelSteps: cachedEqCap?.levelSteps ?? 21)
                    if eq.bands.isEmpty, let prev = cachedEq { eq = EqualizerState(preset: eq.preset, bands: prev.bands) }
                    cachedEq = eq; changed = true
                } else if !eqViaUlt, payload.count > 1, payload[1] == SonyEqualizer.typePresetEq,
                          let eq = SonyEqualizer.parsePlainParam(payload, levelSteps: cachedEqCap?.levelSteps ?? 21) {
                    cachedEq = eq; changed = true
                } else if payload.count > 1, payload[1] == SonyEqualizer.typeUltButtonAssign,
                          let slots = SonyEqualizer.parseUltButtonAssign(payload) {
                    cachedUltButton = slots; changed = true
                } else if payload.count > 1, [SonyEqualizer.typePresetEq, SonyEqualizer.typePresetEqAndUlt, SonyEqualizer.typeUltButtonAssign].contains(payload[1]) {
                    unparsed = true
                }
            case 0xF9:
                if let presets = SonyButtons.parseAssignedPresets(payload) {
                    cachedButtonPresetBytes = presets; changed = true
                } else if let stc = SonySystemAndAudio.parseSpeakToChat(payload) {
                    cachedSpeakToChat = stc; changed = true
                }
            case 0xFD:
                if let overrides = SonyButtons.parseCustomActions(payload) {
                    cachedButtonCustomOverrides = overrides; changed = true
                }
            case 0xD9:
                if let slot = multipointGeneralSettingSlot,
                   let parsed = SonyMultipoint.parseGeneralSettingBool(payload), parsed.slot == slot {
                    cachedMultipointEnabled = parsed.enabled; changed = true
                }
            case 0xE9:
                if let prio = SonySystemAndAudio.parseConnectionPriority(payload) {
                    cachedPrioritizeQuality = prio; changed = true
                } else if let dsee = SonySystemAndAudio.parseUpscaling(payload) {
                    cachedUpscaling = dsee; changed = true
                }
            case 0x29:
                if let apo = SonySystemAndAudio.parseAutoPowerOff(payload) {
                    cachedAutoPowerOffMinutes = apo.minutes; cachedAutoPowerOffLastByte = apo.lastSelectedByte; changed = true
                }
            default:
                break
            }
        } else if table == SonyTable2.frameType {
            switch op {
            case 0xF5:
                if let wear = SonySystemAndAudio.parseWearingStatus(payload) {
                    cachedWearStatus = wear; changed = true
                }
            case 0x39:
                if let list = SonyMultipoint.parseDeviceList(payload) {
                    cachedMultipointDevices = list.devices; changed = true
                }
            case 0x55:
                if let enabled = SonySystemAndAudio.parseMaxVolumeLimitEnabled(payload) {
                    cachedSafeListening = SafeListeningState(limitEnabled: enabled, limitDb: cachedSafeListening?.limitDb, currentExposureDb: cachedSafeListening?.currentExposureDb)
                    changed = true
                }
            case 0x59:
                if let lv = SonySystemAndAudio.parseMaxVolumeLimitLevel(payload) {
                    cachedSafeListening = SafeListeningState(limitEnabled: cachedSafeListening?.limitEnabled ?? true, limitDb: lv, currentExposureDb: cachedSafeListening?.currentExposureDb)
                    changed = true
                }
            default:
                break
            }
        }

        if changed {
            onUnsolicited?(buildSnapshot())
        } else if unparsed {
            scheduleReread()
        }
    }

    /// Safety net for a push we could not decode: one full read (coalesced), so the UI never sticks on stale state.
    private func scheduleReread() {
        guard rereadTask == nil else { return }
        rereadTask = Task { [weak self] in
            guard let self else { return }
            await self.reread()
        }
    }

    private func reread() async {
        lastFullRead = .distantPast
        if let snapshot = try? await readSnapshot() { onUnsolicited?(snapshot) }
        rereadTask = nil
    }
}

/// The part of the capability list the UI needs before it can appear. Completed in the background by `completeDiscovery`.
struct CapabilityDraft {
    var features: [FeatureSupport] = []
    var modes: [NoiseControlMode] = []
    var eqPresets: [EqualizerPreset] = []
    var eqBandCount: Int?
    var eqBandLabels: [String] = []
    var eqRange: IntegerRange?
}
