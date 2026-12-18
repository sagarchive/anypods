import Foundation

extension NothingNTLinkDriver {
    func performStage2(_ command: HeadphoneCommand, capabilities: HeadphoneCapabilities) async throws {
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            guard let wireMode = Self.toNothingMode(mode) else {
                throw DriverError.unsupportedCommand(mode.rawValue)
            }
            try await sendOnly(NothingCommandFactory.setNoiseControl(wireMode))
            let reply = try await exchange(NothingCommandFactory.getNoiseControl(), expectCommand: NothingProtocol.Cmd.getNoiseControl)
            guard let confirmed = Self.parseNoiseMode(reply.payload) else {
                throw DriverError.malformedResponse("noise control")
            }
            guard confirmed == mode else {
                throw DriverError.deviceRejected("asked for \(mode.rawValue), headset reports \(confirmed.rawValue)")
            }
            cachedNoiseMode = confirmed

        case .setNoiseState(let state):
            try await performStage2(.setNoiseMode(state.primaryMode), capabilities: capabilities)

        case .setLowLatency(let enabled) where capabilities.support(for: .lowLatencyMode) != nil:
            try await sendOnly(NothingCommandFactory.setLowLatency(enabled: enabled))
            let reply = try await exchange(NothingCommandFactory.getLowLatency(), expectCommand: NothingProtocol.Cmd.getLowLatency)
            guard let confirmed = Self.parseLowLatency(reply.payload) else {
                throw DriverError.malformedResponse("low latency")
            }
            guard confirmed == enabled else {
                throw DriverError.deviceRejected("low latency did not change")
            }
            cachedLowLatency = confirmed

        case .setEqualizerPreset(let presetID) where capabilities.support(for: .equalizerPresets) != nil:
            guard let wireID = NothingProtocol.eqPresetWireID(for: presetID) else {
                throw DriverError.unsupportedCommand("EQ preset \(presetID)")
            }
            if cachedAdvancedEqEnabled == true {
                try await sendOnly(NothingCommandFactory.setAdvancedEqMode(enabled: false))
                cachedAdvancedEqEnabled = false
            }
            try await sendOnly(NothingCommandFactory.setEqPreset(wireID: wireID))
            let reply = try await exchange(NothingCommandFactory.getEqPreset(), expectCommand: NothingProtocol.Cmd.getEqPreset)
            guard let confirmed = NothingProtocol.parseEqPreset(reply.payload) else {
                throw DriverError.malformedResponse("EQ preset")
            }
            guard confirmed == presetID else {
                throw DriverError.deviceRejected("asked for EQ preset \(presetID), headset reports \(confirmed)")
            }
            let currentBands = cachedEqualizer?.bands ?? []
            cachedEqualizer = EqualizerState(preset: confirmed, bands: currentBands, parametricBands: cachedEqualizer?.parametricBands)

        case .setEqualizerBands(let gains) where capabilities.support(for: .customEqualizer) != nil:
            let existing = cachedEqualizer?.parametricBands ?? [
                PEQBand(filterType: .lowShelf, frequencyHz: 140, gainDb: 0, qFactor: 0.8),
                PEQBand(filterType: .peaking, frequencyHz: 980, gainDb: 0, qFactor: 0.7),
                PEQBand(filterType: .highShelf, frequencyHz: 3500, gainDb: 0, qFactor: 1.0),
            ]
            guard gains.count == existing.count else {
                throw DriverError.malformedResponse("expected \(existing.count) EQ bands, got \(gains.count)")
            }
            let updated = zip(existing, gains).map { band, gain in
                PEQBand(filterType: band.filterType, frequencyHz: band.frequencyHz, gainDb: gain, qFactor: band.qFactor)
            }
            let payload = try NothingProtocol.encodeSimpleEq(totalGainDb: cachedTotalGainDb, bands: updated)
            try await sendOnly(NothingCommandFactory.setEqPreset(wireID: 0x05))
            try await sendOnly(NothingCommandFactory.setSimpleEq(payload: payload))
            let reply = try await exchange(NothingCommandFactory.getSimpleEq(), expectCommand: NothingProtocol.Cmd.getSimpleEq)
            guard let parsed = NothingProtocol.parseSimpleEq(reply.payload) else {
                throw DriverError.malformedResponse("simple EQ read-back")
            }
            for (expected, actual) in zip(updated, parsed.bands) {
                guard abs(expected.gainDb - actual.gainDb) <= 0.25 else {
                    throw DriverError.deviceRejected("EQ band gain did not apply")
                }
            }
            cachedTotalGainDb = parsed.totalGainDb
            cachedEqualizer = EqualizerState(
                preset: "custom",
                bands: parsed.bands.map { Int($0.gainDb.rounded()) },
                parametricBands: parsed.bands
            )

        case .setParametricEqualizer(let bands) where capabilities.support(for: .parametricEqualizer) != nil:
            let payload = try NothingProtocol.encodeAdvancedEq(profileIndex: 0, totalGainDb: cachedTotalGainDb, bands: bands)
            try await sendOnly(NothingCommandFactory.setAdvancedEqMode(enabled: true))
            try await sendOnly(NothingCommandFactory.setAdvancedEqBands(payload: payload))
            let reply = try await exchange(NothingCommandFactory.getAdvancedEqBands(), expectCommand: NothingProtocol.Cmd.getAdvancedEqBands)
            guard let parsed = NothingProtocol.parseAdvancedEq(reply.payload), parsed.bands.count == bands.count else {
                throw DriverError.malformedResponse("parametric EQ read-back")
            }
            for (expected, actual) in zip(bands, parsed.bands) {
                guard abs(expected.gainDb - actual.gainDb) <= 0.25,
                      abs(expected.frequencyHz - actual.frequencyHz) <= 1.0 else {
                    throw DriverError.deviceRejected("parametric EQ band did not apply")
                }
            }
            cachedAdvancedEqEnabled = true
            cachedTotalGainDb = parsed.totalGainDb
            cachedEqualizer = EqualizerState(
                preset: "advanced_custom",
                bands: parsed.bands.map { Int($0.gainDb.rounded()) },
                parametricBands: parsed.bands
            )

        case .setButtonBinding(let binding) where capabilities.support(for: .gestureConfiguration) != nil:
            guard let tuple = NothingProtocol.toRawTuple(binding) else {
                throw DriverError.unsupportedCommand("button binding \(binding.id)")
            }
            try await sendOnly(NothingCommandFactory.setGestures([tuple]))
            let reply = try await exchange(NothingCommandFactory.getGestures(), expectCommand: NothingProtocol.Cmd.getGestures)
            guard let tuples = NothingProtocol.parseGestureTuples(reply.payload) else {
                throw DriverError.malformedResponse("gesture read-back")
            }
            let bindings = tuples.compactMap(NothingProtocol.toButtonBinding)
            guard bindings.contains(binding) else {
                throw DriverError.deviceRejected("gesture \(binding.id) rejected by headset")
            }
            cachedRawGestures = tuples
            cachedButtonBindings = bindings

        case .resetButtonBinding(let side, let input, let gesture) where capabilities.support(for: .gestureConfiguration) != nil:
            let defaultAction = capabilities.buttonCapabilities
                .first(where: { $0.side == side && $0.input == input })?
                .defaultActions[gesture] ?? .none
            try await performStage2(
                .setButtonBinding(ButtonBinding(side: side, input: input, gesture: gesture, action: defaultAction)),
                capabilities: capabilities
            )

        case .setWearDetection(let enabled) where capabilities.support(for: .wearDetection) != nil:
            try await sendOnly(NothingCommandFactory.setWearDetection(enabled: enabled))
            let reply = try await exchange(NothingCommandFactory.getWearDetection(), expectCommand: NothingProtocol.Cmd.getWearDetection)
            guard let confirmed = NothingProtocol.parseWearDetection(reply.payload) else {
                throw DriverError.malformedResponse("wear detection")
            }
            guard confirmed == enabled else {
                throw DriverError.deviceRejected("wear detection did not change")
            }
            cachedWearDetection = confirmed

        case .setMultipointEnabled(let enabled) where capabilities.support(for: .multipoint) != nil:
            try await sendOnly(NothingCommandFactory.setMultipointEnabled(enabled))
            let reply = try await exchange(NothingCommandFactory.getMultipointEnabled(), expectCommand: NothingProtocol.Cmd.getMultipointEnabled)
            guard let raw = reply.payload.first else {
                throw DriverError.malformedResponse("multipoint toggle")
            }
            let confirmed = (raw != 0)
            guard confirmed == enabled else {
                throw DriverError.deviceRejected("multipoint toggle did not change")
            }
            cachedMultipoint = MultipointState(
                enabled: confirmed,
                maxConnected: 2,
                devices: cachedMultipoint?.devices ?? []
            )

        case .multipointAction(let action, let deviceID) where capabilities.supportsMultipointList:
            let connect: Bool
            switch action {
            case .connect, .switchSource: connect = true
            case .disconnect: connect = false
            case .forget:
                // Open question in `docs/re/nothing.md`: host-delete opcode is not confirmed in `DualConnectViewModel`.
                throw DriverError.unsupportedCommand("multipoint forget is not confirmed on Nothing NT Link")
            }
            guard let frame = NothingCommandFactory.setMultipointHost(connect: connect, mac: deviceID) else {
                throw DriverError.malformedResponse("invalid MAC \(deviceID)")
            }
            try await sendOnly(frame)
            let reply = try await exchange(NothingCommandFactory.getMultipointList(), expectCommand: NothingProtocol.Cmd.getMultipointList)
            guard let devices = NothingProtocol.parseMultipointList(reply.payload) else {
                throw DriverError.malformedResponse("multipoint device list")
            }
            if let match = devices.first(where: { $0.id.caseInsensitiveCompare(deviceID) == .orderedSame }),
               match.connected != connect {
                throw DriverError.deviceRejected("multipoint host \(deviceID) did not change state")
            }
            cachedMultipoint = MultipointState(
                enabled: cachedMultipoint?.enabled ?? true,
                maxConnected: 2,
                devices: devices
            )

        case .setBassBoostLevel(let level) where capabilities.support(for: .bassBoost) != nil:
            let clamped = min(5, max(0, level))
            try await sendOnly(NothingCommandFactory.setUltraBass(level: clamped))
            let reply = try await exchange(NothingCommandFactory.getUltraBass(), expectCommand: NothingProtocol.Cmd.getUltraBass)
            guard let confirmed = NothingProtocol.parseUltraBass(reply.payload) else {
                throw DriverError.malformedResponse("ultra bass")
            }
            guard confirmed == clamped else {
                throw DriverError.deviceRejected("ultra bass did not change")
            }
            cachedUltraBass = confirmed

        case .setSpatialAudio(let mode) where capabilities.support(for: .spatialAudio) != nil:
            try await sendOnly(NothingCommandFactory.setSpatialAudio(mode))
            let reply = try await exchange(NothingCommandFactory.getSpatialAudio(), expectCommand: NothingProtocol.Cmd.getSpatialAudio)
            guard let confirmed = NothingProtocol.parseSpatialAudio(reply.payload) else {
                throw DriverError.malformedResponse("spatial audio")
            }
            guard confirmed == mode else {
                throw DriverError.deviceRejected("spatial audio did not change")
            }
            cachedSpatialAudio = confirmed

        case .setCodecPriority(let prioritizeQuality) where capabilities.support(for: .codecPriority) != nil:
            try await sendOnly(NothingCommandFactory.setHighResCodec(enabled: prioritizeQuality))
            let reply = try await exchange(NothingCommandFactory.getHighResCodec(), expectCommand: NothingProtocol.Cmd.getHighResCodec)
            guard let raw = reply.payload.first else {
                throw DriverError.malformedResponse("high-res codec")
            }
            let confirmed = (raw != 0)
            guard confirmed == prioritizeQuality else {
                throw DriverError.deviceRejected("high-res codec did not change")
            }
            cachedHighResCodec = confirmed

        case .findEarbuds(let side):
            let isSingle = (identity?.formFactor == .overEar)
            if side == .both && !isSingle {
                try await sendOnly(NothingCommandFactory.findEarbuds(side: .left, ring: true, isSingleBody: false))
                try await sendOnly(NothingCommandFactory.findEarbuds(side: .right, ring: true, isSingleBody: false))
            } else {
                try await sendOnly(NothingCommandFactory.findEarbuds(side: side, ring: true, isSingleBody: isSingle))
            }

        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }
}
