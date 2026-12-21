import Foundation

extension RealmeTLDriver {
    func performStage3(_ command: HeadphoneCommand, capabilities: HeadphoneCapabilities) async throws {
        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            // Noise cancelling comes back at the last strength the user chose (Max until told otherwise).
            let wanted: NoiseControlState? = mode == .noiseCancellation ? .anc(level: lastAncLevel) : nil
            let wire: UInt8? = mode == .noiseCancellation ? RealmeTLReassembler.ancWireValue(level: lastAncLevel)
                                                          : RealmeTLReassembler.noiseValue(for: mode)
            guard let value = wire else { throw DriverError.unsupportedCommand(mode.rawValue) }
            let ack = try await request(RealmeTLProtocol.Cmd.setNoise, [0x01, 0x01, value])
            if ack.status == 0x0E { throw DriverError.notWorn }   // measured: 0x0E while both buds were in the case
            guard ack.status == 0 else {
                throw DriverError.deviceRejected("noise control, status \(ack.status.map(String.init) ?? "none")")
            }
            // Earbuds can apply a write a moment after acknowledging it, so read back a few times.
            var seen: NoiseControlMode?
            var settled = false
            for attempt in 0..<4 {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
                let reply = try await request(RealmeTLProtocol.Cmd.getNoise, RealmeTLProtocol.Cmd.noiseQuery)
                seen = RealmeTLReassembler.parseNoiseMode(reply.data)
                settled = wanted.map { RealmeTLReassembler.parseNoiseState(reply.data) == $0 } ?? (seen == mode)
                if settled { noteNoise(reply.data); break }
            }
            guard let seen else { throw DriverError.malformedResponse("noise control") }
            guard settled else {
                throw DriverError.deviceRejected("asked for \(mode.rawValue), earbuds report \(seen.rawValue)")
            }
            cachedNoiseMode = seen

        case .setNoiseState(let state):
            switch state {
            case .off, .transparency:
                try await performStage3(.setNoiseMode(state.primaryMode), capabilities: capabilities)
            case .anc(_, true, _):
                try await performStage3(.setNoiseMode(.adaptive), capabilities: capabilities)
            case .anc(let level, _, let wind):
                if let level {
                    guard let range = capabilities.ancLevelRange, (range.minimum...range.maximum).contains(level) else {
                        throw DriverError.unsupportedCommand("ANC strength \(level)")
                    }
                    lastAncLevel = level
                }
                if cachedNoiseState != .anc(level: lastAncLevel) {
                    try await performStage3(.setNoiseMode(.noiseCancellation), capabilities: capabilities)
                }
                if let wind, capabilities.supportsWindReduction, wind != cachedWindNoise {
                    try await writeSwitch(.windNoiseReduction, enabled: wind)
                    cachedWindNoise = wind
                }
            }

        case .setLowLatency(let enabled) where capabilities.support(for: .lowLatencyMode) != nil:
            try await writeSwitch(.gameMode, enabled: enabled)
            cachedLowLatency = enabled

        case .setCodecPriority(let prioritizeQuality) where capabilities.support(for: .codecPriority) != nil:
            try await writeSwitch(.highQualityAudio, enabled: prioritizeQuality)
            cachedHighQualityAudio = prioritizeQuality

        case .setSpatialAudio(let mode) where capabilities.support(for: .spatialAudio) != nil:
            let enabled = (mode != .off)
            try await writeSwitch(.spatialAudio3D, enabled: enabled)
            cachedSpatialAudio = enabled ? .fixed : .off

        case .setEqualizerPreset(let presetID) where capabilities.support(for: .equalizerPresets) != nil:
            guard let wireID = RealmeTLProtocol.eqPresetWireID(for: presetID) else {
                throw DriverError.unsupportedCommand("EQ preset \(presetID)")
            }
            let ack = try await request(RealmeTLProtocol.Cmd.setEqPreset, [wireID])
            guard ack.status == 0 else { throw DriverError.deviceRejected("EQ preset status \(ack.status ?? 255)") }
            let reply = try await request(RealmeTLProtocol.Cmd.getEqPreset)
            guard let confirmed = RealmeTLProtocol.parseEqPreset(reply.data), confirmed == presetID else {
                throw DriverError.deviceRejected("EQ preset did not change")
            }
            cachedEqPreset = confirmed

        case .setEqualizerBands(let gains) where capabilities.support(for: .customEqualizer) != nil:
            let base = cachedCustomEq ?? RealmeTLProtocol.CustomEQProfile(
                isSelected: true,
                minDb: -6,
                maxDb: 6,
                eqID: 1,
                name: "Custom",
                frequenciesHz: RealmeTLProtocol.defaultCustomFrequenciesHz,
                gainsDb: [0, 0, 0, 0, 0, 0]
            )
            guard gains.count == base.frequenciesHz.count else {
                throw DriverError.malformedResponse("expected \(base.frequenciesHz.count) EQ bands, got \(gains.count)")
            }
            let rounded = gains.map { min(base.maxDb, max(base.minDb, Int($0.rounded()))) }
            let updated = RealmeTLProtocol.CustomEQProfile(
                isSelected: true,
                minDb: base.minDb,
                maxDb: base.maxDb,
                eqID: base.eqID,
                name: base.name,
                frequenciesHz: base.frequenciesHz,
                gainsDb: rounded
            )
            let ack = try await request(RealmeTLProtocol.Cmd.setCustomEq, RealmeTLProtocol.encodeSetCustomEq(action: customEqIsPlaceholder ? 0x01 : 0x02, profile: updated))
            guard ack.status == 0 else { throw DriverError.deviceRejected("custom EQ status \(ack.status ?? 255)") }
            let reply = try await request(RealmeTLProtocol.Cmd.getCustomEq)
            guard let profiles = RealmeTLProtocol.parseCustomEq(reply.data),
                  let confirmed = profiles.first(where: { $0.eqID == updated.eqID }) ?? profiles.first,
                  confirmed.gainsDb == rounded else {
                throw DriverError.deviceRejected("custom EQ read-back mismatch")
            }
            var final = confirmed
            if !confirmed.isSelected {
                // A built-in preset was in charge: an update (action 2) leaves it there. Action 1 = add/select per
                // `docs/re/realme.md`; selecting an existing profile with it is unverified on hardware, so read back again.
                let select = try await request(RealmeTLProtocol.Cmd.setCustomEq, RealmeTLProtocol.encodeSetCustomEq(action: 0x01, profile: updated))
                guard select.status == 0 else { throw DriverError.deviceRejected("custom EQ select status \(select.status ?? 255)") }
                let again = try await request(RealmeTLProtocol.Cmd.getCustomEq)
                guard let picked = RealmeTLProtocol.parseCustomEq(again.data)?.first(where: { $0.eqID == updated.eqID }), picked.isSelected else {
                    throw DriverError.deviceRejected("custom EQ was saved but the earbuds kept their built-in preset")
                }
                final = picked
            }
            cachedCustomEq = final
            cachedEqPreset = "custom"
            customEqIsPlaceholder = false

        case .setBassBoostLevel(let level) where capabilities.support(for: .bassBoost) != nil:
            let base = cachedDynamicBass ?? RealmeTLProtocol.DynamicBassState(minValue: -5, maxValue: 5, currentValue: 0)
            let target = RealmeTLProtocol.DynamicBassState(
                minValue: base.minValue,
                maxValue: base.maxValue,
                currentValue: min(base.maxValue, max(base.minValue, level))
            )
            let ack = try await request(RealmeTLProtocol.Cmd.setDynamicBass, RealmeTLProtocol.encodeDynamicBass(target))
            guard ack.status == 0 else { throw DriverError.deviceRejected("dynamic bass status \(ack.status ?? 255)") }
            let reply = try await request(RealmeTLProtocol.Cmd.getDynamicBass)
            guard let confirmed = RealmeTLProtocol.parseDynamicBass(reply.data),
                  confirmed.currentValue == target.currentValue else {
                throw DriverError.deviceRejected("dynamic bass read-back mismatch")
            }
            cachedDynamicBass = confirmed

        case .setButtonBinding(let binding) where capabilities.support(for: .gestureConfiguration) != nil:
            guard let entry = RealmeTLProtocol.toRawKeyFunction(binding) else {
                throw DriverError.unsupportedCommand("gesture \(binding.id)")
            }
            let ack = try await request(RealmeTLProtocol.Cmd.setGestures, RealmeTLProtocol.encodeSetGesture(entry))
            guard ack.status == 0 else { throw DriverError.deviceRejected("gesture write status \(ack.status ?? 255)") }
            let reply = try await request(RealmeTLProtocol.Cmd.getGestures, RealmeTLProtocol.defaultGestureQueryPayload)
            guard let entries = RealmeTLProtocol.parseGestures(reply.data) else {
                throw DriverError.malformedResponse("gesture read-back")
            }
            let bindings = entries.compactMap(RealmeTLProtocol.toButtonBinding)
            guard bindings.contains(binding) else {
                throw DriverError.deviceRejected("gesture \(binding.id) not applied")
            }
            cachedButtonBindings = bindings

        case .resetButtonBinding(let side, let input, let gesture) where capabilities.support(for: .gestureConfiguration) != nil:
            let defaultAction = capabilities.buttonCapabilities
                .first(where: { $0.side == side && $0.input == input })?
                .defaultActions[gesture] ?? .none
            try await performStage3(
                .setButtonBinding(ButtonBinding(side: side, input: input, gesture: gesture, action: defaultAction)),
                capabilities: capabilities
            )

        case .setMultipointEnabled(let enabled) where capabilities.support(for: .multipoint) != nil:
            try await writeSwitch(.dualConnection, enabled: enabled)
            cachedMultipoint = MultipointState(
                enabled: enabled,
                maxConnected: 2,
                devices: cachedMultipoint?.devices ?? []
            )

        case .multipointAction(let action, let deviceID) where capabilities.supportsMultipointList:
            let hostAction: RealmeTLProtocol.MultipointHostAction
            switch action {
            case .disconnect: hostAction = .disconnect
            case .connect, .switchSource: hostAction = .connect
            case .forget: hostAction = .delete
            }
            guard let payload = RealmeTLProtocol.encodeMultipointAction(mac: deviceID, action: hostAction) else {
                throw DriverError.malformedResponse("invalid MAC \(deviceID)")
            }
            let ack = try await request(RealmeTLProtocol.Cmd.setMultipointAction, payload)
            guard ack.status == 0 else { throw DriverError.deviceRejected("multipoint action status \(ack.status ?? 255)") }
            let reply = try await request(RealmeTLProtocol.Cmd.getMultipointList)
            guard let devices = RealmeTLProtocol.parseMultipointList(reply.data) else {
                throw DriverError.malformedResponse("multipoint list")
            }
            switch hostAction {
            case .connect:
                if let m = devices.first(where: { $0.id.caseInsensitiveCompare(deviceID) == .orderedSame }), !m.connected {
                    throw DriverError.deviceRejected("host \(deviceID) failed to connect")
                }
            case .disconnect:
                if let m = devices.first(where: { $0.id.caseInsensitiveCompare(deviceID) == .orderedSame }), m.connected {
                    throw DriverError.deviceRejected("host \(deviceID) failed to disconnect")
                }
            case .delete:
                if devices.contains(where: { $0.id.caseInsensitiveCompare(deviceID) == .orderedSame }) {
                    throw DriverError.deviceRejected("host \(deviceID) was not deleted")
                }
            }
            cachedMultipoint = MultipointState(
                enabled: cachedMultipoint?.enabled ?? true,
                maxConnected: 2,
                devices: devices
            )

        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    private func writeSwitch(_ feature: RealmeTLProtocol.FeatureSwitch, enabled: Bool) async throws {
        let ack = try await request(RealmeTLProtocol.Cmd.setSwitch, [feature.rawValue, enabled ? 0x01 : 0x00])
        guard ack.status == 0 else {
            throw DriverError.deviceRejected("switch 0x\(String(format: "%02X", feature.rawValue)) rejected")
        }
        let reply = try await request(RealmeTLProtocol.Cmd.getSwitches, RealmeTLProtocol.encodeGetSwitches([feature]))
        guard let map = RealmeTLProtocol.parseSwitches(reply.data), let confirmed = map[feature] else {
            throw DriverError.malformedResponse("switch read-back")
        }
        guard confirmed == enabled else {
            throw DriverError.deviceRejected("switch 0x\(String(format: "%02X", feature.rawValue)) did not change")
        }
    }
}
