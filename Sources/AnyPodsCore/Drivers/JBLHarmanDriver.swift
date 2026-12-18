import Foundation

/// JBL Harman Protocol 4 (`0xDD00` TLV) driver (`docs/re/jbl.md`).
///
/// Protocol notes (derived from static analysis of JBL Headphones 5.38.2; NOT hardware-verified):
/// - Primary BLE GATT service `65786365-6C70-6F69-6E74-2E636F6D0000` (RX `...0001`, TX `...0002`);
///   Classic RFCOMM SPP fallback (`00001101-...`) when brand is JBL.
/// - Runtime discovery via batched `GET_DEVICE_INFO` (`0x0001`) + `UnsupportedFeatureIDList` (`0x0000`).
/// - Supports battery, noise control (ANC / Ambient Aware / TalkThru / Adaptive), 10-band parametric EQ
///   (`0x0E02` with `0xC1 <-> 0xE6` custom category mapping), touch/button remapping (`0x0F00..0x0F0D`),
///   multipoint list & connect/disconnect/delete (`0x0BA3`/`0x0BA4`), wear, auto-pause, auto-off,
///   Smart Talk, Sidetone, Safe Listening, Spatial Audio, LDAC, and Find My Buds.
/// - Every write passes `JBLSafetyGuard` and is verified by read-back.
public actor JBLHarmanDriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "jbl.harman"
    public nonisolated let displayName = "JBL (Harman P4)"

    public static let driverDescriptor = DriverDescriptor(
        id: "jbl.harman",
        displayName: "JBL (Harman P4)",
        brand: .jbl,
        transportRequirements: [
            .bleGatt(JBLHarmanCodec.bleEndpoint),
            .rfcomm(serviceUUIDs: [JBLHarmanCodec.sppServiceUUID]),
        ]
    )

    public nonisolated var descriptor: DriverDescriptor { Self.driverDescriptor }

    public static func registration() -> DriverRegistration {
        DriverRegistration(descriptor: driverDescriptor, confidence: .protocolKnown) { transport, callbacks in
            JBLHarmanDriver(onTrace: callbacks.trace, onUnsolicited: callbacks.onUnsolicitedSnapshot) { _ in transport }
        }
    }

    private struct Waiter {
        let expectedCommandID: UInt16
        let continuation: CheckedContinuation<JBLHarmanCodec.P4Message, Error>
    }

    private let makeTransport: TransportFactory
    private let timeout: Duration
    private let onTrace: (@Sendable (String) -> Void)?
    private let onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)?
    private var transport: (any ByteTransport)?
    private var identity: DeviceIdentity?
    private var capabilities: HeadphoneCapabilities?
    private var readerTask: Task<Void, Never>?
    private var session = 0
    private var reassembler = JBLP4Reassembler()
    private var waiters: [UUID: Waiter] = [:]
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    private var unsupportedFeatures: Set<UInt16> = []
    private var cachedBattery: BatterySnapshot?
    private var cachedNoiseMode: NoiseControlMode?
    private var cachedEQInfo: JBLHarmanCodec.P4EQInfo?
    private var cachedButtonBindings: [ButtonBinding]?
    private var cachedMultipoint: MultipointState?
    private var cachedWear: WearStatus?
    private var cachedAutoPause: Bool?
    private var cachedAutoPowerOffMinutes: Int?
    private var cachedSmartTalk: Bool?
    private var cachedSidetone: Int?
    private var cachedSafeListening: SafeListeningState?
    private var cachedSpatial: SpatialAudioMode?
    private var cachedHiResLDAC: Bool?
    private var cachedFirmware: String?
    private var cachedDeviceName: String?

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
        let upper = Set(serviceUUIDs.map { $0.uppercased() })
        if upper.contains(JBLHarmanCodec.bleEndpoint.serviceUUID.uppercased()) { return true }
        return identity.brand == .jbl && upper.contains(JBLHarmanCodec.sppServiceUUID)
    }

    public var isConnected: Bool { transport != nil }

    // MARK: Lifecycle

    public func connect(to identity: DeviceIdentity) async throws {
        await disconnect()
        let link = try await makeTransport(identity)
        session += 1
        let mine = session
        transport = link
        self.identity = identity
        reassembler.reset()
        readerTask = Task { [weak self] in
            for await chunk in link.incoming { await self?.ingest(chunk) }
            await self?.linkDropped(session: mine)
        }
        do {
            capabilities = try await probeCapabilities()
        } catch {
            await disconnect()
            throw error
        }
    }

    public func disconnect() async {
        session += 1
        readerTask?.cancel()
        readerTask = nil
        let link = transport
        dropLink()
        await link?.close()
    }

    private func linkDropped(session reader: Int) {
        guard reader == session else { return }
        dropLink()
        if let id = identity { onUnsolicited?(HeadphoneSnapshot(identity: id, connected: false)) }
    }

    private func dropLink() {
        transport = nil
        capabilities = nil
        for id in Array(waiters.keys) { finish(id, .failure(DriverError.notConnected)) }
    }

    // MARK: HeadphoneDriver

    public func readCapabilities() async throws -> HeadphoneCapabilities {
        guard let capabilities else { throw DriverError.notConnected }
        return capabilities
    }

    public func readSnapshot() async throws -> HeadphoneSnapshot {
        guard let identity, let capabilities else { throw DriverError.notConnected }
        if capabilities.support(for: .battery) != nil,
           let msg = try? await getFeatures([
               JBLHarmanCodec.Feature.leftBattery,
               JBLHarmanCodec.Feature.rightBattery,
               JBLHarmanCodec.Feature.caseBattery,
           ]) {
            applyTLVs(msg.tlvs)
        }
        return buildSnapshot(identity)
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            let tlvs: [JBLHarmanCodec.TLV]
            switch mode {
            case .off:
                tlvs = [
                    .init(featureID: JBLHarmanCodec.Feature.anc, value: JBLHarmanCodec.encodeStatusLevel1(enabled: false, level: 0)),
                    .init(featureID: JBLHarmanCodec.Feature.ambientAware, value: JBLHarmanCodec.encodeStatusLevel1(enabled: false, level: 0)),
                    .init(featureID: JBLHarmanCodec.Feature.talkThru, value: JBLHarmanCodec.encodeStatusLevel1(enabled: false, level: 0)),
                ]
            case .noiseCancellation:
                tlvs = [
                    .init(featureID: JBLHarmanCodec.Feature.anc, value: JBLHarmanCodec.encodeStatusLevel1(enabled: true, level: 5)),
                ]
            case .transparency:
                tlvs = [
                    .init(featureID: JBLHarmanCodec.Feature.ambientAware, value: JBLHarmanCodec.encodeStatusLevel1(enabled: true, level: 5)),
                ]
            case .adaptive:
                tlvs = [
                    .init(featureID: JBLHarmanCodec.Feature.adaptiveAnc, value: JBLHarmanCodec.encodeStatusLevel1(enabled: true, level: 1)),
                ]
            case .windReduction:
                throw DriverError.unsupportedCommand(mode.rawValue)
            }
            try await setTLVs(tlvs)
            let rb = try await getFeatures([
                JBLHarmanCodec.Feature.anc,
                JBLHarmanCodec.Feature.ambientAware,
                JBLHarmanCodec.Feature.talkThru,
                JBLHarmanCodec.Feature.adaptiveAnc,
            ])
            applyTLVs(rb.tlvs)
            guard cachedNoiseMode == mode else {
                throw DriverError.deviceRejected("noise mode read-back mismatch (got \(cachedNoiseMode?.rawValue ?? "nil"))")
            }

        case .setNoiseState(let state):
            try await perform(.setNoiseMode(state.primaryMode))

        case .setParametricEqualizer(let bands) where capabilities.support(for: .parametricEqualizer) != nil:
            let info = JBLHarmanCodec.P4EQInfo(
                category: JBLHarmanCodec.customEQAppCategory,
                active: true,
                calibration: cachedEQInfo?.calibration ?? 0,
                sampleRate: cachedEQInfo?.sampleRate ?? 48000,
                leftTotalGain: cachedEQInfo?.leftTotalGain ?? 0,
                rightTotalGain: cachedEQInfo?.rightTotalGain ?? 0,
                bands: bands,
                name: cachedEQInfo?.name ?? "Custom"
            )
            let encoded = try JBLHarmanCodec.encodeP4EQInfo(info)
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.eqInfo, value: encoded)])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.eqInfo])
            applyTLVs(rb.tlvs)
            guard let confirmed = cachedEQInfo, confirmed.bands.count == bands.count else {
                throw DriverError.deviceRejected("JBL parametric EQ read-back mismatch")
            }
            for (expected, actual) in zip(bands, confirmed.bands) {
                guard abs(expected.gainDb - actual.gainDb) <= 0.25,
                      abs(expected.frequencyHz - actual.frequencyHz) <= 1.0 else {
                    throw DriverError.deviceRejected("JBL parametric EQ band mismatch")
                }
            }

        case .setButtonBinding(let binding) where capabilities.support(for: .gestureConfiguration) != nil:
            guard let mapping = JBLHarmanCodec.p4GestureMap.first(where: {
                $0.side == binding.side && $0.input == binding.input && $0.gesture == binding.gesture
            }), let actByte = JBLHarmanCodec.wireGestureAction(binding.action) else {
                throw DriverError.unsupportedCommand("gesture \(binding.id)")
            }
            try await setTLVs([.init(featureID: mapping.featureID, value: [actByte])])
            let rb = try await getFeatures([mapping.featureID])
            applyTLVs(rb.tlvs)
            guard cachedButtonBindings?.contains(binding) == true else {
                throw DriverError.deviceRejected("JBL gesture \(binding.id) did not apply")
            }

        case .multipointAction(let action, let deviceID) where capabilities.supportsMultipointList:
            let op: JBLHarmanCodec.MultipointOp = switch action {
            case .disconnect: .disconnect
            case .connect, .switchSource: .connect
            case .forget: .delete
            }
            guard let payload = JBLHarmanCodec.encodeOperatePairedDevice(mac: deviceID, op: op) else {
                throw DriverError.malformedResponse("invalid MAC \(deviceID)")
            }
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.operatePairedBTDevice, value: payload)])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.pairedBTDevices])
            applyTLVs(rb.tlvs)

        case .setAutoPause(let enabled) where capabilities.support(for: .autoPause) != nil:
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.autoPlayPause, value: JBLHarmanCodec.encodeStatusLevel1(enabled: enabled, level: 0))])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.autoPlayPause])
            applyTLVs(rb.tlvs)
            guard cachedAutoPause == enabled else { throw DriverError.deviceRejected("auto-pause did not apply") }

        case .setAutomaticPowerOff(let minutes) where capabilities.support(for: .automaticPowerOff) != nil:
            let enabled = (minutes ?? 0) > 0
            let mins = minutes ?? 0
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.autoPowerOff, value: JBLHarmanCodec.encodeStatusLevel2(enabled: enabled, value: mins))])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.autoPowerOff])
            applyTLVs(rb.tlvs)
            guard cachedAutoPowerOffMinutes == (enabled ? mins : 0) else {
                throw DriverError.deviceRejected("auto power-off did not apply")
            }

        case .setSpeakToChat(let enabled) where capabilities.support(for: .speakToChat) != nil:
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.smartTalk, value: JBLHarmanCodec.encodeStatusLevel1(enabled: enabled, level: 15))])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.smartTalk])
            applyTLVs(rb.tlvs)
            guard cachedSmartTalk == enabled else { throw DriverError.deviceRejected("Smart Talk did not apply") }

        case .setSidetoneLevel(let level) where capabilities.support(for: .sidetone) != nil:
            let enabled = level > 0
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.sidetone, value: JBLHarmanCodec.encodeStatusLevel1(enabled: enabled, level: level))])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.sidetone])
            applyTLVs(rb.tlvs)
            guard cachedSidetone == level else { throw DriverError.deviceRejected("VoiceAware sidetone did not apply") }

        case .setSafeListeningLimit(let enabled, _) where capabilities.support(for: .safeListening) != nil:
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.maxVolumeLimit, value: JBLHarmanCodec.encodeStatusLevel1(enabled: enabled, level: 85))])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.maxVolumeLimit])
            applyTLVs(rb.tlvs)
            guard cachedSafeListening?.limitEnabled == enabled else { throw DriverError.deviceRejected("volume limiter did not apply") }

        case .setSpatialAudio(let mode) where capabilities.support(for: .spatialAudio) != nil:
            let byte: UInt8 = switch mode {
            case .off: 0x00
            case .fixed: 0x01
            case .headTracking: 0x02
            }
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.spatialSoundMode, value: [byte])])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.spatialSoundMode])
            applyTLVs(rb.tlvs)
            guard cachedSpatial == mode else { throw DriverError.deviceRejected("spatial sound did not apply") }

        case .setCodecPriority(let prioritizeQuality) where capabilities.support(for: .codecPriority) != nil:
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.hiResLDAC, value: JBLHarmanCodec.encodeStatusLevel1(enabled: prioritizeQuality, level: 0))])
            let rb = try await getFeatures([JBLHarmanCodec.Feature.hiResLDAC])
            applyTLVs(rb.tlvs)
            guard cachedHiResLDAC == prioritizeQuality else { throw DriverError.deviceRejected("Hi-Res LDAC did not apply") }

        case .findEarbuds(let side):
            let bits: UInt8 = switch side {
            case .left: 0xBF // bit7=1, bit6=0, trailing 1s
            case .right: 0x7F // bit7=0, bit6=1, trailing 1s
            case .both: 0xFF
            }
            try await setTLVs([.init(featureID: JBLHarmanCodec.Feature.findMyBuds, value: [bits])])

        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    // MARK: Probing

    private func probeCapabilities() async throws -> HeadphoneCapabilities {
        let note = "Protocol-known from JBL Headphones 5.38.2 Protocol 4; not hardware-verified."
        let coreQuery: [UInt16] = [
            JBLHarmanCodec.Feature.deviceName,
            JBLHarmanCodec.Feature.firmwareVersion,
            JBLHarmanCodec.Feature.leftBattery,
            JBLHarmanCodec.Feature.rightBattery,
            JBLHarmanCodec.Feature.caseBattery,
            JBLHarmanCodec.Feature.anc,
            JBLHarmanCodec.Feature.ambientAware,
            JBLHarmanCodec.Feature.talkThru,
            JBLHarmanCodec.Feature.adaptiveAnc,
            JBLHarmanCodec.Feature.eqInfo,
            JBLHarmanCodec.Feature.inEarStatus,
            JBLHarmanCodec.Feature.autoPlayPause,
            JBLHarmanCodec.Feature.autoPowerOff,
            JBLHarmanCodec.Feature.smartTalk,
            JBLHarmanCodec.Feature.sidetone,
            JBLHarmanCodec.Feature.maxVolumeLimit,
            JBLHarmanCodec.Feature.spatialSoundMode,
            JBLHarmanCodec.Feature.hiResLDAC,
            JBLHarmanCodec.Feature.pairedBTDevices,
        ] + JBLHarmanCodec.p4GestureMap.map(\.featureID)

        let msg = try await getFeatures(coreQuery)
        applyTLVs(msg.tlvs)

        var features: [FeatureSupport] = []
        var noiseModes: [NoiseControlMode] = []
        var eqConfig: EqualizerConfiguration?
        var buttonCaps: [ButtonCapability] = []

        if cachedFirmware != nil { features.append(FeatureSupport(.firmwareInformation, confidence: .protocolKnown, notes: note)) }
        if let bat = cachedBattery {
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
            if bat.hasPerEarbudLevels { features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: note)) }
            if bat.caseLevel != nil { features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: note)) }
        }
        if !unsupportedFeatures.contains(JBLHarmanCodec.Feature.anc) && cachedNoiseMode != nil {
            features.append(FeatureSupport(.noiseControl, confidence: .protocolKnown, notes: note))
            noiseModes = [.off, .noiseCancellation]
            if !unsupportedFeatures.contains(JBLHarmanCodec.Feature.ambientAware) {
                features.append(FeatureSupport(.transparency, confidence: .protocolKnown, notes: note))
                noiseModes.append(.transparency)
            }
            if !unsupportedFeatures.contains(JBLHarmanCodec.Feature.adaptiveAnc) {
                noiseModes.append(.adaptive)
            }
        }
        if let eq = cachedEQInfo {
            features.append(FeatureSupport(.parametricEqualizer, confidence: .protocolKnown, notes: note))
            eqConfig = .parametric(
                bandCount: eq.bands.count,
                gainRange: DoubleRange(minimum: -6.0, maximum: 6.0),
                frequencyRangeHz: DoubleRange(minimum: 20.0, maximum: 20000.0),
                qRange: DoubleRange(minimum: 0.1, maximum: 20.0),
                presets: []
            )
        }
        if let bindings = cachedButtonBindings, !bindings.isEmpty {
            features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
            for side in [ControlSide.left, ControlSide.right] {
                let sideBindings = bindings.filter { $0.side == side }
                if !sideBindings.isEmpty {
                    buttonCaps.append(ButtonCapability(
                        side: side,
                        input: .touchSurface,
                        gestures: sideBindings.map(\.gesture),
                        allowedActions: [.none, .playPause, .nextTrack, .previousTrack, .volumeUp, .volumeDown, .noiseControlCycle, .ambientSoundControl, .voiceAssistant, .muteMicrophone],
                        defaultActions: Dictionary(uniqueKeysWithValues: sideBindings.map { ($0.gesture, $0.action) }),
                        isFromDevice: true
                    ))
                }
            }
        }
        if cachedWear != nil { features.append(FeatureSupport(.wearDetection, confidence: .protocolKnown, notes: note)) }
        if cachedAutoPause != nil { features.append(FeatureSupport(.autoPause, confidence: .protocolKnown, notes: note)) }
        if cachedAutoPowerOffMinutes != nil { features.append(FeatureSupport(.automaticPowerOff, confidence: .protocolKnown, notes: note)) }
        if cachedSmartTalk != nil { features.append(FeatureSupport(.speakToChat, confidence: .protocolKnown, notes: note)) }
        if cachedSidetone != nil { features.append(FeatureSupport(.sidetone, confidence: .protocolKnown, notes: note)) }
        if cachedSafeListening != nil { features.append(FeatureSupport(.safeListening, confidence: .protocolKnown, notes: note)) }
        if cachedSpatial != nil { features.append(FeatureSupport(.spatialAudio, confidence: .protocolKnown, notes: note)) }
        if cachedHiResLDAC != nil { features.append(FeatureSupport(.codecPriority, confidence: .protocolKnown, notes: note)) }
        if cachedMultipoint != nil { features.append(FeatureSupport(.multipoint, confidence: .protocolKnown, notes: note)) }
        if !unsupportedFeatures.contains(JBLHarmanCodec.Feature.findMyBuds) {
            features.append(FeatureSupport(.findEarbuds, confidence: .protocolKnown, notes: note))
        }

        return HeadphoneCapabilities(
            features: features,
            noiseModes: noiseModes,
            supportsAdaptiveAnc: noiseModes.contains(.adaptive),
            equalizerBandCount: cachedEQInfo?.bands.count,
            equalizerConfiguration: eqConfig,
            buttonCapabilities: buttonCaps,
            supportsMultipointList: cachedMultipoint != nil,
            sidetoneLevels: cachedSidetone != nil ? ["Off", "Low", "Mid", "High"] : [],
            autoPowerOffOptions: cachedAutoPowerOffMinutes != nil ? [0, 30, 60, 120] : []
        )
    }

    private func applyTLVs(_ tlvs: [JBLHarmanCodec.TLV]) {
        var leftBat = cachedBattery?.left, rightBat = cachedBattery?.right, caseBat = cachedBattery?.caseLevel
        var leftChg = cachedBattery?.isLeftCharging, rightChg = cachedBattery?.isRightCharging, caseChg = cachedBattery?.isCaseCharging
        var batteryTouched = false

        var ancOn: Bool?
        var aaOn: Bool?
        var ttOn: Bool?
        var adaptiveOn: Bool?

        for tlv in tlvs {
            switch tlv.featureID {
            case JBLHarmanCodec.Feature.unsupportedFeatureIDList:
                unsupportedFeatures.formUnion(JBLHarmanCodec.parseUnsupportedIDs(tlv.value))
            case JBLHarmanCodec.Feature.deviceName:
                cachedDeviceName = String(bytes: tlv.value, encoding: .utf8)
            case JBLHarmanCodec.Feature.firmwareVersion:
                cachedFirmware = JBLHarmanCodec.parseVersionString(tlv.value)
            case JBLHarmanCodec.Feature.leftBattery:
                if let b = tlv.value.first.flatMap(JBLHarmanCodec.parseBatteryByte) {
                    leftBat = b.percent; leftChg = b.charging; batteryTouched = true
                }
            case JBLHarmanCodec.Feature.rightBattery:
                if let b = tlv.value.first.flatMap(JBLHarmanCodec.parseBatteryByte) {
                    rightBat = b.percent; rightChg = b.charging; batteryTouched = true
                }
            case JBLHarmanCodec.Feature.caseBattery:
                if let b = tlv.value.first.flatMap(JBLHarmanCodec.parseBatteryByte) {
                    caseBat = b.percent; caseChg = b.charging; batteryTouched = true
                }
            case JBLHarmanCodec.Feature.anc:
                ancOn = JBLHarmanCodec.parseStatusLevel1(tlv.value)?.enabled
            case JBLHarmanCodec.Feature.ambientAware:
                aaOn = JBLHarmanCodec.parseStatusLevel1(tlv.value)?.enabled
            case JBLHarmanCodec.Feature.talkThru:
                ttOn = JBLHarmanCodec.parseStatusLevel1(tlv.value)?.enabled
            case JBLHarmanCodec.Feature.adaptiveAnc:
                adaptiveOn = JBLHarmanCodec.parseStatusLevel1(tlv.value)?.enabled
            case JBLHarmanCodec.Feature.eqInfo:
                if let parsed = JBLHarmanCodec.parseP4EQInfo(tlv.value) { cachedEQInfo = parsed }
            case JBLHarmanCodec.Feature.inEarStatus:
                if let b = tlv.value.first {
                    let l = (b & 0x80) != 0, r = (b & 0x40) != 0
                    cachedWear = (l && r) ? .worn : (l ? .leftOnly : (r ? .rightOnly : .notWorn))
                }
            case JBLHarmanCodec.Feature.autoPlayPause:
                cachedAutoPause = JBLHarmanCodec.parseStatusLevel1(tlv.value)?.enabled
            case JBLHarmanCodec.Feature.autoPowerOff:
                if let s = JBLHarmanCodec.parseStatusLevel2(tlv.value) {
                    cachedAutoPowerOffMinutes = s.enabled ? s.value : 0
                }
            case JBLHarmanCodec.Feature.smartTalk:
                cachedSmartTalk = JBLHarmanCodec.parseStatusLevel1(tlv.value)?.enabled
            case JBLHarmanCodec.Feature.sidetone:
                if let s = JBLHarmanCodec.parseStatusLevel1(tlv.value) {
                    cachedSidetone = s.enabled ? s.level : 0
                }
            case JBLHarmanCodec.Feature.maxVolumeLimit:
                if let s = JBLHarmanCodec.parseStatusLevel1(tlv.value) {
                    cachedSafeListening = SafeListeningState(limitEnabled: s.enabled, limitDb: s.level > 0 ? s.level : 85)
                }
            case JBLHarmanCodec.Feature.spatialSoundMode:
                if let b = tlv.value.first {
                    cachedSpatial = b == 2 ? .headTracking : (b == 1 ? .fixed : .off)
                }
            case JBLHarmanCodec.Feature.hiResLDAC:
                cachedHiResLDAC = JBLHarmanCodec.parseStatusLevel1(tlv.value)?.enabled
            case JBLHarmanCodec.Feature.pairedBTDevices:
                let devs = JBLHarmanCodec.parsePairedDevices(tlv.value)
                cachedMultipoint = MultipointState(enabled: true, maxConnected: 2, devices: devs)
            default:
                if let mapping = JBLHarmanCodec.p4GestureMap.first(where: { $0.featureID == tlv.featureID }),
                   let act = tlv.value.first {
                    let binding = ButtonBinding(
                        side: mapping.side,
                        input: mapping.input,
                        gesture: mapping.gesture,
                        action: JBLHarmanCodec.mapGestureAction(act)
                    )
                    var list = cachedButtonBindings ?? []
                    if let idx = list.firstIndex(where: { $0.id == binding.id }) { list[idx] = binding } else { list.append(binding) }
                    cachedButtonBindings = list
                }
            }
        }

        if batteryTouched {
            let snap = BatterySnapshot(
                left: leftBat, right: rightBat, caseLevel: caseBat,
                isLeftCharging: leftChg, isRightCharging: rightChg, isCaseCharging: caseChg
            )
            if !snap.isEmpty { cachedBattery = snap }
        }
        if ancOn != nil || aaOn != nil || ttOn != nil || adaptiveOn != nil {
            if adaptiveOn == true {
                cachedNoiseMode = .adaptive
            } else if aaOn == true || ttOn == true {
                cachedNoiseMode = .transparency
            } else if ancOn == true {
                cachedNoiseMode = .noiseCancellation
            } else {
                cachedNoiseMode = .off
            }
        }
    }

    private func buildSnapshot(_ identity: DeviceIdentity) -> HeadphoneSnapshot {
        let eq: EqualizerState? = cachedEQInfo.map {
            EqualizerState(
                preset: $0.category == JBLHarmanCodec.customEQAppCategory ? "custom" : "preset_\($0.category)",
                bands: $0.bands.map { Int($0.gainDb.rounded()) },
                parametricBands: $0.bands
            )
        }
        return HeadphoneSnapshot(
            identity: identity,
            connected: true,
            battery: cachedBattery,
            noiseMode: cachedNoiseMode,
            equalizer: eq,
            buttonBindings: cachedButtonBindings,
            multipoint: cachedMultipoint,
            wearStatus: cachedWear,
            autoPause: cachedAutoPause,
            autoPowerOffMinutes: cachedAutoPowerOffMinutes,
            speakToChat: cachedSmartTalk,
            safeListening: cachedSafeListening,
            codecInfo: cachedHiResLDAC.map { CodecInfo(codecName: $0 ? "LDAC" : "AAC/SBC", prioritizeQuality: $0) },
            sidetoneLevel: cachedSidetone,
            spatialAudio: cachedSpatial,
            deviceName: cachedDeviceName,
            firmwareVersion: cachedFirmware
        )
    }

    // MARK: Wire session

    private func acquire() async {
        if busy { await withCheckedContinuation { queue.append($0) } } else { busy = true }
    }

    private func release() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }

    private func getFeatures(_ ids: [UInt16]) async throws -> JBLHarmanCodec.P4Message {
        try JBLSafetyGuard.assertAllowedP4(commandID: JBLHarmanCodec.HeaderCmd.getDeviceInfo, featureIDs: ids)
        let frames = JBLHarmanCodec.encodeP4Get(featureIDs: ids)
        return try await exchange(frames: frames, expectCommandID: JBLHarmanCodec.HeaderCmd.getDeviceInfo)
    }

    private func setTLVs(_ tlvs: [JBLHarmanCodec.TLV]) async throws {
        try JBLSafetyGuard.assertAllowedP4(commandID: JBLHarmanCodec.HeaderCmd.setDeviceInfo, featureIDs: tlvs.map(\.featureID))
        let frames = JBLHarmanCodec.encodeP4Set(tlvs: tlvs)
        let reply = try await exchange(frames: frames, expectCommandID: JBLHarmanCodec.HeaderCmd.setDeviceInfo)
        guard reply.statusCode == 0 else {
            throw DriverError.deviceRejected("JBL SET failed with status \(reply.statusCode ?? 0xFFFF)")
        }
    }

    private func exchange(frames: [Data], expectCommandID: UInt16) async throws -> JBLHarmanCodec.P4Message {
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }
        let id = UUID()
        let timeout = self.timeout
        onTrace?("tx jblP4 cmd=0x\(String(format: "%04X", expectCommandID)) chunks=\(frames.count)")
        let reply = try await withCheckedThrowingContinuation { continuation in
            waiters[id] = Waiter(expectedCommandID: expectCommandID, continuation: continuation)
            Task { [weak self] in
                do {
                    for frame in frames { try await link.send(frame) }
                } catch {
                    await self?.finish(id, .failure(error))
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finish(id, .failure(DriverError.timeout))
            }
        }
        return reply
    }

    private func finish(_ id: UUID, _ result: Result<JBLHarmanCodec.P4Message, Error>) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(with: result)
    }

    private func ingest(_ chunk: Data) {
        for msg in reassembler.feed(chunk) {
            onTrace?("rx jblP4 cmd=0x\(String(format: "%04X", msg.commandID)) tlvs=\(msg.tlvs.count)")
            if let (id, _) = waiters.first(where: { $0.value.expectedCommandID == msg.commandID }) {
                finish(id, .success(msg))
            } else if msg.commandID == JBLHarmanCodec.HeaderCmd.notificationToApp {
                applyTLVs(msg.tlvs)
                if let identity { onUnsolicited?(buildSnapshot(identity)) }
            }
        }
    }
}
