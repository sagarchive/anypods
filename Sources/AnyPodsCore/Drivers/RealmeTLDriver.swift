import Foundation

/// realme / HeyTap / Oplus "TL" RFCOMM driver (`docs/re/realme.md`).
///
/// Protocol notes (derived from static analysis of realme Link 5.8.811; NOT hardware-verified):
/// - Handshake (`0x0100..0x0104`), battery (`0x0106`), noise control (`0x010C`/`0x0404`),
///   EQ presets (`0x010F`/`0x0406`), 6-band custom EQ (`0x0122`/`0x0418`), Dynamic Bass (`0x0124`/`0x041B`),
///   touch gestures (`0x0108`/`0x0401`), feature switches (`0x010D`/`0x0403`), and multipoint (`0x0112`/`0x040B`).
/// - Every write passes `RealmeSafetyGuard` and is verified by read-back.
///
/// Connect runs in two tiers, like the Sony driver:
/// - Essential tier (inside `connect`): `0x0100` (required), `0x0104`, battery and noise. The UI can appear after this.
/// - Optional tier (background task started by `connect`): EQ, dynamic bass, gestures, feature switches and the
///   multipoint list. Optional reads use a 500 ms timeout. When the tier finishes it calls `onUnsolicited`.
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

    /// Per-command timeout for optional reads, so a model without a command does not stall the background tier.
    static let optionalReadTimeout: Duration = .milliseconds(500)
    /// Battery and noise from a read within this window are reused as-is.
    static let snapshotReuseWindow: TimeInterval = 3

    private static let protocolNote = "Protocol-known from realme Link 5.8.811; not hardware-verified."

    private let makeTransport: TransportFactory
    private let timeout: Duration
    private let onTrace: (@Sendable (String) -> Void)?
    private let onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)?
    private var transport: (any ByteTransport)?
    private var identity: DeviceIdentity?
    private var capabilities: HeadphoneCapabilities?
    private var readerTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var session = 0
    private var reassembler = RealmeTLReassembler()
    private let bus = SerialExchange<RealmeTLCodec.Packet>()
    private var nextTransferID: UInt8 = 0
    /// When battery and noise were last read in full (connect's essential tier or a `readSnapshot` read).
    var lastFullRead = Date.distantPast

    var cachedBattery: BatterySnapshot?
    /// Where each bud is, from the `0x0204 02` events the earbuds push on connect and on every change (merged per bud).
    var cachedWear: RealmeTLReassembler.WearEvent?
    var cachedNoiseMode: NoiseControlMode?
    var cachedNoiseState: NoiseControlState?
    var cachedWindNoise: Bool?
    var lastAncLevel = 3   // strength to restore when the user switches back to noise cancelling (Max until told otherwise)
    var cachedLowLatency: Bool?
    var cachedHighQualityAudio: Bool?
    var cachedSpatialAudio: SpatialAudioMode?
    var cachedEqPreset: String?
    /// True while the earbuds have no saved custom profile and `cachedCustomEq` is a flat stand-in. The first edit creates it.
    var customEqIsPlaceholder = false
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
            capabilities = await handshakeAndEssentials()
            lastFullRead = Date()
        } catch {
            await disconnect()
            throw error
        }
        discoveryTask = Task { [weak self] in await self?.completeDiscovery(session: mine) }
    }

    /// Awaits the background optional tier started by `connect`. Tests and callers that need the full capability list use this.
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
        cachedWear = nil   // the earbuds push the current state again when the next channel opens
        await bus.failAll(DriverError.notConnected)
    }

    // MARK: HeadphoneDriver

    /// Before the optional tier finishes this holds only the essential capabilities (battery, noise).
    public func readCapabilities() async throws -> HeadphoneCapabilities {
        guard let capabilities else { throw DriverError.notConnected }
        return capabilities
    }

    public func readSnapshot() async throws -> HeadphoneSnapshot {
        // One read at a time: callers that arrive while it is in flight share its answer instead of queueing their own
        // (on a slow link three queued reads each took 1-3 s and made every control feel dead).
        if let inflight = snapshotTask { return try await inflight.value }
        let task = Task { try await self.readSnapshotNow() }
        snapshotTask = task
        defer { snapshotTask = nil }
        return try await task.value
    }

    private var snapshotTask: Task<HeadphoneSnapshot, Error>?

    private func readSnapshotNow() async throws -> HeadphoneSnapshot {
        guard let identity, let capabilities else { throw DriverError.notConnected }
        // Battery and noise were just read by connect or a recent read; the earbuds also push changes.
        if Date().timeIntervalSince(lastFullRead) < Self.snapshotReuseWindow { return buildSnapshot(identity) }
        if capabilities.support(for: .battery) != nil,
           let reply = try? await request(RealmeTLProtocol.Cmd.battery),
           let parsed = RealmeTLReassembler.parseBattery(reply.data) {
            cachedBattery = parsed
        }
        if capabilities.support(for: .noiseControl) != nil,
           let reply = try? await request(RealmeTLProtocol.Cmd.getNoise, RealmeTLProtocol.Cmd.noiseQuery),
           let parsed = RealmeTLReassembler.parseNoiseMode(reply.data) {
            cachedNoiseMode = parsed
            noteNoise(reply.data)
        }
        lastFullRead = Date()
        return buildSnapshot(identity)
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        // A command sent in the first second must not be refused just because the background tier is still reading.
        await discoveryTask?.value
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        try await performStage3(command, capabilities: capabilities)
    }

    // MARK: Probing

    /// Capability announce, battery and noise: sent back to back (measured on a real Buds Air 5 Pro: the first reply takes
    /// ~380 ms while the control service wakes, the next three ~40-100 ms each, one after another). If the earbuds do not
    /// answer the batch, fall back to asking one at a time. Unverified on hardware until a lid-open trace confirms it.
    private func handshakeAndEssentials() async -> HeadphoneCapabilities {
        guard let link = transport else { return await probeEssentials() }
        func item(_ command: UInt16, _ data: [UInt8] = []) -> (send: @Sendable () async throws -> Void, matches: @Sendable (RealmeTLCodec.Packet) -> Bool) {
            nextTransferID &+= 1
            let tx = nextTransferID
            let encoded = RealmeTLCodec.encode(.init(command: command, transferID: tx, data: data))
            onTrace?("tx cmd=0x\(String(format: "%04X", command)) tx=\(tx) len=\(data.count) (batch)")
            return ({ try await link.send(encoded) }, { $0.isReply(to: command, transferID: tx) })
        }
        let replies = await bus.exchangeBatch(timeout: .milliseconds(900), items: [
            item(RealmeTLProtocol.Cmd.capability, Array("001".utf8)),
            item(RealmeTLProtocol.Cmd.battery),
            item(RealmeTLProtocol.Cmd.getNoise, RealmeTLProtocol.Cmd.noiseQuery),
        ])
        guard replies.count == 3, let battery = replies[1], let noise = replies[2],
              RealmeTLReassembler.parseBattery(battery.data) != nil, RealmeTLReassembler.noiseReadAnswered(noise.data) else {
            onTrace?("batch handshake incomplete: asking one at a time")
            _ = try? await request(RealmeTLProtocol.Cmd.capability, Array("001".utf8))
            return await probeEssentials()
        }
        return essentialCapabilities(battery: battery.data, noise: noise.data)
    }

    /// Essential tier: what the UI needs before it can appear. Battery and noise are cached as a side effect.
    private func probeEssentials() async -> HeadphoneCapabilities {
        let battery = try? await request(RealmeTLProtocol.Cmd.battery)
        let noise = try? await request(RealmeTLProtocol.Cmd.getNoise, RealmeTLProtocol.Cmd.noiseQuery)
        return essentialCapabilities(battery: battery?.data, noise: noise?.data)
    }

    /// Battery and noise replies (however they were read) become the first capabilities and fill the caches.
    private func essentialCapabilities(battery: [UInt8]?, noise: [UInt8]?) -> HeadphoneCapabilities {
        var features: [FeatureSupport] = []
        var modes: [NoiseControlMode] = []

        if let data = battery, let bat = RealmeTLReassembler.parseBattery(data) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: Self.protocolNote))
            if bat.hasPerEarbudLevels { features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: Self.protocolNote)) }
            if bat.caseLevel != nil { features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: Self.protocolNote)) }
        }
        // The earbuds answering the read at all means noise control exists. A value we cannot name yet leaves the current
        // mode unknown; it must not hide the card.
        if let data = noise, RealmeTLReassembler.noiseReadAnswered(data) {
            cachedNoiseMode = RealmeTLReassembler.parseNoiseMode(data)
            noteNoise(data)
            features += [.noiseControl, .transparency].map { FeatureSupport($0, confidence: .protocolKnown, notes: Self.protocolNote) }
            modes = [.off, .noiseCancellation, .adaptive, .transparency]
        }
        return HeadphoneCapabilities(
            features: features, noiseModes: modes,
            ancLevelRange: modes.contains(.noiseCancellation) ? RealmeTLReassembler.ancLevelRange : nil
        )
    }

    /// The custom profile to edit. When the earbuds answer with zero saved profiles we offer a flat one so the equalizer can be
    /// used at all; it is created on the first edit (action 0x01, unverified on hardware, read back like every write).
    static func customEqProfile(from data: [UInt8]) -> (profile: RealmeTLProtocol.CustomEQProfile, isPlaceholder: Bool)? {
        if let profiles = RealmeTLProtocol.parseCustomEq(data), let active = profiles.first(where: \.isSelected) ?? profiles.first {
            return (active, false)
        }
        guard data.count >= 2, data[0] == 0, data[1] == 0 else { return nil }
        return (RealmeTLProtocol.CustomEQProfile(
            isSelected: false, minDb: -6, maxDb: 6, eqID: 1, name: "AnyPods",
            frequenciesHz: RealmeTLProtocol.defaultCustomFrequenciesHz, gainsDb: [0, 0, 0, 0, 0, 0]), true)
    }

    /// Remembers the strength and the full noise state from a `0x010C` payload.
    func noteNoise(_ data: [UInt8]) {
        cachedNoiseState = RealmeTLReassembler.parseNoiseState(data)
        if case .anc(let level?, _, _) = cachedNoiseState { lastAncLevel = level }
    }

    /// Noise state with the wind-noise switch folded in (it only applies while noise cancelling).
    var currentNoiseState: NoiseControlState? {
        guard let state = cachedNoiseState else { return nil }
        if case .anc(let level, let adaptive, _) = state { return .anc(level: level, adaptive: adaptive, windReduction: cachedWindNoise) }
        return state
    }

    /// Optional tier, run in the background. Starts from the essential capabilities and returns the full set.
    /// Every read goes through `optionalRequest`, which stops sending once the link belongs to a newer session.
    private func probeOptional(base: HeadphoneCapabilities, session mine: Int) async -> HeadphoneCapabilities {
        let note = Self.protocolNote
        var features = base.features
        let modes = base.noiseModes
        var eqPresets: [EqualizerPreset] = []
        var eqBandLabels: [String] = []
        var eqRange: IntegerRange?
        var eqConfig: EqualizerConfiguration?
        var buttonCaps: [ButtonCapability] = []
        var supportsMultipointList = false
        var bassRange: IntegerRange?

        if let reply = await optionalRequest(RealmeTLProtocol.Cmd.getEqPreset, session: mine),
           let preset = RealmeTLProtocol.parseEqPreset(reply.data) {
            cachedEqPreset = preset
            eqPresets = RealmeTLProtocol.eqPresets.map(\.preset)
            features.append(FeatureSupport(.equalizerPresets, confidence: .protocolKnown, notes: note))
            eqConfig = .presetOnly(presets: eqPresets)
        }
        if let reply = await optionalRequest(RealmeTLProtocol.Cmd.getCustomEq, session: mine),
           let found = Self.customEqProfile(from: reply.data) {
            let active = found.profile
            cachedCustomEq = active
            customEqIsPlaceholder = found.isPlaceholder
            eqBandLabels = active.frequenciesHz.map { $0 >= 1000 ? "\($0 / 1000) kHz" : "\($0) Hz" }
            eqRange = IntegerRange(minimum: active.minDb, maximum: active.maxDb)
            features.append(FeatureSupport(.customEqualizer, confidence: .protocolKnown, notes: note))
            eqConfig = .graphic(bandLabels: eqBandLabels, range: eqRange!, step: 1.0, presets: eqPresets)
        }
        if let reply = await optionalRequest(RealmeTLProtocol.Cmd.getDynamicBass, session: mine),
           let bass = RealmeTLProtocol.parseDynamicBass(reply.data) {
            cachedDynamicBass = bass
            bassRange = IntegerRange(minimum: bass.minValue, maximum: bass.maxValue)
            features.append(FeatureSupport(.bassBoost, confidence: .protocolKnown, notes: note))
        }
        if let reply = await optionalRequest(RealmeTLProtocol.Cmd.getGestures, RealmeTLProtocol.defaultGestureQueryPayload, session: mine),
           let entries = RealmeTLProtocol.parseGestures(reply.data) {
            let bindings = entries.compactMap(RealmeTLProtocol.toButtonBinding)
            if !bindings.isEmpty {
                cachedButtonBindings = bindings
                features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
                buttonCaps = buildButtonCapabilities(from: bindings)
            }
        }
        let allSwitches = RealmeTLProtocol.FeatureSwitch.allCases
        if let reply = await optionalRequest(RealmeTLProtocol.Cmd.getSwitches, RealmeTLProtocol.encodeGetSwitches(allSwitches), session: mine),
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
            if let wind = sw[.windNoiseReduction] {
                cachedWindNoise = wind
            }
            if let dual = sw[.dualConnection] {
                var devices: [MultipointDevice] = []
                if let listReply = await optionalRequest(RealmeTLProtocol.Cmd.getMultipointList, session: mine),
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
            ancLevelRange: base.ancLevelRange,
            supportsWindReduction: cachedWindNoise != nil,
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

    /// Runs the optional tier for one link. Ignored if a newer connect or disconnect has replaced the link.
    private func completeDiscovery(session mine: Int) async {
        guard session == mine, let base = capabilities else { return }
        let full = await probeOptional(base: base, session: mine)
        guard session == mine, transport != nil, let identity else { return }
        capabilities = full
        onUnsolicited?(buildSnapshot(identity))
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
            noiseState: currentNoiseState,
            lowLatency: cachedLowLatency,
            equalizer: eqState,
            buttonBindings: cachedButtonBindings,
            multipoint: cachedMultipoint,
            wearStatus: RealmeTLReassembler.wearStatus(left: cachedWear?.left, right: cachedWear?.right),
            codecInfo: cachedHighQualityAudio.map { CodecInfo(codecName: $0 ? "LDAC" : "AAC/SBC", prioritizeQuality: $0) },
            spatialAudio: cachedSpatialAudio,
            bassBoostLevel: cachedDynamicBass?.currentValue
        )
    }

    // MARK: Wire session

    /// One serialized request/reply. `timeout` defaults to the driver's timeout (3 s in the app).
    func request(_ command: UInt16, _ data: [UInt8] = [], timeout: Duration? = nil) async throws -> RealmeTLCodec.Packet {
        try RealmeSafetyGuard.assertAllowed(command)
        guard let link = transport else { throw DriverError.notConnected }
        nextTransferID &+= 1
        let tx = nextTransferID
        let encoded = RealmeTLCodec.encode(.init(command: command, transferID: tx, data: data))
        onTrace?("tx cmd=0x\(String(format: "%04X", command)) tx=\(tx) len=\(data.count)")
        return try await bus.exchange(
            timeout: timeout ?? self.timeout,
            send: { try await link.send(encoded) },
            matching: { $0.isReply(to: command, transferID: tx) }
        )
    }

    /// Optional read with the short timeout. Returns nil on timeout, error, or if `mine` is no longer the live session.
    private func optionalRequest(_ command: UInt16, _ data: [UInt8] = [], session mine: Int) async -> RealmeTLCodec.Packet? {
        guard session == mine else { return nil }
        return try? await request(command, data, timeout: Self.optionalReadTimeout)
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
            if let mode = RealmeTLReassembler.parseNoiseMode(packet.data) { cachedNoiseMode = mode; noteNoise(packet.data); changed = true }
        case RealmeTLProtocol.Cmd.getEqPreset, 0x0504:   // late preset reply, or the push the buds send after a preset change (`0504 02`)
            let data = packet.command == 0x0504 ? [0x00] + packet.data : packet.data
            if let preset = RealmeTLProtocol.parseEqPreset(data) { cachedEqPreset = preset; changed = true }
        case RealmeTLProtocol.Cmd.getDynamicBass:   // sent after a preset change: a preset resets dynamic bass
            if let bass = RealmeTLProtocol.parseDynamicBass(packet.data) { cachedDynamicBass = bass; changed = true }
        case 0x0204:   // device-initiated event; id 0x01 = battery parts that changed, 0x02 = where each bud is, 0x03 = noise mode now in use
            if let update = RealmeTLReassembler.parseBatteryEvent(packet.data) {
                cachedBattery = update.merged(over: cachedBattery); changed = true
            } else if let wear = RealmeTLReassembler.parseWearEvent(packet.data) {
                cachedWear = wear.merged(over: cachedWear); changed = true
            } else if let reply = RealmeTLReassembler.noiseEventAsReply(packet.data),
                      let mode = RealmeTLReassembler.parseNoiseMode(reply) {
                cachedNoiseMode = mode; noteNoise(reply); changed = true
            }
        default: break
        }
        if changed { onUnsolicited?(buildSnapshot(identity)) }
    }
}
