import Foundation

/// Samsung Galaxy Buds2 and newer over Classic RFCOMM, per Mirinae docs/protocol.md, CC-BY-4.0.
///
/// Implemented from protocol analysis, untested on hardware: battery, wear, noise mode and EQ presets.
///
/// The earbuds push their state after the channel opens and on changes; there is no request that makes them resend it,
/// so capabilities and snapshots are built from what has arrived so far. A late push adds to both and calls
/// `onUnsolicited`. Connect sends `MANAGER_INFO` and `DEBUG_SKU` only, never a setting. A setting counts as applied
/// only when the earbuds report the new value.
public actor SamsungBudsDriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "samsung.buds"
    public nonisolated let displayName = "Samsung Galaxy Buds"

    public static let driverDescriptor = DriverDescriptor(
        id: "samsung.buds",
        displayName: "Samsung Galaxy Buds",
        brand: .samsung,
        transportRequirements: [.rfcomm(serviceUUIDs: [SamsungBudsCodec.serviceUUID])]
    )

    public nonisolated var descriptor: DriverDescriptor { Self.driverDescriptor }

    public static func registration() -> DriverRegistration {
        DriverRegistration(descriptor: driverDescriptor, confidence: .protocolKnown) { transport, callbacks in
            SamsungBudsDriver(onTrace: callbacks.trace, onUnsolicited: callbacks.onUnsolicitedSnapshot) { _ in transport }
        }
    }

    private static let protocolNote = "Implemented from protocol analysis, untested on hardware."

    private let makeTransport: TransportFactory
    private let timeout: Duration
    private let onTrace: (@Sendable (String) -> Void)?
    private let onUnsolicited: (@Sendable (HeadphoneSnapshot) -> Void)?
    private var transport: (any ByteTransport)?
    private var identity: DeviceIdentity?
    private var readerTask: Task<Void, Never>?
    private var session = 0
    private var isReady = false
    private var reassembler = SamsungBudsReassembler()
    private let bus = SerialExchange<SamsungBudsCodec.Frame>()

    private var hasExtendedStatus = false
    private var cachedBattery: BatterySnapshot?
    private var cachedLeftPlacement: UInt8?
    private var cachedRightPlacement: UInt8?
    private var cachedNoise: UInt8?
    private var cachedEqualizer: UInt8?
    private var cachedModel: String?

    /// `timeout` bounds each wait for the earbuds, including the confirmation of a write.
    public init(
        timeout: Duration = .seconds(2),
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
        serviceUUIDs.contains { $0.uppercased() == SamsungBudsCodec.serviceUUID }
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
            try await link.send(try SamsungBudsCodec.encode(SamsungBudsCodec.MessageID.managerInfo,
                                                           SamsungBudsCodec.managerInfoPayload))
            // A slow model reply or status push does not fail the connection: both are applied whenever they arrive.
            _ = try? await request(SamsungBudsCodec.MessageID.debugSKU) { $0.id == SamsungBudsCodec.MessageID.debugSKU }
            if !hasExtendedStatus {
                _ = try? await bus.waitForNext(timeout: timeout) { $0.id == SamsungBudsCodec.MessageID.extendedStatusUpdated }
            }
            guard session == mine, transport != nil else { throw DriverError.notConnected }
        } catch {
            await disconnect()
            throw error
        }
        isReady = true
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
        if let identity { onUnsolicited?(HeadphoneSnapshot(identity: identity, connected: false)) }
    }

    private func dropLink() async {
        transport = nil
        isReady = false
        hasExtendedStatus = false
        cachedBattery = nil
        cachedLeftPlacement = nil
        cachedRightPlacement = nil
        cachedNoise = nil
        cachedEqualizer = nil
        cachedModel = nil
        await bus.failAll(DriverError.notConnected)
    }

    // MARK: HeadphoneDriver

    public func readCapabilities() async throws -> HeadphoneCapabilities {
        guard transport != nil else { throw DriverError.notConnected }
        return currentCapabilities
    }

    /// Sends nothing: the earbuds push every change.
    public func readSnapshot() async throws -> HeadphoneSnapshot {
        guard transport != nil, let identity else { throw DriverError.notConnected }
        return buildSnapshot(identity)
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil else { throw DriverError.notConnected }
        let capabilities = currentCapabilities
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            guard let value = SamsungBudsCodec.noiseValue(for: mode) else {
                throw DriverError.unsupportedCommand(mode.rawValue)
            }
            try await write(SamsungBudsCodec.MessageID.noiseControls, value: value, setting: "noise mode")

        case .setNoiseState(let state):
            switch state {
            case .off:
                try await perform(.setNoiseMode(.off))
            case .transparency(.none, let voiceFocus) where voiceFocus != true:
                try await perform(.setNoiseMode(.transparency))
            case .anc(.none, let adaptive, let wind) where adaptive != true && wind != true:
                try await perform(.setNoiseMode(.noiseCancellation))
            default:
                throw DriverError.unsupportedCommand(String(describing: command))
            }

        case .setEqualizerPreset(let presetID) where capabilities.support(for: .equalizerPresets) != nil:
            guard let value = SamsungBudsCodec.equalizerValue(for: presetID) else {
                throw DriverError.unsupportedCommand("EQ preset \(presetID)")
            }
            try await write(SamsungBudsCodec.MessageID.equalizer, value: value, setting: "EQ preset")

        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    // MARK: State

    private var currentWear: WearStatus? {
        SamsungBudsCodec.wearStatus(left: cachedLeftPlacement, right: cachedRightPlacement)
    }

    private var currentCapabilities: HeadphoneCapabilities {
        func support(_ feature: HeadphoneFeature) -> FeatureSupport {
            FeatureSupport(feature, confidence: .protocolKnown, notes: Self.protocolNote)
        }
        var features: [FeatureSupport] = []
        var modes: [NoiseControlMode] = []
        var presets: [EqualizerPreset] = []
        if let battery = cachedBattery {
            features.append(support(.battery))
            if battery.hasPerEarbudLevels { features.append(support(.perEarbudBattery)) }
            if battery.caseLevel != nil { features.append(support(.caseBattery)) }
        }
        if currentWear != nil { features.append(support(.wearDetection)) }
        if cachedNoise != nil {
            features += [support(.noiseControl), support(.transparency)]
            modes = [.off, .noiseCancellation, .transparency]
        }
        if cachedEqualizer != nil {
            features.append(support(.equalizerPresets))
            presets = SamsungBudsCodec.equalizerPresets
        }
        return HeadphoneCapabilities(
            features: features,
            noiseModes: modes,
            equalizerPresets: presets,
            equalizerConfiguration: presets.isEmpty ? nil : .presetOnly(presets: presets)
        )
    }

    private func buildSnapshot(_ identity: DeviceIdentity) -> HeadphoneSnapshot {
        let described = DeviceIdentity(
            displayName: identity.displayName,
            manufacturer: identity.manufacturer,
            model: cachedModel ?? identity.model,
            bluetoothAddress: identity.bluetoothAddress,
            firmwareVersion: identity.firmwareVersion,
            brand: identity.brand,
            formFactor: identity.formFactor
        )
        return HeadphoneSnapshot(
            identity: described,
            connected: true,
            battery: cachedBattery,
            noiseMode: cachedNoise.flatMap(SamsungBudsCodec.noiseMode(for:)),
            equalizer: cachedEqualizer.map {
                EqualizerState(preset: SamsungBudsCodec.equalizerPresetID(for: $0), bands: [])
            },
            wearStatus: currentWear
        )
    }

    // MARK: Wire session

    private func request(
        _ message: UInt8,
        _ payload: [UInt8] = [],
        matching matches: @escaping @Sendable (SamsungBudsCodec.Frame) -> Bool
    ) async throws -> SamsungBudsCodec.Frame {
        let encoded = try SamsungBudsCodec.encode(message, payload)
        guard let link = transport else { throw DriverError.notConnected }
        onTrace?("tx id=0x\(String(format: "%02X", message)) len=\(payload.count)")
        return try await bus.exchange(timeout: timeout, send: { try await link.send(encoded) }, matching: matches)
    }

    /// Writes one setting and waits for the earbuds to report it.
    private func write(_ message: UInt8, value: UInt8, setting: String) async throws {
        do {
            _ = try await request(message, [value]) { SamsungBudsCodec.confirms($0, message: message, value: value) }
        } catch DriverError.timeout {
            throw DriverError.deviceRejected("the earbuds did not confirm the \(setting)")
        }
    }

    private func ingest(_ chunk: Data) async {
        for frame in reassembler.feed(chunk) where !frame.isFragment {
            onTrace?("rx id=0x\(String(format: "%02X", frame.id)) len=\(frame.payload.count)")
            // Cache first, so a waiter woken by this frame already sees it.
            let changed = apply(frame)
            let consumed = await bus.deliver(frame)
            if !consumed, changed, isReady, let identity { onUnsolicited?(buildSnapshot(identity)) }
        }
    }

    /// Folds a frame into the cached state. True when it carried something a snapshot shows.
    private func apply(_ frame: SamsungBudsCodec.Frame) -> Bool {
        switch frame.id {
        case SamsungBudsCodec.MessageID.statusUpdated:
            guard let status = SamsungBudsCodec.parseStatus(frame.payload) else { return false }
            apply(status)
        case SamsungBudsCodec.MessageID.extendedStatusUpdated:
            guard let status = SamsungBudsCodec.parseExtendedStatus(frame.payload) else { return false }
            hasExtendedStatus = true
            apply(status)
        case SamsungBudsCodec.MessageID.noiseControlsUpdate:
            guard let value = frame.payload.first, SamsungBudsCodec.noiseMode(for: value) != nil else { return false }
            cachedNoise = value
        case SamsungBudsCodec.MessageID.acknowledgement:
            guard frame.payload.count >= 2 else { return false }
            let value = frame.payload[1]
            switch frame.payload[0] {
            case SamsungBudsCodec.MessageID.noiseControls where SamsungBudsCodec.noiseMode(for: value) != nil:
                cachedNoise = value
            case SamsungBudsCodec.MessageID.equalizer:
                cachedEqualizer = value
            default:
                return false
            }
        case SamsungBudsCodec.MessageID.debugSKU:
            cachedModel = SamsungBudsCodec.parseModel(frame.payload) ?? cachedModel
            return false
        default:
            return false
        }
        return true
    }

    private func apply(_ status: SamsungBudsCodec.Status) {
        if let battery = status.battery { cachedBattery = battery.merged(over: cachedBattery) }
        cachedLeftPlacement = status.leftPlacement
        cachedRightPlacement = status.rightPlacement
        if let noise = status.noise, SamsungBudsCodec.noiseMode(for: noise) != nil { cachedNoise = noise }
        if let equalizer = status.equalizer { cachedEqualizer = equalizer }
    }
}
