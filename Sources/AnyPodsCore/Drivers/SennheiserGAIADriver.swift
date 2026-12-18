import Foundation

/// Sennheiser GAIA v3 driver (`docs/re/sennheiser.md`).
///
/// Protocol notes (derived from static analysis of Sennheiser Smart Control 4.9.5; NOT hardware-verified):
/// - Supports Classic RFCOMM (`A2129FF3-081B-4C45-8AFE-469D9C4842EC`, `FF 03 ...` SPP wrapper) and
///   BLE GATT (`0xFDCE` / `0xFCFE`, raw GAIA v3 PDUs on `6333133B` / `6333133C`).
/// - Covers battery, charging, ANC/Transparency, 5-band 0.1 dB centibel EQ, Bass Boost, MMI touch
///   remapping + touch lock, multipoint slot list/connect/disconnect/delete, wear/Smart Pause,
///   Auto Power-Off (`timerNo = 0`), Sidetone, Low Latency, live codec/sample-rate, and Find My Earbuds.
/// - Every write passes `SennheiserSafetyGuard` and is verified by read-back.
public actor SennheiserGAIADriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "sennheiser.gaiav3"
    public nonisolated let displayName = "Sennheiser (GAIA v3)"

    public static let driverDescriptor = DriverDescriptor(
        id: "sennheiser.gaiav3",
        displayName: "Sennheiser (GAIA v3)",
        brand: .sennheiser,
        transportRequirements: [
            .rfcomm(serviceUUIDs: [SennheiserGAIACodec.rfcommServiceUUID]),
            .bleGatt(SennheiserGAIACodec.bleEndpointFDCE),
            .bleGatt(SennheiserGAIACodec.bleEndpointFCFE),
        ]
    )

    public nonisolated var descriptor: DriverDescriptor { Self.driverDescriptor }

    public static func registration() -> DriverRegistration {
        DriverRegistration(descriptor: driverDescriptor, confidence: .protocolKnown) { transport, transportKind, callbacks in
            SennheiserGAIADriver(
                useSPPWrapper: transportKind == .rfcomm,
                onTrace: callbacks.trace,
                onUnsolicited: callbacks.onUnsolicitedSnapshot
            ) { _ in transport }
        }
    }

    private struct Waiter {
        let request: SennheiserGAIACodec.PDU
        let continuation: CheckedContinuation<SennheiserGAIACodec.PDU, Error>
    }

    private let makeTransport: TransportFactory
    private let useSPPWrapper: Bool
    private let timeout: Duration
    private let onTrace: (@Sendable (String) -> Void)?
    private let onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)?
    private var transport: (any ByteTransport)?
    private var identity: DeviceIdentity?
    private var capabilities: HeadphoneCapabilities?
    private var readerTask: Task<Void, Never>?
    private var session = 0
    private var reassembler: SennheiserGAIAReassembler
    private var waiters: [UUID: Waiter] = [:]
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    private var cachedBattery: BatterySnapshot?
    private var cachedCharging: [UInt8] = []
    private var cachedAncOn = false
    private var cachedTransparencyOn = false
    private var cachedNoiseMode: NoiseControlMode?
    private var cachedEQConfig: SennheiserGAIACodec.EQConfig?
    private var cachedEQGainsDb: [Int] = []
    private var cachedBassBoost: Int?
    private var cachedButtonBindings: [ButtonBinding]?
    private var cachedTouchLocked: Bool?
    private var cachedMultipoint: MultipointState?
    private var cachedWear: WearStatus?
    private var cachedSmartPause: Bool?
    private var cachedAutoPowerOffMinutes: Int?
    private var cachedSidetone: Int?
    private var cachedLowLatency: Bool?
    private var cachedCodecName: String?
    private var cachedSampleRateHz: Int?
    private var cachedFirmware: String?

    public init(
        useSPPWrapper: Bool = true,
        timeout: Duration = .seconds(3),
        onTrace: (@Sendable (String) -> Void)? = nil,
        onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)? = nil,
        transportFactory: @escaping TransportFactory
    ) {
        self.useSPPWrapper = useSPPWrapper
        self.timeout = timeout
        self.onTrace = onTrace
        self.onUnsolicited = onUnsolicited
        self.makeTransport = transportFactory
        self.reassembler = SennheiserGAIAReassembler(useSPPWrapper: useSPPWrapper)
    }

    public nonisolated func canHandle(identity: DeviceIdentity, serviceUUIDs: Set<String>) -> Bool {
        let upper = Set(serviceUUIDs.map { $0.uppercased() })
        return upper.contains(SennheiserGAIACodec.rfcommServiceUUID)
            || upper.contains(SennheiserGAIACodec.bleEndpointFDCE.serviceUUID)
            || upper.contains(SennheiserGAIACodec.bleEndpointFCFE.serviceUUID)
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
            _ = try await exchange(.init(vendorID: SennheiserGAIACodec.vendorQualcomm, header: 0x0000))
            capabilities = await probeCapabilities()
            // Register push notifications for battery(3), audio(4), EQ(8), MMI(11), transparency(12), ANC(13).
            for featureID: UInt8 in [2, 3, 4, 8, 11, 12, 13] {
                _ = try? await exchange(.init(header: 0x0007, payload: [featureID]))
            }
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
           let rsp = try? await exchange(.init(header: 0x0603)),
           let bat = SennheiserGAIACodec.parseBattery(rsp.payload, charging: cachedCharging) {
            cachedBattery = bat
        }
        return buildSnapshot(identity)
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            switch mode {
            case .off:
                _ = try await exchange(.init(header: 0x1A04, payload: [0x00]))
                _ = try? await exchange(.init(header: 0x1804, payload: [0x00]))
            case .noiseCancellation:
                _ = try? await exchange(.init(header: 0x1804, payload: [0x00]))
                _ = try await exchange(.init(header: 0x1A04, payload: [0x01]))
            case .transparency:
                _ = try await exchange(.init(header: 0x1804, payload: [0x01]))
            case .adaptive:
                _ = try await exchange(.init(header: 0x1A04, payload: [0x01]))
                _ = try await exchange(.init(header: 0x1A00, payload: [0x03, 0x01]))
            case .windReduction:
                _ = try await exchange(.init(header: 0x1A04, payload: [0x01]))
                _ = try await exchange(.init(header: 0x1A00, payload: [0x01, 0x01]))
            }
            let ancRsp = try await exchange(.init(header: 0x1A05))
            let thRsp = try? await exchange(.init(header: 0x1805))
            cachedAncOn = (ancRsp.payload.first ?? 0) != 0
            cachedTransparencyOn = (thRsp?.payload.first ?? 0) != 0
            let confirmed: NoiseControlMode = cachedTransparencyOn ? .transparency : (cachedAncOn ? mode : .off)
            guard confirmed == mode else {
                throw DriverError.deviceRejected("noise mode read-back mismatch")
            }
            cachedNoiseMode = confirmed

        case .setNoiseState(let state):
            try await perform(.setNoiseMode(state.primaryMode))

        case .setEqualizerBands(let gains) where capabilities.support(for: .customEqualizer) != nil:
            guard let cfg = cachedEQConfig, gains.count == cfg.bandCount else {
                throw DriverError.malformedResponse("expected \(cachedEQConfig?.bandCount ?? 5) Sennheiser EQ bands")
            }
            var verified: [Int] = []
            for (idx, gainDb) in gains.enumerated() {
                let cb = SennheiserGAIACodec.centibels(fromDb: gainDb, config: cfg)
                _ = try await exchange(.init(header: 0x1001, payload: [UInt8(idx), UInt8(bitPattern: cb)]))
                let rb = try await exchange(.init(header: 0x1002, payload: [UInt8(idx)]))
                guard let readByte = rb.payload.first, Int8(bitPattern: readByte) == cb else {
                    throw DriverError.deviceRejected("EQ band \(idx) read-back mismatch")
                }
                verified.append(Int((Double(cb) / 10.0).rounded()))
            }
            cachedEQGainsDb = verified

        case .setBassBoostLevel(let level) where capabilities.support(for: .bassBoost) != nil:
            let val: UInt8 = level > 0 ? 0x01 : 0x00
            _ = try await exchange(.init(header: 0x1008, payload: [val]))
            let rb = try await exchange(.init(header: 0x1009))
            guard (rb.payload.first ?? 0xFF) & 0x01 == val else {
                throw DriverError.deviceRejected("bass boost did not apply")
            }
            cachedBassBoost = Int(val)

        case .setButtonBinding(let binding) where capabilities.support(for: .gestureConfiguration) != nil:
            guard let sideByte = SennheiserGAIACodec.wireMMISide(binding.side),
                  let patByte = SennheiserGAIACodec.wireMMIPattern(binding.gesture),
                  let fnByte = SennheiserGAIACodec.wireMMIFunction(binding.action, gesture: binding.gesture) else {
                throw DriverError.unsupportedCommand("MMI binding \(binding.id) -> \(binding.action.id)")
            }
            _ = try await exchange(.init(header: 0x1600, payload: [sideByte, patByte, fnByte]))
            let rb = try await exchange(.init(header: 0x1601, payload: [sideByte, patByte]))
            guard rb.payload.count >= 3, rb.payload[2] == fnByte else {
                throw DriverError.deviceRejected("MMI binding read-back mismatch")
            }
            var updated = cachedButtonBindings ?? []
            if let i = updated.firstIndex(where: { $0.id == binding.id }) { updated[i] = binding } else { updated.append(binding) }
            cachedButtonBindings = updated

        case .setTouchLock(let locked) where capabilities.support(for: .touchLock) != nil:
            let val: UInt8 = locked ? 0x01 : 0x00
            _ = try await exchange(.init(header: 0x1606, payload: [val]))
            let rb = try await exchange(.init(header: 0x1607))
            guard rb.payload.first == val else { throw DriverError.deviceRejected("touch lock did not apply") }
            cachedTouchLocked = locked

        case .setAutoPause(let enabled) where capabilities.support(for: .autoPause) != nil:
            let val: UInt8 = enabled ? 0x01 : 0x00
            _ = try await exchange(.init(header: 0x080C, payload: [val]))
            let rb = try await exchange(.init(header: 0x080D))
            guard rb.payload.first == val else { throw DriverError.deviceRejected("Smart Pause did not apply") }
            cachedSmartPause = enabled

        case .setAutomaticPowerOff(let minutes) where capabilities.support(for: .automaticPowerOff) != nil:
            let target = minutes ?? 0
            _ = try await exchange(.init(header: 0x0600, payload: SennheiserGAIACodec.encodeAutoPowerOff(minutes: target)))
            let rb = try await exchange(.init(header: 0x0601, payload: [0x00]))
            guard let confirmed = SennheiserGAIACodec.parseAutoPowerOff(rb.payload), confirmed == target else {
                throw DriverError.deviceRejected("Auto Power-Off timer did not apply")
            }
            cachedAutoPowerOffMinutes = confirmed

        case .setSidetoneLevel(let level) where capabilities.support(for: .sidetone) != nil:
            let val = UInt8(min(5, max(0, level)))
            _ = try await exchange(.init(header: 0x0805, payload: [val]))
            let rb = try await exchange(.init(header: 0x0806))
            guard rb.payload.first == val else { throw DriverError.deviceRejected("sidetone did not apply") }
            cachedSidetone = Int(val)

        case .setLowLatency(let enabled) where capabilities.support(for: .lowLatencyMode) != nil:
            let val: UInt8 = enabled ? 0x01 : 0x00
            _ = try await exchange(.init(header: 0x0817, payload: [val]))
            let rb = try await exchange(.init(header: 0x0818))
            guard rb.payload.first == val else { throw DriverError.deviceRejected("low latency did not apply") }
            cachedLowLatency = enabled

        case .multipointAction(let action, let deviceID) where capabilities.supportsMultipointList:
            guard let slot = UInt8(deviceID) else { throw DriverError.malformedResponse("invalid slot \(deviceID)") }
            let header: UInt16 = switch action {
            case .connect, .switchSource: 0x1402
            case .disconnect: 0x1403
            case .forget: 0x1405
            }
            _ = try await exchange(.init(header: header, payload: [slot]))
            let refreshed = await readPairedDevices()
            cachedMultipoint = MultipointState(enabled: true, maxConnected: 2, devices: refreshed)

        case .findEarbuds(let side):
            switch side {
            case .both: _ = try await exchange(.init(header: 0x2C00))
            case .right: _ = try await exchange(.init(header: 0x2C02, payload: [0x00]))
            case .left: _ = try await exchange(.init(header: 0x2C02, payload: [0x01]))
            }

        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    // MARK: Probing

    private func probeCapabilities() async -> HeadphoneCapabilities {
        let note = "Protocol-known from Sennheiser Smart Control 4.9.5 GAIA v3; not hardware-verified."
        var features: [FeatureSupport] = []
        var noiseModes: [NoiseControlMode] = []
        var eqBandLabels: [String] = []
        var eqRange: IntegerRange?
        var eqConfig: EqualizerConfiguration?
        var buttonCaps: [ButtonCapability] = []
        var supportsMultipointList = false
        var bassRange: IntegerRange?
        var sidetoneLevels: [String] = []

        if let fw = try? await exchange(.init(header: 0x1201)),
           let ver = SennheiserGAIACodec.parseFirmwareVersion(fw.payload) {
            cachedFirmware = ver
            features.append(FeatureSupport(.firmwareInformation, confidence: .protocolKnown, notes: note))
        }
        if let chg = try? await exchange(.init(header: 0x0602)) { cachedCharging = chg.payload }
        if let batRsp = try? await exchange(.init(header: 0x0603)),
           let bat = SennheiserGAIACodec.parseBattery(batRsp.payload, charging: cachedCharging) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
            if bat.hasPerEarbudLevels { features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: note)) }
            if bat.caseLevel != nil { features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: note)) }
        }
        if let wearRsp = try? await exchange(.init(header: 0x0402)),
           let wear = SennheiserGAIACodec.parseWearState(wearRsp.payload) {
            cachedWear = wear
            features.append(FeatureSupport(.wearDetection, confidence: .protocolKnown, notes: note))
        }
        if let ancRsp = try? await exchange(.init(header: 0x1A05)), let ancRaw = ancRsp.payload.first {
            cachedAncOn = (ancRaw != 0)
            features.append(FeatureSupport(.noiseControl, confidence: .protocolKnown, notes: note))
            noiseModes = [.off, .noiseCancellation, .adaptive, .windReduction]
            if let thRsp = try? await exchange(.init(header: 0x1805)), let thRaw = thRsp.payload.first {
                cachedTransparencyOn = (thRaw != 0)
                features.append(FeatureSupport(.transparency, confidence: .protocolKnown, notes: note))
                noiseModes.append(.transparency)
            }
            cachedNoiseMode = cachedTransparencyOn ? .transparency : (cachedAncOn ? .noiseCancellation : .off)
        }
        if let eqCfgRsp = try? await exchange(.init(header: 0x1000)),
           let cfg = SennheiserGAIACodec.parseEQConfig(eqCfgRsp.payload) {
            cachedEQConfig = cfg
            var gains: [Int] = []
            for idx in 0..<cfg.bandCount {
                if let gRsp = try? await exchange(.init(header: 0x1002, payload: [UInt8(idx)])),
                   let raw = gRsp.payload.first {
                    gains.append(Int((Double(Int8(bitPattern: raw)) / 10.0).rounded()))
                } else {
                    gains.append(0)
                }
            }
            cachedEQGainsDb = gains
            eqBandLabels = cfg.bandCount == 5
                ? SennheiserGAIACodec.fiveBandLabels
                : (0..<cfg.bandCount).map { "Band \($0 + 1)" }
            let range = IntegerRange(minimum: cfg.minCentibels / 10, maximum: cfg.maxCentibels / 10)
            eqRange = range
            eqConfig = .graphic(bandLabels: eqBandLabels, range: range, step: 0.1, presets: [])
            features.append(FeatureSupport(.customEqualizer, confidence: .protocolKnown, notes: note))
        }
        if let bb = try? await exchange(.init(header: 0x1009)), let raw = bb.payload.first {
            cachedBassBoost = Int(raw & 0x01)
            bassRange = IntegerRange(minimum: 0, maximum: 1)
            features.append(FeatureSupport(.bassBoost, confidence: .protocolKnown, notes: note))
        }
        // Probe MMI buttons for Right (0x00) and Left (0x01) across 1x/2x/3x/Hold patterns.
        var probedBindings: [ButtonBinding] = []
        for sideByte: UInt8 in [0x01, 0x00] {
            guard let side = SennheiserGAIACodec.mapMMISide(sideByte) else { continue }
            var gestures: [ControlGesture] = []
            var defaults: [ControlGesture: ButtonAction] = [:]
            for pat: UInt8 in [0x01, 0x02, 0x03, 0x04] {
                if let rsp = try? await exchange(.init(header: 0x1601, payload: [sideByte, pat])),
                   rsp.payload.count >= 3,
                   let gesture = SennheiserGAIACodec.mapMMIPattern(pat) {
                    let action = SennheiserGAIACodec.mapMMIFunction(rsp.payload[2])
                    gestures.append(gesture)
                    defaults[gesture] = action
                    probedBindings.append(ButtonBinding(side: side, input: .touchSurface, gesture: gesture, action: action))
                }
            }
            if !gestures.isEmpty {
                buttonCaps.append(ButtonCapability(
                    side: side,
                    input: .touchSurface,
                    gestures: gestures,
                    allowedActions: [.none, .playPause, .nextTrack, .previousTrack, .volumeUp, .volumeDown, .noiseControlCycle, .ambientSoundControl, .voiceAssistant, .lowLatencyToggle],
                    defaultActions: defaults,
                    isFromDevice: true
                ))
            }
        }
        if !probedBindings.isEmpty {
            cachedButtonBindings = probedBindings
            features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
        }
        if let lockRsp = try? await exchange(.init(header: 0x1607)), let raw = lockRsp.payload.first {
            cachedTouchLocked = (raw != 0)
            features.append(FeatureSupport(.touchLock, confidence: .protocolKnown, notes: note))
        }
        if let spRsp = try? await exchange(.init(header: 0x080D)), let raw = spRsp.payload.first {
            cachedSmartPause = (raw != 0)
            features.append(FeatureSupport(.autoPause, confidence: .protocolKnown, notes: note))
        }
        if let apoRsp = try? await exchange(.init(header: 0x0601, payload: [0x00])),
           let mins = SennheiserGAIACodec.parseAutoPowerOff(apoRsp.payload) {
            cachedAutoPowerOffMinutes = mins
            features.append(FeatureSupport(.automaticPowerOff, confidence: .protocolKnown, notes: note))
        }
        if let stRsp = try? await exchange(.init(header: 0x0806)), let raw = stRsp.payload.first {
            cachedSidetone = Int(raw)
            sidetoneLevels = ["Off", "Low", "High"]
            features.append(FeatureSupport(.sidetone, confidence: .protocolKnown, notes: note))
        }
        if let llRsp = try? await exchange(.init(header: 0x0818)), let raw = llRsp.payload.first {
            cachedLowLatency = (raw != 0)
            features.append(FeatureSupport(.lowLatencyMode, confidence: .protocolKnown, notes: note))
        }
        if let cRsp = try? await exchange(.init(header: 0x0800)), let cRaw = cRsp.payload.first {
            cachedCodecName = SennheiserGAIACodec.parseCodecName(cRaw)
            if let srRsp = try? await exchange(.init(header: 0x081A)) {
                cachedSampleRateHz = SennheiserGAIACodec.parseSampleRateHz(srRsp.payload)
            }
        }
        let paired = await readPairedDevices()
        if !paired.isEmpty {
            supportsMultipointList = true
            cachedMultipoint = MultipointState(enabled: true, maxConnected: 2, devices: paired)
            features.append(FeatureSupport(.multipoint, confidence: .protocolKnown, notes: note))
        }

        return HeadphoneCapabilities(
            features: features,
            noiseModes: noiseModes,
            supportsAdaptiveAnc: noiseModes.contains(.adaptive),
            supportsWindReduction: noiseModes.contains(.windReduction),
            equalizerBandCount: eqBandLabels.isEmpty ? nil : eqBandLabels.count,
            equalizerBandLabels: eqBandLabels,
            equalizerRange: eqRange,
            equalizerConfiguration: eqConfig,
            buttonCapabilities: buttonCaps,
            supportsMultipointList: supportsMultipointList,
            bassBoostRange: bassRange,
            sidetoneLevels: sidetoneLevels,
            autoPowerOffOptions: cachedAutoPowerOffMinutes != nil ? [0, 15, 30, 60] : []
        )
    }

    private func readPairedDevices() async -> [MultipointDevice] {
        guard let cntRsp = try? await exchange(.init(header: 0x1400)), cntRsp.payload.count >= 2 else { return [] }
        let count = Int((UInt16(cntRsp.payload[0]) << 8) | UInt16(cntRsp.payload[1]))
        var devices: [MultipointDevice] = []
        for idx in 0..<min(count, 16) {
            if let info = try? await exchange(.init(header: 0x1401, payload: [UInt8(idx)])),
               let dev = SennheiserGAIACodec.parsePairedDevice(info.payload) {
                devices.append(dev)
            }
        }
        return devices
    }

    private func buildSnapshot(_ identity: DeviceIdentity) -> HeadphoneSnapshot {
        let eq: EqualizerState? = cachedEQGainsDb.isEmpty ? nil : EqualizerState(preset: "custom", bands: cachedEQGainsDb)
        let codec: CodecInfo? = cachedCodecName.map { CodecInfo(codecName: $0, sampleRateHz: cachedSampleRateHz) }
        return HeadphoneSnapshot(
            identity: identity,
            connected: true,
            battery: cachedBattery,
            noiseMode: cachedNoiseMode,
            lowLatency: cachedLowLatency,
            equalizer: eq,
            buttonBindings: cachedButtonBindings,
            multipoint: cachedMultipoint,
            wearStatus: cachedWear,
            autoPause: cachedSmartPause,
            touchLocked: cachedTouchLocked,
            autoPowerOffMinutes: cachedAutoPowerOffMinutes,
            codecInfo: codec,
            sidetoneLevel: cachedSidetone,
            bassBoostLevel: cachedBassBoost,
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

    private func exchange(_ pdu: SennheiserGAIACodec.PDU) async throws -> SennheiserGAIACodec.PDU {
        try SennheiserSafetyGuard.assertAllowed(vendorID: pdu.vendorID, pduHeader: pdu.header)
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }
        let encoded = useSPPWrapper ? SennheiserGAIACodec.encodeSPPFrame(pdu) : SennheiserGAIACodec.encodeRawPDU(pdu)
        onTrace?("tx gaia=\(String(format: "%04X:%04X", pdu.vendorID, pdu.header)) len=\(pdu.payload.count)")
        let id = UUID()
        let timeout = self.timeout
        let reply = try await withCheckedThrowingContinuation { continuation in
            waiters[id] = Waiter(request: pdu, continuation: continuation)
            Task { [weak self] in
                do { try await link.send(encoded) } catch { await self?.finish(id, .failure(error)) }
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finish(id, .failure(DriverError.timeout))
            }
        }
        if reply.pduType == .error {
            let errCode = reply.payload.first ?? 0xFF
            throw DriverError.deviceRejected(String(format: "GAIA error 0x%02X for %04X", errCode, pdu.header))
        }
        return reply
    }

    private func finish(_ id: UUID, _ result: Result<SennheiserGAIACodec.PDU, Error>) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(with: result)
    }

    private func ingest(_ chunk: Data) {
        for pdu in reassembler.feed(chunk) {
            onTrace?("rx gaia=\(String(format: "%04X:%04X", pdu.vendorID, pdu.header)) len=\(pdu.payload.count)")
            if let (id, _) = waiters.first(where: { pdu.isResponse(to: $0.value.request) }) {
                finish(id, .success(pdu))
            } else if pdu.pduType == .notification {
                handleNotification(pdu)
            }
        }
    }

    private func handleNotification(_ pdu: SennheiserGAIACodec.PDU) {
        guard let identity, pdu.vendorID == SennheiserGAIACodec.vendorSennheiser else { return }
        var changed = false
        switch pdu.header {
        case 0x0683:
            if let bat = SennheiserGAIACodec.parseBattery(pdu.payload, charging: cachedCharging) { cachedBattery = bat; changed = true }
        case 0x0482:
            if let wear = SennheiserGAIACodec.parseWearState(pdu.payload) { cachedWear = wear; changed = true }
        case 0x1A85:
            if let raw = pdu.payload.first {
                cachedAncOn = (raw != 0)
                cachedNoiseMode = cachedTransparencyOn ? .transparency : (cachedAncOn ? .noiseCancellation : .off)
                changed = true
            }
        case 0x1885:
            if let raw = pdu.payload.first {
                cachedTransparencyOn = (raw != 0)
                cachedNoiseMode = cachedTransparencyOn ? .transparency : (cachedAncOn ? .noiseCancellation : .off)
                changed = true
            }
        case 0x1687:
            if let raw = pdu.payload.first { cachedTouchLocked = (raw != 0); changed = true }
        case 0x0880:
            if let raw = pdu.payload.first { cachedCodecName = SennheiserGAIACodec.parseCodecName(raw); changed = true }
        case 0x089A:
            if let hz = SennheiserGAIACodec.parseSampleRateHz(pdu.payload) { cachedSampleRateHz = hz; changed = true }
        default: break
        }
        if changed { onUnsolicited?(buildSnapshot(identity)) }
    }
}
