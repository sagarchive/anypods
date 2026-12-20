import Foundation

/// realme / HeyTap / Oplus "TL" RFCOMM driver (`docs/re/realme.md`).
///
/// Protocol notes (derived from static analysis of realme Link 5.8.811; NOT hardware-verified):
/// - Handshake (`0x0100..0x0104`), battery (`0x0106`), noise control (`0x010C`/`0x0404`),
///   EQ presets (`0x010F`/`0x0406`), 6-band custom EQ (`0x0122`/`0x0418`), Dynamic Bass (`0x0124`/`0x041B`),
///   touch gestures (`0x0108`/`0x0401`), feature switches (`0x010D`/`0x0403`), and multipoint (`0x0112`/`0x040B`).
/// - Every write passes `RealmeSafetyGuard` and is verified by read-back.
public actor RealmeTLDriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "realme.tl"
    public nonisolated let displayName = "realme (HeyTap TL)"

    public static let driverDescriptor = DriverDescriptor(
        id: "realme.tl",
        displayName: "realme (HeyTap TL)",
        brand: .realme,
        transportRequirements: [.rfcomm(serviceUUIDs: RealmeTLCodec.serviceUUIDs)]
    )

    public nonisolated var descriptor: DriverDescriptor { Self.driverDescriptor }

    public static func registration() -> DriverRegistration {
        DriverRegistration(descriptor: driverDescriptor, confidence: .protocolKnown) { transport, callbacks in
            RealmeTLDriver(onTrace: callbacks.trace, onUnsolicited: callbacks.onUnsolicitedSnapshot) { _ in transport }
        }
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
    private var reassembler = RealmeTLReassembler()
    private let bus = SerialExchange<RealmeTLCodec.Packet>()
    private var nextTransferID: UInt8 = 0

    var cachedBattery: BatterySnapshot?
    var cachedNoiseMode: NoiseControlMode?
    var cachedLowLatency: Bool?
    var cachedHighQualityAudio: Bool?
    var cachedSpatialAudio: SpatialAudioMode?
    var cachedEqPreset: String?
    var cachedCustomEq: RealmeTLProtocol.CustomEQProfile?
    var cachedDynamicBass: RealmeTLProtocol.DynamicBassState?
    var cachedButtonBindings: [ButtonBinding]?
    var cachedMultipoint: MultipointState?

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
        serviceUUIDs.contains { RealmeTLCodec.serviceUUIDs.contains($0.uppercased()) }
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
            _ = try await request(RealmeTLProtocol.Cmd.protocolVersion)
            _ = try? await request(RealmeTLProtocol.Cmd.mtu, [0x00, 0x02])
            _ = try? await request(RealmeTLProtocol.Cmd.vendor, [0x9A, 0x07])
            _ = try? await request(RealmeTLProtocol.Cmd.product)
            _ = try? await request(RealmeTLProtocol.Cmd.capability, Array("001".utf8))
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
        await dropLink()
        await link?.close()
    }

    private func linkDropped(session reader: Int) async {
        guard reader == session else { return }
        await dropLink()
        if let id = identity { onUnsolicited?(HeadphoneSnapshot(identity: id, connected: false)) }
    }

    private func dropLink() async {
        transport = nil
        capabilities = nil
        await bus.failAll(DriverError.notConnected)
    }

    // MARK: HeadphoneDriver

    public func readCapabilities() async throws -> HeadphoneCapabilities {
        guard let capabilities else { throw DriverError.notConnected }
        return capabilities
    }

    public func readSnapshot() async throws -> HeadphoneSnapshot {
        guard let identity, let capabilities else { throw DriverError.notConnected }
        if capabilities.support(for: .battery) != nil,
           let reply = try? await request(RealmeTLProtocol.Cmd.battery),
           let parsed = RealmeTLReassembler.parseBattery(reply.data) {
            cachedBattery = parsed
        }
        if capabilities.support(for: .noiseControl) != nil,
           let reply = try? await request(RealmeTLProtocol.Cmd.getNoise),
           let parsed = RealmeTLReassembler.parseNoiseMode(reply.data) {
            cachedNoiseMode = parsed
        }
        return buildSnapshot(identity)
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        try await performStage3(command, capabilities: capabilities)
    }

    // MARK: Probing

    private func probeCapabilities() async -> HeadphoneCapabilities {
        let note = "Protocol-known from realme Link 5.8.811; not hardware-verified."
        var features: [FeatureSupport] = []
        var modes: [NoiseControlMode] = []
        var eqPresets: [EqualizerPreset] = []
        var eqBandLabels: [String] = []
        var eqRange: IntegerRange?
        var eqConfig: EqualizerConfiguration?
        var buttonCaps: [ButtonCapability] = []
        var supportsMultipointList = false
        var bassRange: IntegerRange?

        if let reply = try? await request(RealmeTLProtocol.Cmd.battery),
           let bat = RealmeTLReassembler.parseBattery(reply.data) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
            if bat.hasPerEarbudLevels { features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: note)) }
            if bat.caseLevel != nil { features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: note)) }
        }
        if let reply = try? await request(RealmeTLProtocol.Cmd.getNoise),
           let mode = RealmeTLReassembler.parseNoiseMode(reply.data) {
            cachedNoiseMode = mode
            features += [.noiseControl, .transparency].map { FeatureSupport($0, confidence: .protocolKnown, notes: note) }
            modes = [.off, .noiseCancellation, .transparency]
        }
        if let reply = try? await request(RealmeTLProtocol.Cmd.getEqPreset),
           let preset = RealmeTLProtocol.parseEqPreset(reply.data) {
            cachedEqPreset = preset
            eqPresets = RealmeTLProtocol.eqPresets.map(\.preset)
            features.append(FeatureSupport(.equalizerPresets, confidence: .protocolKnown, notes: note))
            eqConfig = .presetOnly(presets: eqPresets)
        }
        if let reply = try? await request(RealmeTLProtocol.Cmd.getCustomEq),
           let profiles = RealmeTLProtocol.parseCustomEq(reply.data),
           let active = profiles.first(where: \.isSelected) ?? profiles.first {
            cachedCustomEq = active
            eqBandLabels = active.frequenciesHz.map { $0 >= 1000 ? "\($0 / 1000) kHz" : "\($0) Hz" }
            eqRange = IntegerRange(minimum: active.minDb, maximum: active.maxDb)
            features.append(FeatureSupport(.customEqualizer, confidence: .protocolKnown, notes: note))
            eqConfig = .graphic(bandLabels: eqBandLabels, range: eqRange!, step: 1.0, presets: eqPresets)
        }
        if let reply = try? await request(RealmeTLProtocol.Cmd.getDynamicBass),
           let bass = RealmeTLProtocol.parseDynamicBass(reply.data) {
            cachedDynamicBass = bass
            bassRange = IntegerRange(minimum: bass.minValue, maximum: bass.maxValue)
            features.append(FeatureSupport(.bassBoost, confidence: .protocolKnown, notes: note))
        }
        if let reply = try? await request(RealmeTLProtocol.Cmd.getGestures, RealmeTLProtocol.defaultGestureQueryPayload),
           let entries = RealmeTLProtocol.parseGestures(reply.data) {
            let bindings = entries.compactMap(RealmeTLProtocol.toButtonBinding)
            if !bindings.isEmpty {
                cachedButtonBindings = bindings
                features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
                buttonCaps = buildButtonCapabilities(from: bindings)
            }
        }
        let allSwitches = RealmeTLProtocol.FeatureSwitch.allCases
        if let reply = try? await request(RealmeTLProtocol.Cmd.getSwitches, RealmeTLProtocol.encodeGetSwitches(allSwitches)),
           let sw = RealmeTLProtocol.parseSwitches(reply.data) {
            if let gm = sw[.gameMode] {
                cachedLowLatency = gm
                features.append(FeatureSupport(.lowLatencyMode, confidence: .protocolKnown, notes: note))
            }
            if let hq = sw[.highQualityAudio] {
                cachedHighQualityAudio = hq
                features.append(FeatureSupport(.codecPriority, confidence: .protocolKnown, notes: note))
            }
            if let sp = sw[.spatialAudio3D] {
                cachedSpatialAudio = sp ? .fixed : .off
                features.append(FeatureSupport(.spatialAudio, confidence: .protocolKnown, notes: note))
            }
            if let dual = sw[.dualConnection] {
                var devices: [MultipointDevice] = []
                if let listReply = try? await request(RealmeTLProtocol.Cmd.getMultipointList),
                   let parsed = RealmeTLProtocol.parseMultipointList(listReply.data) {
                    devices = parsed
                    supportsMultipointList = true
                }
                cachedMultipoint = MultipointState(enabled: dual, maxConnected: 2, devices: devices)
                features.append(FeatureSupport(.multipoint, confidence: .protocolKnown, notes: note))
            }
        }

        return HeadphoneCapabilities(
            features: features,
            noiseModes: modes,
            equalizerBandCount: eqBandLabels.isEmpty ? nil : eqBandLabels.count,
            equalizerPresets: eqPresets,
            equalizerBandLabels: eqBandLabels,
            equalizerRange: eqRange,
            equalizerConfiguration: eqConfig,
            buttonCapabilities: buttonCaps,
            supportsMultipointList: supportsMultipointList,
            bassBoostRange: bassRange
        )
    }

    private func buildButtonCapabilities(from bindings: [ButtonBinding]) -> [ButtonCapability] {
        var grouped: [String: (side: ControlSide, input: ControlInput, gestures: [ControlGesture], defaults: [ControlGesture: ButtonAction])] = [:]
        var order: [String] = []
        for b in bindings {
            let key = "\(b.side.rawValue).\(b.input.rawValue)"
            if grouped[key] == nil {
                order.append(key)
                grouped[key] = (b.side, b.input, [], [:])
            }
            if !grouped[key]!.gestures.contains(b.gesture) { grouped[key]!.gestures.append(b.gesture) }
            grouped[key]!.defaults[b.gesture] = b.action
        }
        return order.compactMap { key in
            guard let item = grouped[key] else { return nil }
            var allowed = RealmeTLProtocol.standardAllowedActions
            for a in item.defaults.values where !allowed.contains(a) { allowed.append(a) }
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

    private func buildSnapshot(_ identity: DeviceIdentity) -> HeadphoneSnapshot {
        let eqState: EqualizerState? = if let custom = cachedCustomEq {
            EqualizerState(preset: cachedEqPreset ?? "custom", bands: custom.gainsDb)
        } else if let preset = cachedEqPreset {
            EqualizerState(preset: preset, bands: [])
        } else {
            nil
        }
        return HeadphoneSnapshot(
            identity: identity,
            connected: true,
            battery: cachedBattery,
            noiseMode: cachedNoiseMode,
            lowLatency: cachedLowLatency,
            equalizer: eqState,
            buttonBindings: cachedButtonBindings,
            multipoint: cachedMultipoint,
            codecInfo: cachedHighQualityAudio.map { CodecInfo(codecName: $0 ? "LDAC" : "AAC/SBC", prioritizeQuality: $0) },
            spatialAudio: cachedSpatialAudio,
            bassBoostLevel: cachedDynamicBass?.currentValue
        )
    }

    // MARK: Wire session

    func request(_ command: UInt16, _ data: [UInt8] = []) async throws -> RealmeTLCodec.Packet {
        try RealmeSafetyGuard.assertAllowed(command)
        guard let link = transport else { throw DriverError.notConnected }
        nextTransferID &+= 1
        let tx = nextTransferID
        let encoded = RealmeTLCodec.encode(.init(command: command, transferID: tx, data: data))
        onTrace?("tx cmd=0x\(String(format: "%04X", command)) tx=\(tx) len=\(data.count)")
        return try await bus.exchange(
            timeout: timeout,
            send: { try await link.send(encoded) },
            matching: { $0.isReply(to: command, transferID: tx) }
        )
    }

    private func ingest(_ chunk: Data) async {
        for packet in reassembler.feed(chunk) {
            onTrace?("rx cmd=0x\(String(format: "%04X", packet.command)) tx=\(packet.transferID) len=\(packet.data.count)")
            if !(await bus.deliver(packet)) {
                handleUnsolicited(packet)
            }
        }
    }

    private func handleUnsolicited(_ packet: RealmeTLCodec.Packet) {
        guard let identity else { return }
        var changed = false
        switch packet.command & 0x7F7F {
        case RealmeTLProtocol.Cmd.battery:
            if let bat = RealmeTLReassembler.parseBattery(packet.data) { cachedBattery = bat; changed = true }
        case RealmeTLProtocol.Cmd.getNoise:
            if let mode = RealmeTLReassembler.parseNoiseMode(packet.data) { cachedNoiseMode = mode; changed = true }
        default: break
        }
        if changed { onUnsolicited?(buildSnapshot(identity)) }
    }
}
