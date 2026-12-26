package dev.anypods.core.sony

import dev.anypods.core.*
import dev.anypods.core.HeadphoneFeature.*

/** Writes. Every one is read back until the headset agrees: it acknowledges things it then does not do. */
internal class SonyCommands(private val driver: SonyDriver) {
    private val state = driver.state

    fun perform(command: HeadphoneCommand) {
        val caps = driver.capabilities
        fun need(feature: HeadphoneFeature, what: String) { if (!caps.has(feature)) throw DriverError.UnsupportedCommand(what) }
        when (command) {
            is HeadphoneCommand.SetNoiseMode -> {
                if (command.mode !in caps.noiseModes) throw DriverError.UnsupportedCommand("${command.mode}")
                setNoise(command.mode, state.ambientLevel, state.voiceFocus)
            }
            is HeadphoneCommand.SetNoiseState -> {
                need(noiseControl, "noise control")
                val wanted = command.state
                if (wanted.primaryMode !in caps.noiseModes) throw DriverError.UnsupportedCommand("${wanted.primaryMode}")
                val ambient = wanted as? NoiseControlState.Transparency
                setNoise(wanted.primaryMode, ambient?.level ?: state.ambientLevel, ambient?.voiceFocus ?: state.voiceFocus)
            }
            is HeadphoneCommand.SetAmbientLevel -> { need(noiseControl, "noise control"); setNoise(NoiseControlMode.transparency, command.level, state.voiceFocus) }
            is HeadphoneCommand.SetVoiceFocus -> { need(noiseControl, "noise control"); setNoise(NoiseControlMode.transparency, state.ambientLevel, command.on) }
            is HeadphoneCommand.SetEqualizerPreset -> { need(equalizerPresets, "equalizer"); setPreset(command.id) }
            is HeadphoneCommand.SetEqualizerBands -> { need(customEqualizer, "custom equalizer"); setBands(command.gains) }
            is HeadphoneCommand.SetUltMode -> { need(ultMode, "ULT mode"); setUlt(command.mode) }
            is HeadphoneCommand.SetButtonSoundEffect -> { need(buttonSoundEffects, "ULT button"); setUltButton(command.id, command.on) }
            is HeadphoneCommand.SetButtonPreset -> { need(gestureConfiguration, "button preset"); setKeyPreset(command.keyID, command.presetID) }
            is HeadphoneCommand.SetButtonBinding -> { need(gestureConfiguration, "button gesture"); setGesture(command.binding) }
            is HeadphoneCommand.ResetButtonBinding -> { need(gestureConfiguration, "reset button"); reset(command) }
            is HeadphoneCommand.SetMultipointEnabled -> { need(multipoint, "multipoint toggle"); setMultipoint(command.on) }
            is HeadphoneCommand.Multipoint -> { need(multipoint, "multipoint"); setDevice(command) }
            is HeadphoneCommand.SetSpeakToChat -> { need(speakToChat, "Speak-to-Chat"); setSpeakToChat(command.on) }
            is HeadphoneCommand.SetAutomaticPowerOff -> { need(automaticPowerOff, "auto power-off"); setAutoOff(command.minutes) }
            is HeadphoneCommand.SetCodecPriority -> {
                need(codecPriority, "connection priority")
                driver.tell(SonySystem.setPriority(command.prioritizeQuality))
                state.quality = agree("connection priority", command.prioritizeQuality) { SonySystem.priority(driver.ask(SonySystem.getPriority, 0xE7, 0)) }
            }
            is HeadphoneCommand.SetUpscaling -> {
                need(upscaling, "DSEE upscaling")
                driver.tell(SonySystem.setUpscaling(command.on))
                state.upscaling = agree("DSEE upscaling", command.on) { SonySystem.upscaling(driver.ask(SonySystem.getUpscaling, 0xE7, 1)) }
            }
            is HeadphoneCommand.SetSafeListeningLimit -> { need(safeListening, "volume limit"); setLimit(command.on, command.limit) }
            else -> throw DriverError.UnsupportedCommand("$command")
        }
    }

    /** Reads until [ok], for about 1.5 s. The last answer decides. */
    private fun <T> confirm(what: String, ok: (T) -> Boolean, read: () -> T?): T {
        fun now() = read() ?: throw DriverError.MalformedResponse(what)
        var latest = now()
        for (attempt in 0 until 12) {
            if (ok(latest)) return latest
            Thread.sleep(if (attempt == 0) 50 else 120)
            latest = now()
        }
        if (!ok(latest)) throw DriverError.DeviceRejected("$what did not change")
        return latest
    }

    private fun <T> agree(what: String, wanted: T, read: () -> T?): T = confirm(what, { it == wanted }, read)

    private fun setNoise(mode: NoiseControlMode, level: Int, voice: Boolean) {
        val ambient = mode == NoiseControlMode.transparency
        val wanted = SonySound.Noise(mode, level.coerceIn(SonySound.ambientLevels), ambient && voice)
        driver.tell(SonySound.setNoise(mode, wanted.level, wanted.voiceFocus))
        val now = confirm("noise control", { it.mode == mode && (!ambient || it == wanted) }) {
            SonySound.noise(driver.ask(SonySound.getNoise, 0x67, SonySound.NOISE))
        }
        state.noise = now
        if (now.level > 0) state.ambientLevel = now.level
        if (ambient) { state.ambientLevel = wanted.level; state.voiceFocus = wanted.voiceFocus }
    }

    private fun setPreset(id: String) {
        val byte = state.eqCapability?.presets?.firstOrNull { SonySound.presetID(it.byte) == id }?.byte
            ?: SonySound.presets.firstOrNull { it.id == id }?.byte ?: throw DriverError.UnsupportedCommand("preset $id")
        if (byte == state.customPreset) return setBands((state.equalizer ?: driver.readEqualizer()).bands.map { it.toDouble() })
        driver.tell(SonySound.setPreset(byte, ultNow()))
        confirm("equalizer", { it.preset == id }) { driver.readEqualizer() }
    }

    /** The ULT mode travels in the same command as the equalizer, so it has to be sent back as it is. */
    private fun ultNow() = if (state.eqViaUlt) driver.readUlt().mode else null

    private fun setBands(values: List<Double>) {
        val byte = state.customPreset
        val gains = List(state.bandCount) { roundAway(values.getOrElse(it) { 0.0 }).coerceIn(-state.gainLimit, state.gainLimit) }
        driver.tell(SonySound.setCustom(byte, ultNow(), gains, state.bandCount, state.levelSteps))
        confirm("custom equalizer", { it.preset == SonySound.presetID(byte) && it.bands.take(gains.size) == gains }) { driver.readEqualizer() }
    }

    private fun setUlt(mode: UltMode) {
        val now = driver.readUlt()
        // A fixed preset is sent without bands. A custom one has to carry them, or the headset forgets them.
        val bands = if (now.preset == state.customPreset) now.rawBands else emptyList()
        driver.tell(SonyCommand.t1(0x58, SonySound.WITH_ULT, now.preset, mode.ordinal, bands.size, *bands.toIntArray()))
        confirm("ULT mode", { it.mode == mode }) { driver.readUlt() }
    }

    private fun setUltButton(id: String, on: Boolean) {
        val slots = driver.readUltButton().map { if (it.id == id) it.copy(enabled = on) else it }
        if (slots.none { it.id == id }) throw DriverError.UnsupportedCommand("sound effect $id")
        val least = maxOf(1, state.ultButtonMinimum)
        if (slots.count { it.enabled } < least) throw DriverError.UnsupportedCommand("the ULT button needs at least $least effect")
        driver.tell(SonySound.setUltButton(slots))
        confirm("ULT button", { now -> now.any { it.id == id && it.enabled == on } }) { driver.readUltButton() }
    }

    // Buttons

    private fun readKeyPresets(): List<Int>? =
        SonyButtons.assigned(driver.ask(SonyButtons.getPresets(state.buttonType), 0xF7, state.buttonType))?.also { state.keyPresets = it }

    private fun setKeyPreset(keyID: String, presetID: String) {
        if (keyID == SonyButtons.CYCLE_KEY) {
            val wanted = SonyButtons.cycleByte(presetID) ?: throw DriverError.UnsupportedCommand("button cycle $presetID")
            driver.tell(SonyButtons.setCycle(wanted))
            state.cycle = agree("NC/AMB button", wanted) { SonyButtons.cycle(driver.ask(SonyButtons.getCycle, 0x67, SonyButtons.CYCLE)) }
            return
        }
        val index = state.keys.indexOfFirst { it.keyID == keyID }
        val wanted = SonyButtons.presetByte(presetID)
        if (index < 0 || state.keys[index].presets.none { it.byte == wanted }) throw DriverError.UnsupportedCommand("preset $presetID on $keyID")
        // All keys travel in one command, in the headset's order.
        val current = try { readKeyPresets() } catch (_: DriverError) { null } ?: state.keyPresets
        val all = (if (current.size == state.keys.size) current else state.keys.map { it.defaultPreset }).toMutableList()
        all[index] = wanted!!
        driver.tell(SonyButtons.setPresets(state.buttonType, all))
        confirm("button preset", { it.getOrNull(index) == wanted }) { readKeyPresets() }
    }

    private fun currentPreset(index: Int) = state.keyPresets.getOrElse(index) { state.keys[index].defaultPreset }

    private fun keyIndex(side: ControlSide, input: ControlInput) =
        state.keys.indexOfFirst { it.side == side && it.input == input }.also { if (it < 0) throw DriverError.UnsupportedCommand("button on $side") }

    private fun setGesture(binding: ButtonBinding) {
        val index = keyIndex(binding.side, binding.input)
        val preset = currentPreset(index)
        val gesture = SonyButtons.gestureByte(binding.gesture)
        val function = SonyButtons.functionByte(binding.action)
        val allowed = state.keys[index].presets.firstOrNull { it.byte == preset && SonyButtons.isCustom(preset) }
            ?.custom?.firstOrNull { it.gesture == gesture }?.allowed.orEmpty()
        if (gesture == null || function == null || function !in allowed) throw DriverError.UnsupportedCommand("this gesture with this action")
        val wanted = SonyButtons.Assignment(gesture, function)
        val all = List(state.keys.size) { state.overrides.getOrNull(it) ?: SonyButtons.Override(state.keys[it].defaultPreset, emptyList()) }.toMutableList()
        val own = all[index].actions
        all[index] = SonyButtons.Override(preset, if (own.any { it.gesture == gesture }) own.map { if (it.gesture == gesture) wanted else it } else own + wanted)
        driver.tell(SonyButtons.setOverrides(state.buttonType, all))
        confirm("button gesture", { now -> now.getOrNull(index)?.actions?.contains(wanted) == true }) {
            SonyButtons.overrides(driver.ask(SonyButtons.getOverrides(state.buttonType), 0xFB, state.buttonType))?.also { state.overrides = it }
        }
    }

    private fun reset(command: HeadphoneCommand.ResetButtonBinding) {
        if (command.side == ControlSide.headset && command.input == ControlInput.button && state.cycle != null) return setKeyPreset(SonyButtons.CYCLE_KEY, "nc_asm_off")
        val index = keyIndex(command.side, command.input)
        val key = state.keys[index]
        val preset = currentPreset(index)
        val own = key.presets.firstOrNull { it.byte == preset && SonyButtons.isCustom(preset) }
            ?.custom?.firstOrNull { it.gesture == SonyButtons.gestureByte(command.gesture) }
        if (own != null) setGesture(ButtonBinding(command.side, command.input, command.gesture, SonyButtons.action(own.default)))
        else setKeyPreset(key.keyID, SonyButtons.presetID(key.defaultPreset))
    }

    // Settings

    private fun setMultipoint(on: Boolean) {
        val slot = state.multipointSlot ?: throw DriverError.UnsupportedCommand("multipoint on/off toggle")
        driver.tell(SonySystem.setSetting(slot, on))
        state.multipointOn = agree("multipoint", on) { SonySystem.setting(driver.ask(SonySystem.getSetting(slot), 0xD7, slot))?.on }
    }

    private fun setDevice(command: HeadphoneCommand.Multipoint) {
        val type = state.multipointType
        val wire = when (command.action) {
            MultipointAction.connect -> SonySystem.setDevice(type, 1, command.deviceID)
            MultipointAction.disconnect -> SonySystem.setDevice(type, 0, command.deviceID)
            MultipointAction.forget -> SonySystem.setDevice(type, 2, command.deviceID)
            MultipointAction.switchSource -> SonySystem.switchSource(command.deviceID)
        }
        driver.tell(wire ?: throw DriverError.UnsupportedCommand("invalid address for multipoint"))
        val address = command.deviceID.replace("-", ":").uppercase()
        confirm("multipoint ${command.action}", { devices ->
            val device = devices.firstOrNull { it.id == address }
            when (command.action) {
                MultipointAction.connect -> device?.connected == true
                MultipointAction.disconnect -> device?.connected == false
                MultipointAction.forget -> device == null
                MultipointAction.switchSource -> device?.isCurrentSource == true
            }
        }) { driver.readDevices() }
    }

    private fun setSpeakToChat(on: Boolean) {
        val type = state.speakType
        driver.tell(SonySystem.setSpeakToChat(type, on))
        state.speakToChat = agree("Speak-to-Chat", on) { SonySystem.speakToChat(driver.ask(SonySystem.getSpeakToChat(type), 0xF7, type)) }
    }

    private fun setAutoOff(minutes: Int?) {
        val type = state.autoOffType
        val command = SonySystem.setAutoOff(type, minutes, state.autoOff?.lastByte ?: 0) ?: throw DriverError.UnsupportedCommand("auto power-off after $minutes min")
        driver.tell(command)
        state.autoOff = confirm("auto power-off", { it.minutes == minutes }) { SonySystem.autoOff(driver.ask(SonySystem.getAutoOff(type), 0x27, type)) }
    }

    private fun setLimit(on: Boolean, level: Int?) {
        driver.tell(SonySystem.setLimitOn(on))
        agree("volume limit", on) { SonySystem.limitOn(driver.ask(SonySystem.getLimitOn, 0x53, SonySystem.LIMIT)) }
        val wanted = level?.coerceIn(0, 4)
        if (wanted != null) {
            driver.tell(SonySystem.setLimitLevel(wanted))
            agree("volume limit level", wanted) { SonySystem.limitLevel(driver.ask(SonySystem.getLimitLevel, 0x57, SonySystem.LIMIT)) }
        }
        state.limit = SafeListeningState(on, wanted ?: state.limit?.limitDb)
    }
}
