import Foundation

/// Nothing / CMF NT Link RFCOMM driver built on the documented `NothingFrameCodec`, `NothingFrameReassembler`,
/// and `NothingCommandFactory`.
///
/// Protocol notes (from `docs/PROTOCOL_RESEARCH.md`):
/// - Service UUID: `aeac4a03-dff5-498f-843a-34487cf133eb`
/// - Read-only probe at connect: device info (`0xC006`), battery (`0xC007`), noise control (`0xC01E`), low latency (`0xC041`).
/// - Every write is followed by a read-back query; success is only reported if the headset confirms the new value.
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
    private let onTrace: (@Sendable (String) -> Void)?
    private let onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)?
    private var transport: (any ByteTransport)?
    private var identity: DeviceIdentity?
    private var capabilities: HeadphoneCapabilities?
    private var readerTask: Task<Void, Never>?
    private var session = 0
    private var reassembler = NothingFrameReassembler()
    private var waiters: [UUID: Waiter] = [:]
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var cachedBattery: BatterySnapshot?
    private var cachedNoiseMode: NoiseControlMode?
    private var cachedLowLatency: Bool?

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
            _ = try await exchange(NothingCommandFactory.getDeviceInfo(), expectCommand: 0xC006)
            capabilities = await probeCapabilities()
        } catch {
            await disconnect()
            throw error
        }
    }

    public func disconnect() async {
        session += 1 // any reader still running belongs to the old link and must not touch the next one
        readerTask?.cancel()
        readerTask = nil
        let link = transport
        dropLink()
        await link?.close()
    }

    /// The reader's stream ended: only act if it is still the current link's reader.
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
        var battery = cachedBattery
        var noiseMode = cachedNoiseMode
        var lowLatency = cachedLowLatency

        if capabilities.support(for: .battery) != nil {
            let reply = try await exchange(NothingCommandFactory.getBattery(), expectCommand: 0xC007)
            if let parsed = Self.parseBattery(reply.payload) {
                battery = parsed
                cachedBattery = parsed
            }
        }
        if capabilities.support(for: .noiseControl) != nil {
            let reply = try await exchange(NothingCommandFactory.getNoiseControl(), expectCommand: 0xC01E)
            if let parsed = Self.parseNoiseMode(reply.payload) {
                noiseMode = parsed
                cachedNoiseMode = parsed
            }
        }
        if capabilities.support(for: .lowLatencyMode) != nil {
            let reply = try await exchange(NothingCommandFactory.getLowLatency(), expectCommand: 0xC041)
            if let parsed = Self.parseLowLatency(reply.payload) {
                lowLatency = parsed
                cachedLowLatency = parsed
            }
        }
        return HeadphoneSnapshot(
            identity: identity,
            connected: true,
            battery: battery,
            noiseMode: noiseMode,
            lowLatency: lowLatency
        )
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            guard let wireMode = Self.toNothingMode(mode) else {
                throw DriverError.unsupportedCommand(mode.rawValue)
            }
            try await sendOnly(NothingCommandFactory.setNoiseControl(wireMode))
            let reply = try await exchange(NothingCommandFactory.getNoiseControl(), expectCommand: 0xC01E)
            guard let confirmed = Self.parseNoiseMode(reply.payload) else {
                throw DriverError.malformedResponse("noise control")
            }
            guard confirmed == mode else {
                throw DriverError.deviceRejected("asked for \(mode.rawValue), headset reports \(confirmed.rawValue)")
            }
            cachedNoiseMode = confirmed

        case .setLowLatency(let enabled) where capabilities.support(for: .lowLatencyMode) != nil:
            try await sendOnly(NothingCommandFactory.setLowLatency(enabled: enabled))
            let reply = try await exchange(NothingCommandFactory.getLowLatency(), expectCommand: 0xC041)
            guard let confirmed = Self.parseLowLatency(reply.payload) else {
                throw DriverError.malformedResponse("low latency")
            }
            guard confirmed == enabled else {
                throw DriverError.deviceRejected("low latency did not change")
            }
            cachedLowLatency = confirmed

        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    // MARK: Probing

    private func probeCapabilities() async -> HeadphoneCapabilities {
        let note = "Layout documented for Nothing NT Link models; not yet verified on this exact model."
        var features: [FeatureSupport] = []
        var modes: [NoiseControlMode] = []

        if let reply = try? await exchange(NothingCommandFactory.getBattery(), expectCommand: 0xC007),
           let bat = Self.parseBattery(reply.payload) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
            if bat.hasPerEarbudLevels {
                features.append(FeatureSupport(.perEarbudBattery, confidence: .protocolKnown, notes: note))
            }
            if bat.caseLevel != nil {
                features.append(FeatureSupport(.caseBattery, confidence: .protocolKnown, notes: note))
            }
        }
        if let reply = try? await exchange(NothingCommandFactory.getNoiseControl(), expectCommand: 0xC01E),
           let mode = Self.parseNoiseMode(reply.payload) {
            cachedNoiseMode = mode
            features += [.noiseControl, .transparency].map {
                FeatureSupport($0, confidence: .protocolKnown, notes: note)
            }
            modes = [.off, .noiseCancellation, .transparency, .adaptive]
        }
        if let reply = try? await exchange(NothingCommandFactory.getLowLatency(), expectCommand: 0xC041),
           let ll = Self.parseLowLatency(reply.payload) {
            cachedLowLatency = ll
            features.append(FeatureSupport(.lowLatencyMode, confidence: .protocolKnown, notes: note))
        }
        return HeadphoneCapabilities(features: features, noiseModes: modes)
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

    /// Parses NT Link `0xC007` battery pairs: `[count, id0, val0, id1, val1, ...]` where bit 7 of `val` is charging
    /// and bits 0..6 are 0..100%. IDs: `0x02` left, `0x03` right, `0x04` case, `0x01`/`0x05` single headset.
    public static func parseBattery(_ payload: Data) -> BatterySnapshot? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 3 else { return nil }
        let count = Int(bytes[0])
        guard count > 0, bytes.count >= 1 + count * 2 else { return nil }

        var left: Int?
        var right: Int?
        var caseLevel: Int?
        var device: Int?
        var leftCharging: Bool?
        var rightCharging: Bool?
        var caseCharging: Bool?
        var deviceCharging: Bool?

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
            left: left,
            right: right,
            caseLevel: caseLevel,
            device: device,
            isCharging: deviceCharging,
            isLeftCharging: leftCharging,
            isRightCharging: rightCharging,
            isCaseCharging: caseCharging
        )
        return snap.isEmpty ? nil : snap
    }

    private static func toNothingMode(_ mode: NoiseControlMode) -> NothingListeningMode? {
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

    private func sendOnly(_ frame: NothingFrameCodec.Frame) async throws {
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }
        let encoded = NothingFrameCodec.encode(frame)
        onTrace?("tx cmd=0x\(String(format: "%04X", frame.command)) len=\(frame.payload.count)")
        try await link.send(encoded)
    }

    private func exchange(_ frame: NothingFrameCodec.Frame, expectCommand: UInt16) async throws -> NothingFrameCodec.Frame {
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }

        let encoded = NothingFrameCodec.encode(frame)
        onTrace?("tx cmd=0x\(String(format: "%04X", frame.command)) len=\(frame.payload.count)")
        let id = UUID()
        let timeout = self.timeout

        return try await withCheckedThrowingContinuation { continuation in
            waiters[id] = Waiter(expectedCommand: expectCommand, continuation: continuation)
            Task { [weak self] in
                do { try await link.send(encoded) } catch { await self?.finish(id, .failure(error)) }
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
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
        case 0xC007, 0x4007:
            if let bat = Self.parseBattery(frame.payload) { cachedBattery = bat; changed = true }
        case 0xC01E, 0x401E:
            if let mode = Self.parseNoiseMode(frame.payload) { cachedNoiseMode = mode; changed = true }
        case 0xC041, 0x4041:
            if let ll = Self.parseLowLatency(frame.payload) { cachedLowLatency = ll; changed = true }
        default: break
        }
        if changed {
            onUnsolicited?(HeadphoneSnapshot(
                identity: identity,
                connected: true,
                battery: cachedBattery,
                noiseMode: cachedNoiseMode,
                lowLatency: cachedLowLatency
            ))
        }
    }
}
