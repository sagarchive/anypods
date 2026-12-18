import Foundation

/// Sony MDR v2 driver (WH-ULT900N / ULT WEAR, WH-1000XM5 era and newer).
/// Session rules, from the community clients: sequence numbers start at 0 and each device ACK carries the one to use
/// next; every data frame the device sends must be ACKed with `1 - seq` or it retransmits forever.
/// Nothing is written at connect time: init and read-only inquiries only. Writes happen on explicit `perform`.
public actor SonyMDRDriver: HeadphoneDriver {
    public typealias TransportFactory = @Sendable (DeviceIdentity) async throws -> any ByteTransport

    public nonisolated let id = "sony.mdr.v2"
    public nonisolated let displayName = "Sony (MDR v2)"

    private enum Expectation { case ack, reply(UInt8, sub: UInt8?) }
    private struct Waiter {
        let expectation: Expectation
        let continuation: CheckedContinuation<[UInt8], Error>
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
    private var reassembler = SonyFrameReassembler()
    private var nextSequence: UInt8 = 0
    private var waiters: [UUID: Waiter] = [:]
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var lastAmbientLevel = 10
    private var lastVoiceFocus = false
    private var cachedBattery: BatterySnapshot?
    private var cachedNoise: SonyV2.NoiseState?
    private var cachedEq: EqualizerState?
    private var cachedUlt: SonyV2.UltState?
    private var cachedUltButton: [SoundEffectSlot]?
    /// ULT headsets keep EQ and ULT mode in one message (type 3); then every EQ read and write goes through it.
    private var eqViaUlt = false
    /// Preset id -> the byte the headset itself listed for it (covers presets this app has no name for).
    private var eqPresetBytes: [String: UInt8] = [:]
    /// Features a model may not have are probed with a short timeout: a real reply takes tens of milliseconds, and a
    /// model that ignores the question must not hold up the connection (two silent probes used to cost 6 s).
    private static let optionalProbe: Duration = .milliseconds(400)
    private var ultAssignType: UInt8 = SonyV2.ultAssignTypes[0]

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

    // MARK: Lifecycle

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
            _ = try await exchange(SonyV2.initRequest, expect: .reply(SonyV2.initReply, sub: nil))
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
        var noise = cachedNoise

        if capabilities.support(for: .battery) != nil {
            let reply = try await exchange(SonyV2.batteryGet, expect: .reply(SonyV2.batteryReply, sub: 0x00))
            if let parsed = SonyV2.parseBattery(reply) {
                battery = parsed
                cachedBattery = parsed
            }
        }
        if capabilities.support(for: .noiseControl) != nil {
            let reply = try await exchange(SonyV2.noiseGet, expect: .reply(SonyV2.noiseReply, sub: SonyV2.noiseType))
            if let parsed = SonyV2.parseNoise(reply) {
                noise = parsed
                cachedNoise = parsed
                if parsed.mode == .transparency {
                    lastAmbientLevel = parsed.level
                    lastVoiceFocus = parsed.voiceFocus
                }
            }
        }
        var equalizer = cachedEq
        if capabilities.support(for: .equalizerPresets) != nil { equalizer = try await readEq() }
        if capabilities.support(for: .ultMode) != nil, !eqViaUlt { _ = try? await readUlt() }
        if capabilities.support(for: .buttonSoundEffects) != nil { _ = try? await readUltButton() }
        return HeadphoneSnapshot(
            identity: identity,
            connected: true,
            battery: battery,
            noiseMode: noise?.mode,
            ambientLevel: noise.map { $0.mode == .transparency ? $0.level : 0 },
            voiceFocus: noise?.voiceFocus,
            equalizer: equalizer,
            ultMode: cachedUlt?.mode,
            ultButton: cachedUltButton
        )
    }

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        func requireNoise() throws {
            guard capabilities.support(for: .noiseControl) != nil else { throw DriverError.unsupportedCommand("noise control") }
        }
        func requireEq() throws {
            guard capabilities.support(for: .equalizerPresets) != nil else { throw DriverError.unsupportedCommand("equalizer") }
        }
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            try requireNoise()
            try await applyNoise(mode, level: lastAmbientLevel, voiceFocus: mode == .transparency ? lastVoiceFocus : false)
        case .setAmbientLevel(let level):
            try requireNoise()
            try await applyNoise(.transparency, level: level, voiceFocus: lastVoiceFocus)
        case .setVoiceFocus(let enabled):
            try requireNoise()
            try await applyNoise(.transparency, level: lastAmbientLevel, voiceFocus: enabled)
        case .setEqualizerPreset(let id):
            try requireEq()
            guard let byte = eqPresetBytes[id] ?? SonyV2.eqPresetTable.first(where: { $0.id == id })?.byte else {
                throw DriverError.unsupportedCommand("preset \(id)")
            }
            if byte == SonyV2.eqCustomByte {
                let current: EqualizerState
                if let cached = cachedEq { current = cached } else { current = try await readEq() } // never overwrite with flat
                try await applyEqBands(current.bands.map(Double.init))
            } else {
                try await applyEqPreset(id, byte: byte)
            }
        case .setEqualizerBands(let values):
            try requireEq()
            try await applyEqBands(values)
        case .setUltMode(let mode):
            guard capabilities.support(for: .ultMode) != nil else { throw DriverError.unsupportedCommand("ULT mode") }
            try await applyUltMode(mode)
        case .setButtonSoundEffect(let id, let enabled):
            guard capabilities.support(for: .buttonSoundEffects) != nil else { throw DriverError.unsupportedCommand("ULT button") }
            try await applyUltButton(id: id, enabled: enabled)
        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    // MARK: Noise control (write, then read back; success means the headset says so)

    private func applyNoise(_ mode: NoiseControlMode, level: Int, voiceFocus: Bool) async throws {
        let level = min(max(level, 0), SonyV2.maxAmbientLevel)
        let effectiveVoice = mode == .transparency ? voiceFocus : false
        _ = try await exchange(SonyV2.noiseSet(mode: mode, level: level, voiceFocus: effectiveVoice), expect: .ack)
        let state = try await confirm({
            let reply = try await self.exchange(SonyV2.noiseGet, expect: .reply(SonyV2.noiseReply, sub: SonyV2.noiseType))
            guard let state = SonyV2.parseNoise(reply) else { throw DriverError.malformedResponse("noise state") }
            return state
        }, until: { $0.mode == mode && (mode != .transparency || ($0.level == level && $0.voiceFocus == effectiveVoice)) })
        guard state.mode == mode, mode != .transparency || (state.level == level && state.voiceFocus == effectiveVoice) else {
            throw DriverError.deviceRejected("asked for \(mode.rawValue), headset reports \(state.mode.rawValue)")
        }
        cachedNoise = state
        if mode == .transparency {
            lastAmbientLevel = level
            lastVoiceFocus = effectiveVoice
        }
    }

    // MARK: ULT mode and ULT button (write, then read back)

    private func readUlt() async throws -> SonyV2.UltState {
        let reply = try await exchange(SonyV2.ultGet, expect: .reply(SonyV2.ultReply, sub: 0x03))
        guard let state = SonyV2.parseUlt(reply) else { throw DriverError.malformedResponse("ULT state") }
        cachedUlt = state
        return state
    }

    private func readUltButton() async throws -> [SoundEffectSlot] {
        let reply = try await exchange(SonyV2.ultAssignGet(type: ultAssignType), expect: .reply(SonyV2.eqReply, sub: ultAssignType))
        guard let slots = SonyV2.parseUltAssign(reply) else { throw DriverError.malformedResponse("ULT button") }
        cachedUltButton = slots
        return slots
    }

    /// Only the ULT value changes: the preset and bands are read fresh and sent back exactly as the headset reported them.
    private func applyUltMode(_ mode: UltMode) async throws {
        let current = try await readUlt()
        _ = try await exchange(SonyV2.ultSet(preset: current.presetByte, mode: mode, bands: current.bands), expect: .ack)
        let state = try await confirm({ try await self.readUlt() }, until: { $0.mode == mode })
        guard state.mode == mode else { throw DriverError.deviceRejected("asked for \(mode.title), headset reports \(state.mode.title)") }
    }

    private func applyUltButton(id: String, enabled: Bool) async throws {
        var slots = try await readUltButton()
        guard let index = slots.firstIndex(where: { $0.id == id }) else { throw DriverError.unsupportedCommand("sound effect \(id)") }
        slots[index].enabled = enabled
        // The headset needs at least one effect left in the cycle, or the button would do nothing.
        guard slots.contains(where: \.enabled) else { throw DriverError.unsupportedCommand("the ULT button needs at least one effect") }
        _ = try await exchange(SonyV2.ultAssignSet(slots, type: ultAssignType), expect: .ack)
        let after = try await confirm({ try await self.readUltButton() }, until: { $0.first(where: { $0.id == id })?.enabled == enabled })
        guard after.first(where: { $0.id == id })?.enabled == enabled else {
            throw DriverError.deviceRejected("the headset did not change the ULT button")
        }
    }

    // MARK: Equalizer (write, then read back)

    private func applyEqPreset(_ id: String, byte: UInt8) async throws {
        let request: [UInt8]
        if eqViaUlt {
            let ult = try await readUlt()
            request = SonyV2.ultSet(preset: byte, mode: ult.mode, bands: []) // the headset applies the preset's own curve
        } else {
            request = SonyV2.eqSetPreset(byte: byte)
        }
        _ = try await exchange(request, expect: .ack)
        let state = try await confirm({ try await self.readEq() }, until: { $0.preset == id })
        guard state.preset == id else { throw DriverError.deviceRejected("asked for \(id), headset reports \(state.preset)") }
    }

    private func applyEqBands(_ values: [Double]) async throws {
        let bands = values.map { Int($0.rounded()) }
        let wanted = (0..<SonyV2.eqBandCount).map { i in min(max(i < bands.count ? bands[i] : 0, SonyV2.eqRange.lowerBound), SonyV2.eqRange.upperBound) }
        let request: [UInt8]
        if eqViaUlt {
            let ult = try await readUlt()
            request = SonyV2.ultSet(preset: SonyV2.eqCustomByte, mode: ult.mode, bands: wanted.map { UInt8($0 + 10) })
        } else {
            request = SonyV2.eqSetCustom(bands: bands)
        }
        _ = try await exchange(request, expect: .ack)
        let ok: (EqualizerState) -> Bool = { $0.preset == "custom" && Array($0.bands.prefix(SonyV2.eqBandCount)) == wanted }
        let state = try await confirm({ try await self.readEq() }, until: ok)
        guard ok(state) else { throw DriverError.deviceRejected("the headset did not keep the custom equalizer") }
    }

    private func readEq() async throws -> EqualizerState {
        if eqViaUlt {
            var state = SonyV2.equalizer(from: try await readUlt())
            if state.bands.isEmpty, let previous = cachedEq { state = EqualizerState(preset: state.preset, bands: previous.bands) }
            cachedEq = state
            return state
        }
        let reply = try await exchange(SonyV2.eqGet, expect: .reply(SonyV2.eqReply, sub: 0x00))
        guard let state = SonyV2.parseEq(reply) else { throw DriverError.malformedResponse("equalizer state") }
        cachedEq = state
        return state
    }

    /// The headset ACKs a write at once and applies it a moment later: on a WH-ULT900N the first read-back still shows
    /// the old state and the new one arrives ~10-200 ms after. Poll until it agrees; only then is a write "rejected".
    private func confirm<T>(_ read: () async throws -> T, until agrees: (T) -> Bool) async throws -> T {
        var latest = try await read()
        var attempts = 0
        while !agrees(latest), attempts < 12 {
            try await Task.sleep(for: .milliseconds(attempts == 0 ? 50 : 120)) // most headsets settle within ~100 ms
            latest = try await read()
            attempts += 1
        }
        return latest
    }

    private func probeCapabilities() async -> HeadphoneCapabilities {
        let note = "Layout documented for Sony v2 models; not yet verified on this exact model."
        var features: [FeatureSupport] = []
        var modes: [NoiseControlMode] = []

        if let reply = try? await exchange(SonyV2.batteryGet, expect: .reply(SonyV2.batteryReply, sub: 0x00)),
           let bat = SonyV2.parseBattery(reply) {
            cachedBattery = bat
            features.append(FeatureSupport(.battery, confidence: .protocolKnown, notes: note))
        }
        if let reply = try? await exchange(SonyV2.noiseGet, expect: .reply(SonyV2.noiseReply, sub: SonyV2.noiseType)),
           let noise = SonyV2.parseNoise(reply) {
            cachedNoise = noise
            if noise.mode == .transparency {
                lastAmbientLevel = noise.level
                lastVoiceFocus = noise.voiceFocus
            }
            features += [.noiseControl, .transparency, .ambientLevel, .ambientVoiceFocus].map {
                FeatureSupport($0, confidence: .protocolKnown, notes: note)
            }
            modes = [.off, .noiseCancellation, .transparency]
        }
        var eqPresets: [EqualizerPreset] = []
        // Type 3 first: it carries preset, ULT mode and bands together. If the headset answers it, use it for EQ too.
        if let reply = try? await exchange(SonyV2.ultGet, expect: .reply(SonyV2.ultReply, sub: 0x03), timeout: Self.optionalProbe),
           let ult = SonyV2.parseUlt(reply) {
            cachedUlt = ult
            cachedEq = SonyV2.equalizer(from: ult)
            eqViaUlt = true
            features += [.equalizerPresets, .customEqualizer, .ultMode].map { FeatureSupport($0, confidence: .protocolKnown, notes: note) }
            eqPresets = SonyV2.eqPresetTable.map { EqualizerPreset(id: $0.id, title: $0.title) }
            // The headset knows its own preset list: ask, so the app shows exactly those, in the headset's order.
            if let reply = try? await exchange(SonyV2.eqCapabilityGet, expect: .reply(SonyV2.eqCapabilityReply, sub: 0x03), timeout: Self.optionalProbe),
               let capability = SonyV2.parseEqCapability(reply), !capability.presets.isEmpty {
                eqPresets = capability.presets.map { entry in
                    let known = SonyV2.eqPresetTable.first { $0.byte == entry.byte }
                    let id = known?.id ?? String(format: "0x%02x", entry.byte)
                    eqPresetBytes[id] = entry.byte
                    return EqualizerPreset(id: id, title: known?.title ?? entry.name)
                }
            }
        } else if let reply = try? await exchange(SonyV2.eqGet, expect: .reply(SonyV2.eqReply, sub: 0x00), timeout: Self.optionalProbe),
                  let eq = SonyV2.parseEq(reply) {
            cachedEq = eq
            features += [.equalizerPresets, .customEqualizer].map { FeatureSupport($0, confidence: .protocolKnown, notes: note) }
            eqPresets = SonyV2.eqPresetTable.map { EqualizerPreset(id: $0.id, title: $0.title) }
        }
        eqPresets.removeAll { SonyV2.eqHiddenPresetIds.contains($0.id) }
        // A model that ignored the ULT-button question once will ignore it again: remember, so later connects skip the wait.
        let silentKey = "hh.sony.noUltButton.v1"
        let model = identity?.displayName ?? ""
        var silent = UserDefaults.standard.stringArray(forKey: silentKey) ?? []
        for type in silent.contains(model) ? [] : SonyV2.ultAssignTypes {
            if let reply = try? await exchange(SonyV2.ultAssignGet(type: type), expect: .reply(SonyV2.eqReply, sub: type), timeout: Self.optionalProbe),
               let slots = SonyV2.parseUltAssign(reply), !slots.isEmpty {
                ultAssignType = type
                cachedUltButton = slots
                features.append(FeatureSupport(.buttonSoundEffects, confidence: .protocolKnown, notes: note))
                break
            }
        }
        if cachedUltButton == nil, !model.isEmpty, !silent.contains(model) {
            silent.append(model)
            UserDefaults.standard.set(silent, forKey: silentKey)
        }
        return HeadphoneCapabilities(features: features, noiseModes: modes,
                                     ambientLevelRange: modes.isEmpty ? nil : IntegerRange(minimum: 0, maximum: SonyV2.maxAmbientLevel),
                                     equalizerBandCount: eqPresets.isEmpty ? nil : SonyV2.eqBandCount,
                                     equalizerPresets: eqPresets,
                                     equalizerBandLabels: eqPresets.isEmpty ? [] : SonyV2.eqBandLabels,
                                     equalizerRange: eqPresets.isEmpty ? nil : IntegerRange(minimum: SonyV2.eqRange.lowerBound, maximum: SonyV2.eqRange.upperBound))
    }

    // MARK: Wire session

    /// One command in flight at a time: the sequence number protocol has no room for interleaving.
    private func acquire() async {
        if busy { await withCheckedContinuation { queue.append($0) } } else { busy = true }
    }

    private func release() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }

    private func exchange(_ payload: [UInt8], expect: Expectation, timeout override: Duration? = nil) async throws -> [UInt8] {
        await acquire()
        defer { release() }
        guard let link = transport else { throw DriverError.notConnected }

        let frame = SonyFrameCodec.encode(SonyFrame(type: SonyFrame.mdr, sequence: nextSequence, payload: Data(payload)))
        nextSequence ^= 1 // the device's ACK overwrites this with the authoritative value
        let id = UUID()
        let timeout = override ?? self.timeout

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
                deliver([UInt8](frame.payload))
            default:
                break
            }
        }
    }

    private func deliver(_ payload: [UInt8]) {
        guard let first = payload.first else { return }
        onTrace?("rx cmd=0x\(String(format: "%02X", first)) len=\(payload.count)")
        for (id, waiter) in waiters {
            guard case .reply(let command, let sub) = waiter.expectation, command == first else { continue }
            if let sub, payload.count < 2 || payload[1] != sub { continue }
            finish(id, .success(payload))
            return
        }
        // Unsolicited notification from headset (e.g. physical ANC button press or battery tick).
        handleUnsolicited(payload)
    }

    private func handleUnsolicited(_ payload: [UInt8]) {
        guard let identity else { return }
        var changed = false
        if payload.first == 0x25 || payload.first == SonyV2.batteryReply {
            // 0x25 is battery notify on Sony v2 (same sub/level/charging layout as 0x23 reply)
            var normalized = payload
            normalized[0] = SonyV2.batteryReply
            if let bat = SonyV2.parseBattery(normalized) {
                cachedBattery = bat
                changed = true
            }
        } else if payload.first == 0x69 || payload.first == SonyV2.noiseReply {
            // 0x69 is NC/ASM notify on Sony v2 (same layout as 0x67 reply)
            var normalized = payload
            normalized[0] = SonyV2.noiseReply
            if let noise = SonyV2.parseNoise(normalized) {
                cachedNoise = noise
                if noise.mode == .transparency {
                    lastAmbientLevel = noise.level
                    lastVoiceFocus = noise.voiceFocus
                }
                changed = true
            }
        } else if payload.first == SonyV2.parameterNotify {
            // The headset says EQ / ULT changed (the ULT button on the ear cup, or another app). Same body as the reply.
            var normalized = payload
            normalized[0] = SonyV2.ultReply
            if eqViaUlt, payload.count > 1, payload[1] == 0x03, let ult = SonyV2.parseUlt(normalized) {
                cachedUlt = ult
                var eq = SonyV2.equalizer(from: ult)
                if eq.bands.isEmpty, let previous = cachedEq { eq = EqualizerState(preset: eq.preset, bands: previous.bands) }
                cachedEq = eq
                changed = true
            } else if !eqViaUlt, payload.count > 1, payload[1] == 0x00, let eq = SonyV2.parseEq(normalized) {
                cachedEq = eq
                changed = true
            } else {
                // A layout this app doesn't know: don't wait for the next poll, ask the headset what it is now.
                Task { await self.refreshParameters() }
            }
        }
        if changed {
            let snap = HeadphoneSnapshot(
                identity: identity,
                connected: true,
                battery: cachedBattery,
                noiseMode: cachedNoise?.mode,
                ambientLevel: cachedNoise.map { $0.mode == .transparency ? $0.level : 0 },
                voiceFocus: cachedNoise?.voiceFocus,
                equalizer: payload.first == SonyV2.parameterNotify ? cachedEq : nil,
                ultMode: payload.first == SonyV2.parameterNotify ? cachedUlt?.mode : nil
            )
            onUnsolicited?(snap)
        }
    }

    /// Re-read EQ + ULT and tell the app, for a change notice we could not parse.
    private func refreshParameters() async {
        guard let identity, transport != nil, let eq = try? await readEq() else { return }
        onUnsolicited?(HeadphoneSnapshot(identity: identity, connected: true, equalizer: eq, ultMode: cachedUlt?.mode))
    }
}
