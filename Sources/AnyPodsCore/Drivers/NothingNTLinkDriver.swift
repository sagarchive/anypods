import Foundation

/// Nothing / CMF NT Link driver (`docs/re/nothing.md`).
///
/// Protocol notes (derived from static analysis of Nothing X 3.10.6; NOT hardware-verified):
/// - Classic RFCOMM UUID: `aeac4a03-dff5-498f-843a-34487cf133eb`; BLE GATT fallback: `0xFD90`.
/// - Read-only connect probe discovers battery, ANC, low latency, EQ (presets, 3-band, 8-band parametric),
///   gesture mappings (`0xC018`), wear detection (`0xC00E`), multipoint (`0xC027`/`0xC028`),
///   Ultra Bass (`0xC04E`), spatial audio (`0xC04F`), high-res codec (`0xC029`), and firmware (`0xC042`).
/// - Every write passes `NothingSafetyGuard` and is followed by a read-back query.
public actor NothingNTLinkDriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "nothing.ntlink"
    public nonisolated let displayName = "Nothing / CMF (NT Link)"

    public static let bleEndpoint = BLEEndpointDescriptor(
        serviceUUID: "0000FD90-0000-1000-8000-00805F9B34FB",
        writeCharacteristicUUID: "68745353-1810-4B13-83A2-C1B21B652C9B",
        notifyCharacteristicUUID: "CA235943-1810-45E6-8326-FC8CA3BC45CE"
    )

    public static let driverDescriptor = DriverDescriptor(
        id: "nothing.ntlink",
        displayName: "Nothing / CMF (NT Link)",
        brand: .nothing,
        brands: [.nothing, .cmf],
        transportRequirements: [
            .rfcomm(serviceUUIDs: [NothingFrameCodec.serviceUUID]),
            .bleGatt(bleEndpoint),
        ]
    )

    public nonisolated var descriptor: DriverDescriptor { Self.driverDescriptor }

    public static func registration() -> DriverRegistration {
        DriverRegistration(descriptor: driverDescriptor, confidence: .protocolKnown) { transport, callbacks in
            NothingNTLinkDriver(onTrace: callbacks.trace, onUnsolicited: callbacks.onUnsolicitedSnapshot) { _ in transport }
        }
    }

    private struct Waiter {
        let expectedCommand: UInt16
        let continuation: CheckedContinuation<NothingFrameCodec.Frame, Error>
    }

    private let makeTransport: TransportFactory
    private let timeout: Duration
    private let probeTimeout: Duration
    private let onTrace: (@Sendable (String) -> Void)?
    private let onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)?
    var transport: (any ByteTransport)?
    var identity: DeviceIdentity?
    var capabilities: HeadphoneCapabilities?
    private var readerTask: Task<Void, Never>?
    private var session = 0
    private var reassembler = NothingFrameReassembler()
    private var waiters: [UUID: Waiter] = [:]
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    var cachedBattery: BatterySnapshot?
    var cachedNoiseMode: NoiseControlMode?
    var cachedLowLatency: Bool?
    var cachedEqualizer: EqualizerState?
    var cachedAdvancedEqEnabled: Bool?
    var cachedTotalGainDb: Double = 0
    var cachedRawGestures: [NothingProtocol.RawGestureTuple] = []
    var cachedButtonBindings: [ButtonBinding]?
    var cachedMultipoint: MultipointState?
    var cachedWearDetection: Bool?
    var cachedUltraBass: Int?
    var cachedSpatialAudio: SpatialAudioMode?
    var cachedHighResCodec: Bool?
    var cachedFirmwareVersion: String?

    public init(
        timeout: Duration = .seconds(3),
        probeTimeout: Duration = .milliseconds(120),
        onTrace: (@Sendable (String) -> Void)? = nil,
        onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)? = nil,
        transportFactory: @escaping TransportFactory
    ) {
        self.timeout = timeout
        self.probeTimeout = min(timeout, probeTimeout)
        self.onTrace = onTrace
        self.onUnsolicited = onUnsolicited
        self.makeTransport = transportFactory
    }

    public nonisolated func canHandle(identity: DeviceIdentity, serviceUUIDs: Set<String>) -> Bool {
        serviceUUIDs.contains { $0.lowercased() == NothingFrameCodec.serviceUUID }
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
            _ = try await exchange(NothingCommandFactory.getDeviceInfo(), expectCommand: NothingProtocol.Cmd.getDeviceInfo)
            capabilities = await probeCapabilities()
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
           let reply = try? await exchange(NothingCommandFactory.getBattery(), expectCommand: NothingProtocol.Cmd.getBattery),
           let parsed = Self.parseBattery(reply.payload) {
            cachedBattery = parsed
        }
        if capabilities.support(for: .noiseControl) != nil,
           let reply = try? await exchange(NothingCommandFactory.getNoiseControl(), expectCommand: NothingProtocol.Cmd.getNoiseControl),
           let parsed = Self.parseNoiseMode(reply.payload) {
            cachedNoiseMode = parsed
        }
        if capabilities.support(for: .lowLatencyMode) != nil,
           let reply = try? await exchange(NothingCommandFactory.getLowLatency(), expectCommand: NothingProtocol.Cmd.getLowLatency),
           let parsed = Self.parseLowLatency(reply.payload) {
            cachedLowLatency = parsed
        }
        return buildSnapshot(identity: identity)
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        try await performStage2(command, capabilities: capabilities)
    }

    // MARK: Probing

    private func probeCapabilities() async -> HeadphoneCapabilities {
        let note = "Protocol-known from Nothing X 3.10.6; not hardware-verified."
        var features: [FeatureSupport] = []
        var modes: [NoiseControlMode] = []
        var eqPresets: [EqualizerPreset] = []
        var eqConfig: EqualizerConfiguration?
        var buttonCaps: [ButtonCapability] = []
        var supportsMultipointList = false
        var bassBoostRange: IntegerRange?

        if let reply = try? await exchange(NothingCommandFactory.getBattery(), expectCommand: NothingProtocol.Cmd.getBattery),
           let bat = Self.parseBattery(reply.payload) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
            if bat.hasPerEarbudLevels { features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: note)) }
            if bat.caseLevel != nil { features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: note)) }
        }
        if let reply = try? await exchange(NothingCommandFactory.getNoiseControl(), expectCommand: NothingProtocol.Cmd.getNoiseControl),
           let mode = Self.parseNoiseMode(reply.payload) {
            cachedNoiseMode = mode
            features += [.noiseControl, .transparency].map { FeatureSupport($0, confidence: .protocolKnown, notes: note) }
            modes = [.off, .noiseCancellation, .transparency, .adaptive]
        }
        if let reply = try? await exchange(NothingCommandFactory.getLowLatency(), expectCommand: NothingProtocol.Cmd.getLowLatency),
           let ll = Self.parseLowLatency(reply.payload) {
            cachedLowLatency = ll
            features.append(FeatureSupport(.lowLatencyMode, confidence: .protocolKnown, notes: note))
        }

        // Optional Stage 2 probes use `probeTimeout` so models that stay silent connect quickly.
        if let reply = try? await probeExchange(NothingCommandFactory.getFirmwareVersion(), expectCommand: NothingProtocol.Cmd.getFirmwareVersion),
           let fw = String(data: reply.payload, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters.union(.whitespaces)),
           !fw.isEmpty {
            cachedFirmwareVersion = fw
            features.append(FeatureSupport(.firmwareInformation, confidence: .protocolKnown, notes: note))
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getEqPreset(), expectCommand: NothingProtocol.Cmd.getEqPreset),
           let preset = NothingProtocol.parseEqPreset(reply.payload) {
            eqPresets = NothingProtocol.eqPresets.map(\.preset)
            cachedEqualizer = EqualizerState(preset: preset, bands: [])
            features.append(FeatureSupport(.equalizerPresets, confidence: .protocolKnown, notes: note))
            eqConfig = .presetOnly(presets: eqPresets)
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getSimpleEq(), expectCommand: NothingProtocol.Cmd.getSimpleEq),
           let simple = NothingProtocol.parseSimpleEq(reply.payload) {
            cachedTotalGainDb = simple.totalGainDb
            cachedEqualizer = EqualizerState(
                preset: cachedEqualizer?.preset ?? "custom",
                bands: simple.bands.map { Int($0.gainDb.rounded()) },
                parametricBands: simple.bands
            )
            features.append(FeatureSupport(.customEqualizer, confidence: .protocolKnown, notes: note))
            eqConfig = .graphic(
                bandLabels: ["Bass", "Mid", "Treble"],
                range: IntegerRange(minimum: -6, maximum: 6),
                step: 1.0,
                presets: eqPresets
            )
        }
        if let modeReply = try? await probeExchange(NothingCommandFactory.getAdvancedEqMode(), expectCommand: NothingProtocol.Cmd.getAdvancedEqMode),
           let bandsReply = try? await probeExchange(NothingCommandFactory.getAdvancedEqBands(), expectCommand: NothingProtocol.Cmd.getAdvancedEqBands),
           let adv = NothingProtocol.parseAdvancedEq(bandsReply.payload) {
            cachedAdvancedEqEnabled = (modeReply.payload.first ?? 0) != 0
            cachedTotalGainDb = adv.totalGainDb
            cachedEqualizer = EqualizerState(
                preset: cachedAdvancedEqEnabled == true ? "advanced_custom" : (cachedEqualizer?.preset ?? "balanced"),
                bands: adv.bands.map { Int($0.gainDb.rounded()) },
                parametricBands: adv.bands
            )
            features.append(FeatureSupport(.parametricEqualizer, confidence: .protocolKnown, notes: note))
            eqConfig = .parametric(
                bandCount: adv.bands.count,
                gainRange: DoubleRange(minimum: -12.0, maximum: 12.0),
                frequencyRangeHz: DoubleRange(minimum: 20.0, maximum: 20000.0),
                qRange: DoubleRange(minimum: 0.1, maximum: 20.0),
                presets: eqPresets
            )
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getGestures(), expectCommand: NothingProtocol.Cmd.getGestures),
           let tuples = NothingProtocol.parseGestureTuples(reply.payload), !tuples.isEmpty {
            let bindings = tuples.compactMap(NothingProtocol.toButtonBinding)
            if !bindings.isEmpty {
                cachedRawGestures = tuples
                cachedButtonBindings = bindings
                features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
                buttonCaps = buildButtonCapabilities(from: bindings)
            }
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getWearDetection(), expectCommand: NothingProtocol.Cmd.getWearDetection),
           let wear = NothingProtocol.parseWearDetection(reply.payload) {
            cachedWearDetection = wear
            features.append(FeatureSupport(.wearDetection, confidence: .protocolKnown, notes: note))
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getMultipointEnabled(), expectCommand: NothingProtocol.Cmd.getMultipointEnabled),
           let raw = reply.payload.first {
            let enabled = (raw != 0)
            var devices: [MultipointDevice] = []
            if let listReply = try? await probeExchange(NothingCommandFactory.getMultipointList(), expectCommand: NothingProtocol.Cmd.getMultipointList),
               let parsed = NothingProtocol.parseMultipointList(listReply.payload) {
                devices = parsed
                supportsMultipointList = true
            }
            cachedMultipoint = MultipointState(enabled: enabled, maxConnected: 2, devices: devices)
            features.append(FeatureSupport(.multipoint, confidence: .protocolKnown, notes: note))
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getUltraBass(), expectCommand: NothingProtocol.Cmd.getUltraBass),
           let level = NothingProtocol.parseUltraBass(reply.payload) {
            cachedUltraBass = level
            bassBoostRange = IntegerRange(minimum: 0, maximum: 5)
            features.append(FeatureSupport(.bassBoost, confidence: .protocolKnown, notes: note))
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getSpatialAudio(), expectCommand: NothingProtocol.Cmd.getSpatialAudio),
           let spatial = NothingProtocol.parseSpatialAudio(reply.payload) {
            cachedSpatialAudio = spatial
            features.append(FeatureSupport(.spatialAudio, confidence: .protocolKnown, notes: note))
        }
        if let reply = try? await probeExchange(NothingCommandFactory.getHighResCodec(), expectCommand: NothingProtocol.Cmd.getHighResCodec),
           let raw = reply.payload.first {
            cachedHighResCodec = (raw != 0)
            features.append(FeatureSupport(.codecPriority, confidence: .protocolKnown, notes: note))
        }

        return HeadphoneCapabilities(
            features: features,
            noiseModes: modes,
            supportsAdaptiveAnc: modes.contains(.adaptive),
            equalizerBandCount: cachedEqualizer?.bands.isEmpty == false ? cachedEqualizer?.bands.count : nil,
            equalizerPresets: eqPresets,
            equalizerConfiguration: eqConfig,
            buttonCapabilities: buttonCaps,
            supportsMultipointList: supportsMultipointList,
            bassBoostRange: bassBoostRange
        )
    }

    private func buildButtonCapabilities(from bindings: [ButtonBinding]) -> [ButtonCapability] {
        var grouped: [String: (side: ControlSide, input: ControlInput, gestures: [ControlGesture], defaults: [ControlGesture: ButtonAction])] = [:]
        var order: [String] = []
        for binding in bindings {
            let key = "\(binding.side.rawValue).\(binding.input.rawValue)"
            if grouped[key] == nil {
                order.append(key)
                grouped[key] = (binding.side, binding.input, [], [:])
            }
            if !grouped[key]!.gestures.contains(binding.gesture) {
                grouped[key]!.gestures.append(binding.gesture)
            }
            grouped[key]!.defaults[binding.gesture] = binding.action
        }
        return order.compactMap { key in
            guard let item = grouped[key] else { return nil }
            var allowed = NothingProtocol.standardAllowedActions
            for action in item.defaults.values where !allowed.contains(action) { allowed.append(action) }
            return ButtonCapability(
                side: item.side,
                input: item.input,
                gestures: item.gestures,
                allowedActions: allowed,
                defaultActions: item.defaults,
                isFromDevice: true
            )
        }
    }

    func buildSnapshot(identity: DeviceIdentity) -> HeadphoneSnapshot {
        HeadphoneSnapshot(
            identity: identity,
            connected: true,
            battery: cachedBattery,
            noiseMode: cachedNoiseMode,
            lowLatency: cachedLowLatency,
            equalizer: cachedEqualizer,
            buttonBindings: cachedButtonBindings,
            multipoint: cachedMultipoint,
            autoPause: cachedWearDetection,
            codecInfo: cachedHighResCodec.map { CodecInfo(codecName: $0 ? "LHDC/LDAC" : "AAC/SBC", prioritizeQuality: $0) },
            spatialAudio: cachedSpatialAudio,
            bassBoostLevel: cachedUltraBass,
            firmwareVersion: cachedFirmwareVersion
        )
    }

    // MARK: Payload parsers

    public static func parseNoiseMode(_ payload: Data) -> NoiseControlMode? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 2 else { return nil }
        switch bytes[1] {
        case 0x01, 0x02, 0x03: return .noiseCancellation
        case 0x04: return .adaptive
        case 0x05: return .off
        case 0x07: return .transparency
        default: return nil
        }
    }

    public static func parseLowLatency(_ payload: Data) -> Bool? {
        let bytes = [UInt8](payload)
        guard let first = bytes.first else { return nil }
        switch first {
        case 0x01: return true
        case 0x02, 0x00: return false
        default: return nil
        }
    }

    public static func parseBattery(_ payload: Data) -> BatterySnapshot? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 3 else { return nil }
        let count = Int(bytes[0])
        guard count > 0, bytes.count >= 1 + count * 2 else { return nil }

        var left: Int?, right: Int?, caseLevel: Int?, device: Int?
        var leftCharging: Bool?, rightCharging: Bool?, caseCharging: Bool?, deviceCharging: Bool?

        for i in 0..<count {
            let id = bytes[1 + i * 2]
            let raw = bytes[2 + i * 2]
            let level = Int(raw & 0x7F)
            guard level <= 100 else { continue }
            let charging = (raw & 0x80) != 0
            switch id {
            case 0x02: left = level; leftCharging = charging
            case 0x03: right = level; rightCharging = charging
            case 0x04: caseLevel = level; caseCharging = charging
            default: device = level; deviceCharging = charging
            }
        }
        let snap = BatterySnapshot(
            left: left, right: right, caseLevel: caseLevel, device: device,
            isCharging: deviceCharging, isLeftCharging: leftCharging,
            isRightCharging: rightCharging, isCaseCharging: caseCharging
        )
        return snap.isEmpty ? nil : snap
    }

    static func toNothingMode(_ mode: NoiseControlMode) -> NothingListeningMode? {
        switch mode {
        case .noiseCancellation: .noiseCancellation(.high)
        case .adaptive: .noiseCancellation(.adaptive)
        case .off: .off
        case .transparency: .transparency
        case .windReduction: nil
        }
    }

    // MARK: Wire session

    private func acquire() async {
        if busy { await withCheckedContinuation { queue.append($0) } } else { busy = true }
    }

    private func release() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }

    func sendOnly(_ frame: NothingFrameCodec.Frame) async throws {
        try NothingSafetyGuard.assertAllowed(frame.command)
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }
        let encoded = NothingFrameCodec.encode(frame)
        onTrace?("tx cmd=0x\(String(format: "%04X", frame.command)) len=\(frame.payload.count)")
        try await link.send(encoded)
    }

    func exchange(_ frame: NothingFrameCodec.Frame, expectCommand: UInt16) async throws -> NothingFrameCodec.Frame {
        try await exchange(frame, expectCommand: expectCommand, customTimeout: timeout)
    }

    private func probeExchange(_ frame: NothingFrameCodec.Frame, expectCommand: UInt16) async throws -> NothingFrameCodec.Frame {
        try await exchange(frame, expectCommand: expectCommand, customTimeout: probeTimeout)
    }

    private func exchange(
        _ frame: NothingFrameCodec.Frame,
        expectCommand: UInt16,
        customTimeout: Duration
    ) async throws -> NothingFrameCodec.Frame {
        try NothingSafetyGuard.assertAllowed(frame.command)
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }

        let encoded = NothingFrameCodec.encode(frame)
        onTrace?("tx cmd=0x\(String(format: "%04X", frame.command)) len=\(frame.payload.count)")
        let id = UUID()

        return try await withCheckedThrowingContinuation { continuation in
            waiters[id] = Waiter(expectedCommand: expectCommand, continuation: continuation)
            Task { [weak self] in
                do { try await link.send(encoded) } catch { await self?.finish(id, .failure(error)) }
            }
            Task { [weak self] in
                try? await Task.sleep(for: customTimeout)
                await self?.finish(id, .failure(DriverError.timeout))
            }
        }
    }

    private func finish(_ id: UUID, _ result: Result<NothingFrameCodec.Frame, Error>) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(with: result)
    }

    private func ingest(_ chunk: Data) async {
        for frame in reassembler.feed(chunk) {
            onTrace?("rx cmd=0x\(String(format: "%04X", frame.command)) len=\(frame.payload.count)")
            var matched = false
            for (id, waiter) in waiters where waiter.expectedCommand == frame.command {
                finish(id, .success(frame))
                matched = true
                break
            }
            if !matched { handleUnsolicited(frame) }
        }
    }

    private func handleUnsolicited(_ frame: NothingFrameCodec.Frame) {
        guard let identity else { return }
        var changed = false
        switch frame.command {
        case NothingProtocol.Cmd.getBattery, 0x4007, NothingProtocol.Cmd.notifyBattery:
            if let bat = Self.parseBattery(frame.payload) { cachedBattery = bat; changed = true }
        case NothingProtocol.Cmd.getNoiseControl, 0x401E, NothingProtocol.Cmd.notifyNoise:
            if let mode = Self.parseNoiseMode(frame.payload) { cachedNoiseMode = mode; changed = true }
        case NothingProtocol.Cmd.getLowLatency, 0x4041, NothingProtocol.Cmd.notifyLowLatency:
            if let ll = Self.parseLowLatency(frame.payload) { cachedLowLatency = ll; changed = true }
        default: break
        }
        if changed { onUnsolicited?(buildSnapshot(identity: identity)) }
    }
}
