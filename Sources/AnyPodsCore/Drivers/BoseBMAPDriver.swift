import Foundation

/// Bose BMAP driver (`docs/re/bose.md`, cross-checked with `bosectl`).
///
/// Protocol notes (derived from static analysis of Bose Music 13.4.2; NOT hardware-verified):
/// - Runtime self-discovery via `00 02` (`AllFblocks`) and `00 04` (`GetAllFunctions`).
/// - Prefers `SETGET` (`0x02`) for EQ (`01 07`), AudioModes config (`1F 06`), shortcuts (`01 09`),
///   CNC (`01 05`), ANR (`01 06`), Spatial (`05 0F`), and Captouch (`01 22`), because newer Bose
///   models allow `SETGET` unauthenticated while gating some `SET`/`START` calls behind ECDH auth.
/// - Every write passes `BoseSafetyGuard` and verifies the returned `Status` (`0x03`) / read-back.
public actor BoseBMAPDriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "bose.bmap"
    public nonisolated let displayName = "Bose (BMAP)"

    public static let driverDescriptor = DriverDescriptor(
        id: "bose.bmap",
        displayName: "Bose (BMAP)",
        brand: .bose,
        transportRequirements: [
            .rfcomm(serviceUUIDs: [BoseBMAPCodec.sppServiceUUID]),
            .bleGatt(BoseBMAPCodec.bleEndpoint),
        ]
    )

    public nonisolated var descriptor: DriverDescriptor { Self.driverDescriptor }

    public static func registration() -> DriverRegistration {
        DriverRegistration(descriptor: driverDescriptor, confidence: .protocolKnown) { transport, callbacks in
            BoseBMAPDriver(onTrace: callbacks.trace, onUnsolicited: callbacks.onUnsolicitedSnapshot) { _ in transport }
        }
    }

    private struct Waiter {
        let fblock: UInt8
        let function: UInt8
        let acceptOps: Set<UInt8>
        let continuation: CheckedContinuation<BoseBMAPCodec.Packet, Error>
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
    private var reassembler = BoseBMAPReassembler()
    private var waiters: [UUID: Waiter] = [:]
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    private var supportedFBlocks: Set<UInt8> = []
    private var supportedFunctions: [UInt8: Set<UInt8>] = [:]
    private var cachedBattery: BatterySnapshot?
    private var cachedCharging: Bool?
    private var cachedWear: WearStatus?
    private var cachedCNC: BoseBMAPCodec.CNCState?
    private var cachedAudioModes: [UInt8: BoseBMAPCodec.AudioModeConfig] = [:]
    private var cachedCurrentModeIndex: UInt8?
    private var cachedNoiseMode: NoiseControlMode?
    private var cachedEQBands: [BoseBMAPCodec.RangeBand] = []
    private var cachedActionButton: BoseBMAPCodec.RawActionButton?
    private var cachedCaptouchDisabled: Bool?
    private var cachedMultipoint: MultipointState?
    private var cachedSpatial: SpatialAudioMode?
    private var cachedAutoPause: Bool?
    private var cachedSidetone: Int?
    private var cachedDeviceName: String?
    private var cachedFirmware: String?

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
        if upper.contains(BoseBMAPCodec.bleEndpoint.serviceUUID.uppercased()) { return true }
        return identity.brand == .bose && upper.contains(BoseBMAPCodec.sppServiceUUID)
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
            let fblocksPkt = try await exchange(.init(fblock: 0x00, function: 0x02, op: .get))
            supportedFBlocks = BoseBMAPCodec.parseBitmaskIndices(fblocksPkt.payload)
            for fb in [BoseBMAPCodec.FBlock.settings, BoseBMAPCodec.FBlock.status,
                       BoseBMAPCodec.FBlock.deviceManagement, BoseBMAPCodec.FBlock.audioManagement,
                       BoseBMAPCodec.FBlock.control, BoseBMAPCodec.FBlock.audioModes] where supportedFBlocks.contains(fb) {
                if let funcs = try? await exchange(.init(fblock: 0x00, function: 0x04, op: .get, payload: [fb])) {
                    supportedFunctions[fb] = BoseBMAPCodec.parseBitmaskIndices(funcs.payload)
                }
            }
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
           let pkt = try? await exchange(.init(fblock: 0x02, function: 0x02, op: .get)),
           let bat = BoseBMAPCodec.parseBattery(pkt.payload, charging: cachedCharging) {
            cachedBattery = bat
        }
        return buildSnapshot(identity)
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            if has(0x1F, 0x03), !cachedAudioModes.isEmpty {
                let targetIdx: UInt8? = switch mode {
                case .noiseCancellation:
                    cachedAudioModes.values.min(by: { $0.cncLevel < $1.cncLevel })?.index
                case .transparency:
                    cachedAudioModes.values.max(by: { $0.cncLevel < $1.cncLevel })?.index
                default: nil
                }
                guard let idx = targetIdx else { throw DriverError.unsupportedCommand(mode.rawValue) }
                _ = try await exchange(
                    .init(fblock: 0x1F, function: 0x03, op: .start, payload: [idx, 0x00]),
                    acceptOps: [BoseBMAPCodec.Op.status.rawValue, BoseBMAPCodec.Op.result.rawValue]
                )
                let verify = try await exchange(.init(fblock: 0x1F, function: 0x03, op: .get))
                guard verify.payload.first == idx else {
                    throw DriverError.deviceRejected("AudioMode did not switch to \(idx)")
                }
                cachedCurrentModeIndex = idx
                cachedNoiseMode = mode
            } else if has(0x01, 0x05), let cnc = cachedCNC {
                // CNC wire is inverted: 0 = max ANC, maxSteps = max ambient!
                let (wireLevel, en): (UInt8, UInt8) = switch mode {
                case .noiseCancellation: (0, 1)
                case .transparency: (UInt8(cnc.maxSteps), 1)
                case .off: (UInt8(cnc.wireLevel), 0)
                default: (0, 1)
                }
                let reply = try await exchange(.init(fblock: 0x01, function: 0x05, op: .setGet, payload: [wireLevel, en]))
                guard let confirmed = BoseBMAPCodec.parseCNC(reply.payload), confirmed.mode == mode else {
                    throw DriverError.deviceRejected("CNC mode did not apply")
                }
                cachedCNC = confirmed
                cachedNoiseMode = confirmed.mode
            } else if has(0x01, 0x06), let anrByte = BoseBMAPCodec.wireANR(for: mode) {
                let reply = try await exchange(.init(fblock: 0x01, function: 0x06, op: .setGet, payload: [anrByte]))
                guard let confirmed = BoseBMAPCodec.parseANR(reply.payload), confirmed == mode else {
                    throw DriverError.deviceRejected("ANR mode did not apply")
                }
                cachedNoiseMode = confirmed
            } else {
                throw DriverError.unsupportedCommand(mode.rawValue)
            }

        case .setNoiseState(let state):
            try await perform(.setNoiseMode(state.primaryMode))

        case .setEqualizerBands(let gains) where capabilities.support(for: .customEqualizer) != nil:
            guard gains.count == cachedEQBands.count else {
                throw DriverError.malformedResponse("expected \(cachedEQBands.count) Bose EQ bands")
            }
            var latestBands = cachedEQBands
            for (band, rawGain) in zip(cachedEQBands, gains) {
                let clamped = min(band.maxStep, max(band.minStep, Int(rawGain.rounded())))
                let reply = try await exchange(.init(
                    fblock: 0x01, function: 0x07, op: .setGet,
                    payload: [UInt8(bitPattern: Int8(clamping: clamped)), band.bandID]
                ))
                guard let parsed = BoseBMAPCodec.parseEQBands(reply.payload),
                      let match = parsed.first(where: { $0.bandID == band.bandID }),
                      match.currentStep == clamped else {
                    throw DriverError.deviceRejected("Bose EQ band \(band.bandID) did not apply")
                }
                latestBands = parsed
            }
            cachedEQBands = latestBands

        case .setButtonBinding(let binding) where capabilities.support(for: .gestureConfiguration) != nil:
            guard let btn = cachedActionButton,
                  let modeByte = BoseBMAPCodec.wireActionButtonMode(binding.action, allowed: btn.allowedModes),
                  btn.allowedModes.contains(modeByte) else {
                throw DriverError.unsupportedCommand("button action \(binding.action.id)")
            }
            let reply = try await exchange(.init(
                fblock: 0x01, function: 0x09, op: .setGet,
                payload: [btn.buttonID, btn.eventType, modeByte]
            ))
            guard let confirmed = BoseBMAPCodec.parseActionButton(reply.payload),
                  confirmed.currentMode == modeByte else {
                throw DriverError.deviceRejected("Bose action button rejected mode 0x\(String(format: "%02X", modeByte))")
            }
            cachedActionButton = confirmed

        case .setTouchLock(let locked) where capabilities.support(for: .touchLock) != nil:
            let val: UInt8 = locked ? 0x01 : 0x00
            let reply = try await exchange(.init(fblock: 0x01, function: 0x22, op: .setGet, payload: [val]))
            guard reply.payload.first == val else { throw DriverError.deviceRejected("captouch lock did not apply") }
            cachedCaptouchDisabled = locked

        case .setSpatialAudio(let mode) where capabilities.support(for: .spatialAudio) != nil:
            let raw = BoseBMAPCodec.wireSpatial(mode)
            let reply = try await exchange(.init(fblock: 0x05, function: 0x0F, op: .setGet, payload: [raw]))
            guard let confirmed = BoseBMAPCodec.parseSpatial(reply.payload), confirmed == mode else {
                throw DriverError.deviceRejected("spatial audio did not apply")
            }
            cachedSpatial = confirmed

        case .setAutoPause(let enabled) where capabilities.support(for: .autoPause) != nil:
            let val: UInt8 = enabled ? 0x01 : 0x00
            let reply = try await exchange(.init(fblock: 0x01, function: 0x18, op: .setGet, payload: [val]))
            guard reply.payload.first == val else { throw DriverError.deviceRejected("auto-pause did not apply") }
            cachedAutoPause = enabled

        case .setSidetoneLevel(let level) where capabilities.support(for: .sidetone) != nil:
            let clamped = UInt8(min(3, max(0, level)))
            let reply = try await exchange(.init(fblock: 0x01, function: 0x0B, op: .setGet, payload: [0x01, clamped]))
            guard reply.payload.count >= 2, reply.payload[1] == clamped else {
                throw DriverError.deviceRejected("sidetone did not apply")
            }
            cachedSidetone = Int(clamped)

        case .setMultipointEnabled(let enabled) where capabilities.support(for: .multipoint) != nil:
            let val: UInt8 = enabled ? 0x01 : 0x00
            let reply = try await exchange(.init(fblock: 0x01, function: 0x0A, op: .setGet, payload: [val]))
            guard let flags = reply.payload.first, (flags & 0x01) == val else {
                throw DriverError.deviceRejected("multipoint toggle did not apply")
            }
            cachedMultipoint = MultipointState(enabled: enabled, maxConnected: 2, devices: cachedMultipoint?.devices ?? [])

        case .multipointAction(let action, let deviceID) where capabilities.supportsMultipointList:
            guard let macBytes = NothingProtocol.parseMAC(deviceID) else {
                throw DriverError.malformedResponse("invalid MAC \(deviceID)")
            }
            let fn: UInt8 = switch action {
            case .connect, .switchSource: 0x01
            case .disconnect: 0x02
            case .forget: 0x03
            }
            _ = try await exchange(
                .init(fblock: 0x04, function: fn, op: .start, payload: macBytes),
                acceptOps: [BoseBMAPCodec.Op.result.rawValue, BoseBMAPCodec.Op.status.rawValue]
            )
            let listReply = try await exchange(.init(fblock: 0x04, function: 0x04, op: .get))
            guard let devices = BoseBMAPCodec.parseDeviceList(listReply.payload) else {
                throw DriverError.malformedResponse("device list")
            }
            cachedMultipoint = MultipointState(enabled: cachedMultipoint?.enabled ?? true, maxConnected: 2, devices: devices)

        case .findEarbuds:
            _ = try await exchange(
                .init(fblock: 0x07, function: 0x02, op: .start, payload: [0x01]),
                acceptOps: [BoseBMAPCodec.Op.result.rawValue, BoseBMAPCodec.Op.status.rawValue]
            )

        case .setDeviceName(let name) where capabilities.support(for: .deviceName) != nil:
            let bytes = Array(name.utf8.prefix(31))
            let reply = try await exchange(.init(fblock: 0x01, function: 0x02, op: .setGet, payload: bytes))
            guard String(bytes: reply.payload, encoding: .utf8) == String(bytes: bytes, encoding: .utf8) else {
                throw DriverError.deviceRejected("device rename did not apply")
            }
            cachedDeviceName = name

        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    // MARK: Probing

    private func has(_ fblock: UInt8, _ function: UInt8) -> Bool {
        supportedFunctions[fblock]?.contains(function) ?? false
    }

    private func probeCapabilities() async -> HeadphoneCapabilities {
        let note = "Protocol-known from Bose Music 13.4.2 BMAP; not hardware-verified."
        var features: [FeatureSupport] = []
        var noiseModes: [NoiseControlMode] = []
        var eqBandLabels: [String] = []
        var eqRange: IntegerRange?
        var eqConfig: EqualizerConfiguration?
        var buttonCaps: [ButtonCapability] = []
        var supportsMultipointList = false
        var sidetoneLevels: [String] = []

        if let fw = try? await exchange(.init(fblock: 0x00, function: 0x05, op: .get)),
           let s = String(bytes: fw.payload, encoding: .utf8), !s.isEmpty {
            cachedFirmware = s
            features.append(FeatureSupport(.firmwareInformation, confidence: .protocolKnown, notes: note))
        }
        if has(0x02, 0x05), let chg = try? await exchange(.init(fblock: 0x02, function: 0x05, op: .get)) {
            cachedCharging = (chg.payload.first ?? 0) != 0
        }
        if has(0x02, 0x02), let pkt = try? await exchange(.init(fblock: 0x02, function: 0x02, op: .get)),
           let bat = BoseBMAPCodec.parseBattery(pkt.payload, charging: cachedCharging) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
            if bat.hasPerEarbudLevels { features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: note)) }
            if bat.caseLevel != nil { features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: note)) }
        }
        if has(0x02, 0x09), let pkt = try? await exchange(.init(fblock: 0x02, function: 0x09, op: .get)),
           let wear = BoseBMAPCodec.parseInEar(pkt.payload) {
            cachedWear = wear
            features.append(FeatureSupport(.wearDetection, confidence: .protocolKnown, notes: note))
        }
        if has(0x1F, 0x02), let cap = try? await exchange(.init(fblock: 0x1F, function: 0x02, op: .get)),
           cap.payload.count >= 2 {
            let totalModes = Int(cap.payload[0]) + Int(cap.payload[1])
            for idx in 0..<min(totalModes, 8) {
                if let mPkt = try? await exchange(.init(fblock: 0x1F, function: 0x06, op: .get, payload: [UInt8(idx)])),
                   let cfg = BoseBMAPCodec.parseAudioModeConfig(mPkt.payload) {
                    cachedAudioModes[cfg.index] = cfg
                }
            }
            if let cur = try? await exchange(.init(fblock: 0x1F, function: 0x03, op: .get)),
               let idx = cur.payload.first {
                cachedCurrentModeIndex = idx
                if let cfg = cachedAudioModes[idx] {
                    cachedNoiseMode = cfg.cncLevel >= 5 ? .transparency : .noiseCancellation
                }
            }
            if !cachedAudioModes.isEmpty {
                features += [.noiseControl, .transparency].map { FeatureSupport($0, confidence: .protocolKnown, notes: note) }
                noiseModes = [.noiseCancellation, .transparency]
            }
        } else if has(0x01, 0x05), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x05, op: .get)),
                  let cnc = BoseBMAPCodec.parseCNC(pkt.payload) {
            cachedCNC = cnc
            cachedNoiseMode = cnc.mode
            features += [.noiseControl, .transparency].map { FeatureSupport($0, confidence: .protocolKnown, notes: note) }
            noiseModes = [.off, .noiseCancellation, .transparency]
        } else if has(0x01, 0x06), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x06, op: .get)),
                  let anr = BoseBMAPCodec.parseANR(pkt.payload) {
            cachedNoiseMode = anr
            features.append(FeatureSupport(.noiseControl, confidence: .protocolKnown, notes: note))
            noiseModes = [.off, .noiseCancellation, .windReduction]
        }

        if has(0x01, 0x07), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x07, op: .get)),
           let bands = BoseBMAPCodec.parseEQBands(pkt.payload), !bands.isEmpty {
            cachedEQBands = bands
            eqBandLabels = bands.map(\.label)
            let range = IntegerRange(minimum: bands[0].minStep, maximum: bands[0].maxStep)
            eqRange = range
            eqConfig = .graphic(bandLabels: eqBandLabels, range: range, step: 1.0, presets: [])
            features.append(FeatureSupport(.customEqualizer, confidence: .protocolKnown, notes: note))
        }
        if has(0x01, 0x09), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x09, op: .get)),
           let btn = BoseBMAPCodec.parseActionButton(pkt.payload) {
            cachedActionButton = btn
            let allowed = btn.allowedModes.map(BoseBMAPCodec.mapActionButtonMode)
            let current = BoseBMAPCodec.mapActionButtonMode(btn.currentMode)
            buttonCaps.append(ButtonCapability(
                side: btn.side,
                input: btn.input,
                gestures: [btn.gesture],
                allowedActions: allowed.contains(current) ? allowed : [current] + allowed,
                defaultActions: [btn.gesture: current],
                isFromDevice: true
            ))
            features.append(FeatureSupport(.gestureConfiguration, confidence: .protocolKnown, notes: note))
        }
        if has(0x01, 0x22), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x22, op: .get)),
           let raw = pkt.payload.first {
            cachedCaptouchDisabled = (raw != 0)
            features.append(FeatureSupport(.touchLock, confidence: .protocolKnown, notes: note))
        }
        if has(0x01, 0x18), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x18, op: .get)),
           let raw = pkt.payload.first {
            cachedAutoPause = (raw != 0)
            features.append(FeatureSupport(.autoPause, confidence: .protocolKnown, notes: note))
        }
        if has(0x01, 0x0B), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x0B, op: .get)),
           pkt.payload.count >= 2 {
            cachedSidetone = Int(pkt.payload[1])
            sidetoneLevels = ["Off", "High", "Medium", "Low"]
            features.append(FeatureSupport(.sidetone, confidence: .protocolKnown, notes: note))
        }
        if has(0x05, 0x0F), let pkt = try? await exchange(.init(fblock: 0x05, function: 0x0F, op: .get)),
           let spatial = BoseBMAPCodec.parseSpatial(pkt.payload) {
            cachedSpatial = spatial
            features.append(FeatureSupport(.spatialAudio, confidence: .protocolKnown, notes: note))
        }
        if has(0x01, 0x0A), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x0A, op: .get)),
           let flags = pkt.payload.first {
            var devices: [MultipointDevice] = []
            if has(0x04, 0x04), let listPkt = try? await exchange(.init(fblock: 0x04, function: 0x04, op: .get)),
               let parsed = BoseBMAPCodec.parseDeviceList(listPkt.payload) {
                devices = parsed
                supportsMultipointList = true
            }
            cachedMultipoint = MultipointState(enabled: (flags & 0x01) != 0, maxConnected: 2, devices: devices)
            features.append(FeatureSupport(.multipoint, confidence: .protocolKnown, notes: note))
        }
        if has(0x01, 0x02), let pkt = try? await exchange(.init(fblock: 0x01, function: 0x02, op: .get)),
           let name = String(bytes: pkt.payload, encoding: .utf8), !name.isEmpty {
            cachedDeviceName = name
            features.append(FeatureSupport(.deviceName, confidence: .protocolKnown, notes: note))
        }
        if has(0x07, 0x02) {
            features.append(FeatureSupport(.findEarbuds, confidence: .protocolKnown, notes: note))
        }

        return HeadphoneCapabilities(
            features: features,
            noiseModes: noiseModes,
            equalizerBandCount: eqBandLabels.isEmpty ? nil : eqBandLabels.count,
            equalizerBandLabels: eqBandLabels,
            equalizerRange: eqRange,
            equalizerConfiguration: eqConfig,
            buttonCapabilities: buttonCaps,
            supportsMultipointList: supportsMultipointList,
            sidetoneLevels: sidetoneLevels
        )
    }

    private func buildSnapshot(_ identity: DeviceIdentity) -> HeadphoneSnapshot {
        let eq: EqualizerState? = cachedEQBands.isEmpty ? nil : EqualizerState(
            preset: "custom",
            bands: cachedEQBands.map(\.currentStep)
        )
        let bindings: [ButtonBinding]? = cachedActionButton.map { btn in
            [ButtonBinding(
                side: btn.side,
                input: btn.input,
                gesture: btn.gesture,
                action: BoseBMAPCodec.mapActionButtonMode(btn.currentMode)
            )]
        }
        return HeadphoneSnapshot(
            identity: identity,
            connected: true,
            battery: cachedBattery,
            noiseMode: cachedNoiseMode,
            equalizer: eq,
            buttonBindings: bindings,
            multipoint: cachedMultipoint,
            wearStatus: cachedWear,
            autoPause: cachedAutoPause,
            touchLocked: cachedCaptouchDisabled,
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

    private func exchange(
        _ packet: BoseBMAPCodec.Packet,
        acceptOps: Set<UInt8> = [BoseBMAPCodec.Op.status.rawValue]
    ) async throws -> BoseBMAPCodec.Packet {
        try BoseSafetyGuard.assertAllowed(fblock: packet.fblock, function: packet.function)
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }
        let encoded = BoseBMAPCodec.encode(packet)
        onTrace?("tx bmap=[\(String(format: "%02X.%02X", packet.fblock, packet.function))] op=\(packet.op) len=\(packet.payload.count)")
        let id = UUID()
        let timeout = self.timeout
        let allAccepted = acceptOps.union([BoseBMAPCodec.Op.error.rawValue])
        let reply = try await withCheckedThrowingContinuation { continuation in
            waiters[id] = Waiter(fblock: packet.fblock, function: packet.function, acceptOps: allAccepted, continuation: continuation)
            Task { [weak self] in
                do { try await link.send(encoded) } catch { await self?.finish(id, .failure(error)) }
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finish(id, .failure(DriverError.timeout))
            }
        }
        if reply.op == BoseBMAPCodec.Op.error.rawValue {
            throw DriverError.deviceRejected(BoseBMAPCodec.describeError(reply.payload))
        }
        return reply
    }

    private func finish(_ id: UUID, _ result: Result<BoseBMAPCodec.Packet, Error>) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(with: result)
    }

    private func ingest(_ chunk: Data) {
        for pkt in reassembler.feed(chunk) {
            onTrace?("rx bmap=[\(String(format: "%02X.%02X", pkt.fblock, pkt.function))] op=\(pkt.op) len=\(pkt.payload.count)")
            if let (id, _) = waiters.first(where: {
                $0.value.fblock == pkt.fblock && $0.value.function == pkt.function && $0.value.acceptOps.contains(pkt.op)
            }) {
                finish(id, .success(pkt))
            } else if pkt.op == BoseBMAPCodec.Op.status.rawValue {
                handleUnsolicited(pkt)
            }
        }
    }

    private func handleUnsolicited(_ pkt: BoseBMAPCodec.Packet) {
        guard let identity else { return }
        var changed = false
        switch (pkt.fblock, pkt.function) {
        case (0x02, 0x02):
            if let bat = BoseBMAPCodec.parseBattery(pkt.payload, charging: cachedCharging) { cachedBattery = bat; changed = true }
        case (0x02, 0x09):
            if let wear = BoseBMAPCodec.parseInEar(pkt.payload) { cachedWear = wear; changed = true }
        case (0x01, 0x05):
            if let cnc = BoseBMAPCodec.parseCNC(pkt.payload) { cachedCNC = cnc; cachedNoiseMode = cnc.mode; changed = true }
        case (0x05, 0x0F):
            if let sp = BoseBMAPCodec.parseSpatial(pkt.payload) { cachedSpatial = sp; changed = true }
        default: break
        }
        if changed { onUnsolicited?(buildSnapshot(identity)) }
    }
}
