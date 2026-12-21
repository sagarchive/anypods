import Foundation

extension SonyMDRDriver {

    // MARK: - Command Dispatch

    public func perform(_ command: HeadphoneCommand) async throws {
        guard transport != nil, let capabilities else { throw DriverError.notConnected }
        func requireFeature(_ feature: HeadphoneFeature, _ label: String) throws {
            guard capabilities.support(for: feature) != nil else {
                throw DriverError.unsupportedCommand(label)
            }
        }

        switch command {
        case .setNoiseMode(let mode) where capabilities.noiseModes.contains(mode):
            try requireFeature(.noiseControl, "noise control")
            try await applyNoise(mode, level: lastAmbientLevel, voiceFocus: mode == .transparency ? lastVoiceFocus : false)
        case .setNoiseState(let state):
            try requireFeature(.noiseControl, "noise control")
            let mode = state.primaryMode
            guard capabilities.noiseModes.contains(mode) else { throw DriverError.unsupportedCommand(mode.rawValue) }
            switch state {
            case .transparency(let lvl, let vf):
                try await applyNoise(.transparency, level: lvl ?? lastAmbientLevel, voiceFocus: vf ?? lastVoiceFocus)
            default:
                try await applyNoise(mode, level: lastAmbientLevel, voiceFocus: false)
            }
        case .setAmbientLevel(let level):
            try requireFeature(.noiseControl, "noise control")
            try await applyNoise(.transparency, level: level, voiceFocus: lastVoiceFocus)
        case .setVoiceFocus(let enabled):
            try requireFeature(.noiseControl, "noise control")
            try await applyNoise(.transparency, level: lastAmbientLevel, voiceFocus: enabled)
        case .setEqualizerPreset(let id):
            try requireFeature(.equalizerPresets, "equalizer")
            guard let byte = eqPresetBytes[id] ?? SonyV2.eqPresetTable.first(where: { $0.id == id })?.byte else {
                throw DriverError.unsupportedCommand("preset \(id)")
            }
            if byte == customPresetByte() {
                let current: EqualizerState
                if let cached = cachedEq { current = cached } else { current = try await readEq() }
                try await applyEqBands(current.bands.map(Double.init))
            } else {
                try await applyEqPreset(id, byte: byte)
            }
        case .setEqualizerBands(let values):
            try requireFeature(.customEqualizer, "custom equalizer")
            try await applyEqBands(values)
        case .setUltMode(let mode):
            try requireFeature(.ultMode, "ULT mode")
            try await applyUltMode(mode)
        case .setButtonSoundEffect(let id, let enabled):
            try requireFeature(.buttonSoundEffects, "ULT button")
            try await applyUltButton(id: id, enabled: enabled)
        case .setButtonPreset(let keyID, let presetID):
            try requireFeature(.gestureConfiguration, "button preset")
            try await applyButtonPreset(keyID: keyID, presetID: presetID)
        case .setButtonBinding(let binding):
            try requireFeature(.gestureConfiguration, "button gesture")
            try await applyCustomGestureBinding(binding)
        case .resetButtonBinding(let side, let input, let gesture):
            try requireFeature(.gestureConfiguration, "reset button")
            try await applyResetButton(side: side, input: input, gesture: gesture)
        case .setMultipointEnabled(let enabled):
            try requireFeature(.multipoint, "multipoint toggle")
            try await applyMultipointEnabled(enabled)
        case .multipointAction(let action, let deviceID):
            try requireFeature(.multipoint, "multipoint")
            try await applyMultipointAction(action, deviceID: deviceID)
        case .setSpeakToChat(let enabled):
            try requireFeature(.speakToChat, "Speak-to-Chat")
            try await applySpeakToChat(enabled)
        case .setAutomaticPowerOff(let minutes):
            try requireFeature(.automaticPowerOff, "auto power-off")
            try await applyAutoPowerOff(minutes: minutes)
        case .setCodecPriority(let prioritizeQuality):
            try requireFeature(.codecPriority, "connection priority")
            try await applyCodecPriority(prioritizeQuality)
        case .setUpscaling(let enabled):
            try requireFeature(.upscaling, "DSEE upscaling")
            try await applyUpscaling(enabled)
        case .setSafeListeningLimit(let enabled, let limitDb):
            try requireFeature(.safeListening, "safe listening")
            try await applySafeListening(enabled: enabled, level: limitDb)
        default:
            throw DriverError.unsupportedCommand(String(describing: command))
        }
    }

    // MARK: - Late-Apply Read-Back Polling

    /// Sony headsets ACK writes immediately and apply them ~10–200 ms later.
    /// Poll read-back until the headset reports the expected state or attempts exhaust.
    func confirm<T: Sendable>(_ read: () async throws -> T, until agrees: (T) -> Bool) async throws -> T {
        try Task.checkCancellation()
        var latest = try await read()
        var attempts = 0
        while !agrees(latest), attempts < 12 {
            try await Task.sleep(for: .milliseconds(attempts == 0 ? 50 : 120))
            try Task.checkCancellation()
            latest = try await read()
            attempts += 1
        }
        return latest
    }

    // MARK: - Noise Control

    private func applyNoise(_ mode: NoiseControlMode, level: Int, voiceFocus: Bool) async throws {
        let level = min(max(level, 0), SonyV2.maxAmbientLevel)
        let effectiveVoice = mode == .transparency ? voiceFocus : false
        let cmd = SonyCommand<SonyTable1>(SonyV2.noiseSet(mode: mode, level: level, voiceFocus: effectiveVoice))
        _ = try await exchangeT1(cmd, expect: .ack)
        let state = try await confirm({
            let reply = try await self.exchangeT1(SonyCommand([0x66, SonyV2.noiseType]), expect: .reply(table: SonyTable1.frameType, opcode: 0x67, sub: SonyV2.noiseType))
            guard let parsed = SonyV2.parseNoise(reply) else { throw DriverError.malformedResponse("noise state") }
            return parsed
        }, until: { $0.mode == mode && (mode != .transparency || ($0.level == level && $0.voiceFocus == effectiveVoice)) })
        guard state.mode == mode, mode != .transparency || (state.level == level && state.voiceFocus == effectiveVoice) else {
            throw DriverError.deviceRejected("asked for \(mode.rawValue), headset reports \(state.mode.rawValue)")
        }
        cachedNoise = state
        if state.level > 0 { lastAmbientLevel = state.level }
        if mode == .transparency {
            lastAmbientLevel = level
            lastVoiceFocus = effectiveVoice
        }
    }

    // MARK: - Dynamic EQ & ULT

    private func customPresetByte() -> UInt8 {
        cachedEqCap?.customPresetByte ?? SonyV2.eqCustomByte
    }

    private func eqLevelSteps() -> Int {
        cachedEqCap?.levelSteps ?? 21
    }

    private func eqBandCount() -> Int {
        cachedEqCap?.bandCount ?? SonyV2.eqBandCount
    }

    func readUlt() async throws -> SonyEqualizer.UltParamState {
        let reply = try await exchangeT1(
            SonyEqualizer.getParam(type: SonyEqualizer.typePresetEqAndUlt),
            expect: .reply(table: SonyTable1.frameType, opcode: 0x57, sub: SonyEqualizer.typePresetEqAndUlt)
        )
        guard let state = SonyEqualizer.parseUltParam(reply) else { throw DriverError.malformedResponse("ULT state") }
        cachedUlt = state
        return state
    }

    func readEq() async throws -> EqualizerState {
        let steps = eqLevelSteps()
        if eqViaUlt {
            let ult = try await readUlt()
            var state = SonyEqualizer.equalizerState(from: ult, levelSteps: steps)
            if state.bands.isEmpty, let previous = cachedEq {
                state = EqualizerState(preset: state.preset, bands: previous.bands)
            }
            cachedEq = state
            return state
        }
        let reply = try await exchangeT1(
            SonyEqualizer.getParam(type: SonyEqualizer.typePresetEq),
            expect: .reply(table: SonyTable1.frameType, opcode: 0x57, sub: SonyEqualizer.typePresetEq)
        )
        guard let state = SonyEqualizer.parsePlainParam(reply, levelSteps: steps) else {
            throw DriverError.malformedResponse("equalizer state")
        }
        cachedEq = state
        return state
    }

    private func applyEqPreset(_ id: String, byte: UInt8) async throws {
        let cmd: SonyCommand<SonyTable1>
        if eqViaUlt {
            let ult = try await readUlt()
            cmd = SonyEqualizer.setUltPreset(presetByte: byte, mode: ult.ultMode)
        } else {
            cmd = SonyEqualizer.setPlainPreset(presetByte: byte)
        }
        _ = try await exchangeT1(cmd, expect: .ack)
        let state = try await confirm({ try await self.readEq() }, until: { $0.preset == id })
        guard state.preset == id else {
            throw DriverError.deviceRejected("asked for \(id), headset reports \(state.preset)")
        }
    }

    private func applyEqBands(_ values: [Double]) async throws {
        let count = eqBandCount()
        let steps = eqLevelSteps()
        let offset = max(0, (steps - 1) / 2)
        let customByte = customPresetByte()
        let customID = SonyEqualizer.presetIdentifier(for: customByte)

        let gains = values.map { Int($0.rounded()) }
        let wanted = (0..<count).map { i in min(max(i < gains.count ? gains[i] : 0, -offset), offset) }

        let cmd: SonyCommand<SonyTable1>
        if eqViaUlt {
            let ult = try await readUlt()
            cmd = SonyEqualizer.setUltCustom(presetByte: customByte, mode: ult.ultMode, gains: wanted, bandCount: count, levelSteps: steps)
        } else {
            cmd = SonyEqualizer.setPlainCustom(presetByte: customByte, gains: wanted, bandCount: count, levelSteps: steps)
        }
        _ = try await exchangeT1(cmd, expect: .ack)
        let ok: (EqualizerState) -> Bool = { $0.preset == customID && Array($0.bands.prefix(count)) == wanted }
        let state = try await confirm({ try await self.readEq() }, until: ok)
        guard ok(state) else {
            throw DriverError.deviceRejected("the headset did not keep the custom equalizer")
        }
    }

    private func applyUltMode(_ mode: UltMode) async throws {
        let current = try await readUlt()
        // Fixed presets send band count = 0 (Lj20/h;->s); on a custom preset, echo rawBands so firmware never wipes custom EQ.
        let cmd: SonyCommand<SonyTable1>
        if current.presetByte == customPresetByte(), !current.rawBands.isEmpty {
            cmd = SonyCommand([0x58, SonyEqualizer.typePresetEqAndUlt, current.presetByte, UInt8(mode.rawValue), UInt8(current.rawBands.count)] + current.rawBands)
        } else {
            cmd = SonyEqualizer.setUltPreset(presetByte: current.presetByte, mode: mode)
        }
        _ = try await exchangeT1(cmd, expect: .ack)
        let state = try await confirm({ try await self.readUlt() }, until: { $0.ultMode == mode })
        guard state.ultMode == mode else {
            throw DriverError.deviceRejected("asked for \(mode.title), headset reports \(state.ultMode.title)")
        }
    }

    func readUltButton() async throws -> [SoundEffectSlot] {
        let reply = try await exchangeT1(
            SonyEqualizer.getUltButtonAssign,
            expect: .reply(table: SonyTable1.frameType, opcode: 0x57, sub: SonyEqualizer.typeUltButtonAssign)
        )
        guard let slots = SonyEqualizer.parseUltButtonAssign(reply) else { throw DriverError.malformedResponse("ULT button") }
        cachedUltButton = slots
        return slots
    }

    private func applyUltButton(id: String, enabled: Bool) async throws {
        var slots = try await readUltButton()
        guard let index = slots.firstIndex(where: { $0.id == id }) else { throw DriverError.unsupportedCommand("sound effect \(id)") }
        slots[index].enabled = enabled
        let minRequired = max(1, cachedUltButtonCap?.minSelect ?? 1)
        guard slots.filter(\.enabled).count >= minRequired else {
            throw DriverError.unsupportedCommand("the ULT button needs at least \(minRequired) effect")
        }
        _ = try await exchangeT1(SonyEqualizer.setUltButtonAssign(slots), expect: .ack)
        let after = try await confirm({ try await self.readUltButton() }, until: { $0.first(where: { $0.id == id })?.enabled == enabled })
        guard after.first(where: { $0.id == id })?.enabled == enabled else {
            throw DriverError.deviceRejected("the headset did not change the ULT button")
        }
    }

    // MARK: - Buttons & Touch Assignment

    private func readButtonPresets() async throws -> [UInt8] {
        let reply = try await exchangeT1(
            SonyButtons.getPresets(type: buttonInquiredType),
            expect: .reply(table: SonyTable1.frameType, opcode: 0xF7, sub: buttonInquiredType)
        )
        guard let presets = SonyButtons.parseAssignedPresets(reply) else { throw DriverError.malformedResponse("button presets") }
        cachedButtonPresetBytes = presets
        return presets
    }

    private func applyButtonPreset(keyID: String, presetID: String) async throws {
        if keyID == SonyButtons.ncAmbToggleKeyID {
            guard let wanted = SonyButtons.ncAmbToggleByte(for: presetID),
                  let cmd = SonyButtons.setNcAmbToggle(wanted) else {
                throw DriverError.unsupportedCommand("NC/AMB cycle preset \(presetID)")
            }
            _ = try await exchangeT1(cmd, expect: .ack)
            let after = try await confirm({
                let reply = try await self.exchangeT1(
                    SonyButtons.getNcAmbToggle,
                    expect: .reply(table: SonyTable1.frameType, opcode: 0x67, sub: SonyButtons.typeNcAmbToggle)
                )
                guard let parsed = SonyButtons.parseNcAmbToggle(reply) else { throw DriverError.malformedResponse("NC/AMB button") }
                return parsed
            }, until: { $0 == wanted })
            guard after == wanted else {
                throw DriverError.deviceRejected("the headset did not update the NC/AMB button cycle")
            }
            cachedNcAmbToggleByte = after
            return
        }

        guard let keyIndex = cachedButtonKeys.firstIndex(where: { $0.keyID == keyID }) else {
            throw DriverError.unsupportedCommand("button key \(keyID)")
        }
        let keyCap = cachedButtonKeys[keyIndex]
        guard let wantedByte = SonyButtons.presetByte(for: presetID),
              keyCap.presets.contains(where: { $0.presetByte == wantedByte }) else {
            throw DriverError.unsupportedCommand("preset \(presetID) not allowed on \(keyID)")
        }

        // Always read current assignments and send ALL keys in capability order.
        var allPresets = (try? await readButtonPresets()) ?? cachedButtonPresetBytes
        if allPresets.count != cachedButtonKeys.count {
            allPresets = cachedButtonKeys.map(\.defaultPresetByte)
        }
        allPresets[keyIndex] = wantedByte

        _ = try await exchangeT1(SonyButtons.setPresets(allPresets, type: buttonInquiredType), expect: .ack)
        let after = try await confirm({ try await self.readButtonPresets() }, until: { $0.indices.contains(keyIndex) && $0[keyIndex] == wantedByte })
        guard after.indices.contains(keyIndex), after[keyIndex] == wantedByte else {
            throw DriverError.deviceRejected("the headset did not apply preset \(presetID) to \(keyID)")
        }
    }

    private func applyCustomGestureBinding(_ binding: ButtonBinding) async throws {
        guard let keyIndex = cachedButtonKeys.firstIndex(where: {
            SonyButtons.mapSide($0.keyByte) == binding.side && SonyButtons.mapInput($0.hwTypeByte) == binding.input
        }) else {
            throw DriverError.unsupportedCommand("button key for \(binding.side.rawValue)")
        }
        let currentPreset = cachedButtonPresetBytes.indices.contains(keyIndex) ? cachedButtonPresetBytes[keyIndex] : cachedButtonKeys[keyIndex].defaultPresetByte
        guard SonyButtons.isCustomPreset(currentPreset),
              let presetSpec = cachedButtonKeys[keyIndex].presets.first(where: { $0.presetByte == currentPreset }),
              let actByte = SonyButtons.actionByte(for: binding.gesture),
              let customSpec = presetSpec.customActions.first(where: { $0.actionByte == actByte }),
              let fnByte = SonyButtons.functionByte(for: binding.action),
              customSpec.allowedFunctionBytes.contains(fnByte) else {
            throw DriverError.unsupportedCommand("custom gesture override not allowed")
        }

        var overrides = cachedButtonCustomOverrides
        while overrides.count < cachedButtonKeys.count {
            let idx = overrides.count
            overrides.append(SonyButtons.CustomGestureOverride(presetByte: cachedButtonKeys[idx].defaultPresetByte, actions: []))
        }
        var pairs = overrides[keyIndex].actions
        if let pIdx = pairs.firstIndex(where: { $0.actionByte == actByte }) {
            pairs[pIdx] = (actByte, fnByte)
        } else {
            pairs.append((actByte, fnByte))
        }
        overrides[keyIndex] = SonyButtons.CustomGestureOverride(presetByte: currentPreset, actions: pairs)

        _ = try await exchangeT1(SonyButtons.setCustomActions(overrides, type: buttonInquiredType), expect: .ack)
        let after = try await confirm({
            let reply = try await self.exchangeT1(SonyButtons.getCustomActions(type: self.buttonInquiredType), expect: .reply(table: SonyTable1.frameType, opcode: 0xFB, sub: self.buttonInquiredType))
            guard let parsed = SonyButtons.parseCustomActions(reply) else { throw DriverError.malformedResponse("custom gestures") }
            self.cachedButtonCustomOverrides = parsed
            return parsed
        }, until: { list in
            list.indices.contains(keyIndex) && list[keyIndex].actions.contains { $0.actionByte == actByte && $0.functionByte == fnByte }
        })
        guard after.indices.contains(keyIndex),
              after[keyIndex].actions.contains(where: { $0.actionByte == actByte && $0.functionByte == fnByte }) else {
            throw DriverError.deviceRejected("the headset did not keep custom gesture assignment")
        }
    }

    private func applyResetButton(side: ControlSide, input: ControlInput, gesture: ControlGesture) async throws {
        if side == .headset, input == .button, cachedNcAmbToggleByte != nil {
            try await applyButtonPreset(keyID: SonyButtons.ncAmbToggleKeyID, presetID: "nc_asm_off")
            return
        }
        guard let keyIndex = cachedButtonKeys.firstIndex(where: {
            SonyButtons.mapSide($0.keyByte) == side && SonyButtons.mapInput($0.hwTypeByte) == input
        }) else {
            throw DriverError.unsupportedCommand("button reset")
        }
        let keyCap = cachedButtonKeys[keyIndex]
        let currentPreset = cachedButtonPresetBytes.indices.contains(keyIndex) ? cachedButtonPresetBytes[keyIndex] : keyCap.defaultPresetByte
        if SonyButtons.isCustomPreset(currentPreset),
           let presetSpec = keyCap.presets.first(where: { $0.presetByte == currentPreset }),
           let actByte = SonyButtons.actionByte(for: gesture),
           let customSpec = presetSpec.customActions.first(where: { $0.actionByte == actByte }) {
            let defaultBinding = ButtonBinding(side: side, input: input, gesture: gesture, action: SonyButtons.mapAction(customSpec.defaultFunctionByte))
            try await applyCustomGestureBinding(defaultBinding)
        } else {
            try await applyButtonPreset(keyID: keyCap.keyID, presetID: SonyButtons.presetIdentifier(for: keyCap.defaultPresetByte))
        }
    }

    // MARK: - Multipoint (Table 2 `0x0E` + Table 1 General Setting)

    func readMultipointList() async throws -> [MultipointDevice] {
        let reply = try await exchangeT2(
            SonyMultipoint.getDeviceList(type: multipointInquiredType),
            expect: .reply(table: SonyTable2.frameType, opcode: 0x37, sub: multipointInquiredType)
        )
        guard let parsed = SonyMultipoint.parseDeviceList(reply) else { throw DriverError.malformedResponse("multipoint list") }
        cachedMultipointDevices = parsed.devices
        return parsed.devices
    }

    private func applyMultipointEnabled(_ enabled: Bool) async throws {
        guard let slot = multipointGeneralSettingSlot else {
            throw DriverError.unsupportedCommand("multipoint on/off toggle")
        }
        _ = try await exchangeT1(SonyMultipoint.setGeneralSettingBool(slot: slot, enabled: enabled), expect: .ack)
        let after = try await confirm({
            let reply = try await self.exchangeT1(SonyMultipoint.getGeneralSetting(slot: slot), expect: .reply(table: SonyTable1.frameType, opcode: 0xD7, sub: slot))
            guard let parsed = SonyMultipoint.parseGeneralSettingBool(reply) else { throw DriverError.malformedResponse("general setting") }
            return parsed.enabled
        }, until: { $0 == enabled })
        guard after == enabled else {
            throw DriverError.deviceRejected("the headset did not change multipoint state")
        }
        cachedMultipointEnabled = enabled
    }

    private func applyMultipointAction(_ action: MultipointAction, deviceID: String) async throws {
        let cmd: SonyCommand<SonyTable2>?
        switch action {
        case .connect:
            cmd = SonyMultipoint.setConnectivity(type: multipointInquiredType, action: .connect, macAddress: deviceID)
        case .disconnect:
            cmd = SonyMultipoint.setConnectivity(type: multipointInquiredType, action: .disconnect, macAddress: deviceID)
        case .forget:
            cmd = SonyMultipoint.setConnectivity(type: multipointInquiredType, action: .unpair, macAddress: deviceID)
        case .switchSource:
            cmd = SonyMultipoint.switchSource(macAddress: deviceID)
        }
        guard let command = cmd else { throw DriverError.unsupportedCommand("invalid MAC address for multipoint") }
        _ = try await exchangeT2(command, expect: .ack)

        let normalized = deviceID.replacingOccurrences(of: "-", with: ":").uppercased()
        let after = try await confirm({ try await self.readMultipointList() }, until: { devices in
            switch action {
            case .connect: return devices.first { $0.id == normalized }?.connected == true
            case .disconnect: return devices.first { $0.id == normalized }?.connected == false
            case .forget: return !devices.contains { $0.id == normalized }
            case .switchSource: return devices.first { $0.id == normalized }?.isCurrentSource == true
            }
        })
        let ok: Bool = switch action {
        case .connect: after.first { $0.id == normalized }?.connected == true
        case .disconnect: after.first { $0.id == normalized }?.connected == false
        case .forget: !after.contains { $0.id == normalized }
        case .switchSource: after.first { $0.id == normalized }?.isCurrentSource == true
        }
        guard ok else {
            throw DriverError.deviceRejected("multipoint \(action.rawValue) did not take effect")
        }
    }

    // MARK: - System, Audio & Safe Listening

    private func applySpeakToChat(_ enabled: Bool) async throws {
        _ = try await exchangeT1(SonySystemAndAudio.setSpeakToChat(type: speakToChatType, enabled: enabled), expect: .ack)
        let after = try await confirm({
            let reply = try await self.exchangeT1(SonySystemAndAudio.getSpeakToChat(type: self.speakToChatType), expect: .reply(table: SonyTable1.frameType, opcode: 0xF7, sub: self.speakToChatType))
            guard let val = SonySystemAndAudio.parseSpeakToChat(reply) else { throw DriverError.malformedResponse("speak-to-chat") }
            return val
        }, until: { $0 == enabled })
        guard after == enabled else { throw DriverError.deviceRejected("speak-to-chat rejected") }
        cachedSpeakToChat = enabled
    }

    private func applyAutoPowerOff(minutes: Int?) async throws {
        guard let cmd = SonySystemAndAudio.setAutoPowerOff(type: autoPowerOffType, minutes: minutes, lastSelectedByte: cachedAutoPowerOffLastByte) else {
            throw DriverError.unsupportedCommand("auto power-off interval \(String(describing: minutes))")
        }
        _ = try await exchangeT1(cmd, expect: .ack)
        let after = try await confirm({
            let reply = try await self.exchangeT1(SonySystemAndAudio.getAutoPowerOff(type: self.autoPowerOffType), expect: .reply(table: SonyTable1.frameType, opcode: 0x27, sub: self.autoPowerOffType))
            guard let parsed = SonySystemAndAudio.parseAutoPowerOff(reply) else { throw DriverError.malformedResponse("auto power-off") }
            return parsed
        }, until: { $0.minutes == minutes })
        guard after.minutes == minutes else { throw DriverError.deviceRejected("auto power-off rejected") }
        cachedAutoPowerOffMinutes = after.minutes
        cachedAutoPowerOffLastByte = after.lastSelectedByte
    }

    private func applyCodecPriority(_ prioritizeQuality: Bool) async throws {
        _ = try await exchangeT1(SonySystemAndAudio.setConnectionPriority(prioritizeQuality: prioritizeQuality), expect: .ack)
        let after = try await confirm({
            let reply = try await self.exchangeT1(SonySystemAndAudio.getConnectionPriority, expect: .reply(table: SonyTable1.frameType, opcode: 0xE7, sub: 0x00))
            guard let val = SonySystemAndAudio.parseConnectionPriority(reply) else { throw DriverError.malformedResponse("connection priority") }
            return val
        }, until: { $0 == prioritizeQuality })
        guard after == prioritizeQuality else { throw DriverError.deviceRejected("connection priority rejected") }
        cachedPrioritizeQuality = prioritizeQuality
    }

    private func applyUpscaling(_ enabled: Bool) async throws {
        _ = try await exchangeT1(SonySystemAndAudio.setUpscaling(enabled: enabled), expect: .ack)
        let after = try await confirm({
            let reply = try await self.exchangeT1(SonySystemAndAudio.getUpscaling, expect: .reply(table: SonyTable1.frameType, opcode: 0xE7, sub: 0x01))
            guard let val = SonySystemAndAudio.parseUpscaling(reply) else { throw DriverError.malformedResponse("upscaling") }
            return val
        }, until: { $0 == enabled })
        guard after == enabled else { throw DriverError.deviceRejected("DSEE upscaling rejected") }
        cachedUpscaling = enabled
    }

    private func applySafeListening(enabled: Bool, level: Int?) async throws {
        _ = try await exchangeT2(SonySystemAndAudio.setMaxVolumeLimitEnabled(enabled), expect: .ack)
        let afterEnabled = try await confirm({
            let reply = try await self.exchangeT2(SonySystemAndAudio.getMaxVolumeLimitStatus(), expect: .reply(table: SonyTable2.frameType, opcode: 0x53, sub: SonySystemAndAudio.safeListeningMaxVolType))
            guard let val = SonySystemAndAudio.parseMaxVolumeLimitEnabled(reply) else { throw DriverError.malformedResponse("safe listening toggle") }
            return val
        }, until: { $0 == enabled })
        guard afterEnabled == enabled else { throw DriverError.deviceRejected("safe listening toggle rejected") }

        var confirmedLevel = cachedSafeListening?.limitDb
        if let level {
            let clamped = min(max(level, 0), 4)
            _ = try await exchangeT2(SonySystemAndAudio.setMaxVolumeLimitLevel(clamped), expect: .ack)
            let afterLevel = try await confirm({
                let reply = try await self.exchangeT2(SonySystemAndAudio.getMaxVolumeLimitLevel(), expect: .reply(table: SonyTable2.frameType, opcode: 0x57, sub: SonySystemAndAudio.safeListeningMaxVolType))
                guard let val = SonySystemAndAudio.parseMaxVolumeLimitLevel(reply) else { throw DriverError.malformedResponse("safe listening level") }
                return val
            }, until: { $0 == clamped })
            guard afterLevel == clamped else { throw DriverError.deviceRejected("safe listening level rejected") }
            confirmedLevel = afterLevel
        }

        cachedSafeListening = SafeListeningState(
            limitEnabled: afterEnabled,
            limitDb: confirmedLevel,
            currentExposureDb: cachedSafeListening?.currentExposureDb
        )
    }
}
