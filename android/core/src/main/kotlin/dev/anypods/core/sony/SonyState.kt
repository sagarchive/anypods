package dev.anypods.core.sony

import dev.anypods.core.*

/** What the headset has said so far: by replies, by confirmed writes and by its own announcements. */
internal class SonyState {
    enum class Heard { changed, unreadable, nothing }

    @Volatile var battery: BatterySnapshot? = null
    @Volatile var noise: SonySound.Noise? = null
    @Volatile var ambientLevel = 10
    @Volatile var voiceFocus = false
    @Volatile var equalizer: EqualizerState? = null
    @Volatile var eqCapability: SonySound.Capability? = null
    @Volatile var eqViaUlt = false
    @Volatile var ult: SonySound.Ult? = null
    @Volatile var ultButton: List<SoundEffectSlot>? = null
    var ultButtonMinimum = 1
    var buttonType = SonyButtons.STANDARD
    var keys = emptyList<SonyButtons.Key>()
    @Volatile var keyPresets = emptyList<Int>()
    @Volatile var overrides = emptyList<SonyButtons.Override>()
    @Volatile var cycle: Int? = null
    var multipointType = SonySystem.CLASSIC_COD
    var multipointSlot: Int? = null
    @Volatile var multipointOn = true
    var maxConnected: Int? = null
    @Volatile var devices = emptyList<MultipointDevice>()
    @Volatile var wearing: WearStatus? = null
    var speakType = 0x02
    @Volatile var speakToChat: Boolean? = null
    var autoOffType = SonySystem.AUTO_OFF_TIMER
    @Volatile var autoOff: SonySystem.AutoOff? = null
    @Volatile var quality: Boolean? = null
    @Volatile var upscaling: Boolean? = null
    @Volatile var limit: SafeListeningState? = null
    var firmware: String? = null

    val levelSteps get() = eqCapability?.levelSteps ?: 21
    val bandCount get() = eqCapability?.bandCount ?: SonySound.defaultBands.size
    val gainLimit get() = maxOf(0, (levelSteps - 1) / 2)
    val customPreset get() = eqCapability?.customPreset ?: SonySound.CUSTOM

    fun note(now: SonySound.Noise) {
        noise = now
        if (now.level > 0) ambientLevel = now.level
        if (now.mode == NoiseControlMode.transparency) voiceFocus = now.voiceFocus
    }

    /** A fixed preset can come without its bands; the last ones known are better than none. */
    fun keepBands(now: EqualizerState) = if (now.bands.isEmpty()) now.copy(bands = equalizer?.bands.orEmpty()) else now

    fun note(table: Int, p: IntArray): Heard {
        val heard = when (table) {
            SonyFrame.TABLE1 -> noteTable1(p)
            SonyFrame.TABLE2 -> noteTable2(p)
            else -> null
        }
        if (heard != null) return Heard.changed
        val stale = table == SonyFrame.TABLE1 && (p[0] == 0x69 || p[0] == 0x67 ||
            p[0] == 0x59 && p.getOrNull(1) in listOf(SonySound.PLAIN, SonySound.WITH_ULT, SonySound.ULT_BUTTON))
        return if (stale) Heard.unreadable else Heard.nothing
    }

    /** Null when the announcement changed nothing here. */
    private fun noteTable1(p: IntArray): Unit? = when (p[0]) {
        0x25, 0x23 -> SonySystem.battery(p, battery)?.let { battery = it }
        0x69, 0x67 -> SonyButtons.cycle(p)?.let { cycle = it } ?: SonySound.noise(p)?.let(::note)
        0x59 -> when {
            eqViaUlt && p.getOrNull(1) == SonySound.WITH_ULT -> SonySound.ult(p)?.let { ult = it; equalizer = keepBands(it.equalizer(levelSteps)) }
            !eqViaUlt && p.getOrNull(1) == SonySound.PLAIN -> SonySound.plain(p, levelSteps)?.let { equalizer = it }
            else -> SonySound.ultButton(p)?.let { ultButton = it }
        }
        0xF9 -> SonyButtons.assigned(p)?.let { keyPresets = it } ?: SonySystem.speakToChat(p)?.let { speakToChat = it }
        0xFD -> SonyButtons.overrides(p)?.let { overrides = it }
        0xD9 -> SonySystem.setting(p)?.takeIf { it.slot == multipointSlot }?.let { multipointOn = it.on }
        0xE9 -> SonySystem.priority(p)?.let { quality = it } ?: SonySystem.upscaling(p)?.let { upscaling = it }
        0x29 -> SonySystem.autoOff(p)?.let { autoOff = it }
        else -> null
    }

    private fun noteTable2(p: IntArray): Unit? = when (p[0]) {
        0xF5 -> SonySystem.wearing(p)?.let { wearing = it }
        0x39 -> SonySystem.devices(p)?.let { devices = it }
        0x55 -> SonySystem.limitOn(p)?.let { limit = SafeListeningState(it, limit?.limitDb) }
        0x59 -> SonySystem.limitLevel(p)?.let { limit = SafeListeningState(limit?.limitEnabled ?: true, it) }
        else -> null
    }

    fun snapshot(identity: DeviceIdentity, connected: Boolean, caps: HeadphoneCapabilities?): HeadphoneSnapshot {
        val n = noise
        val presets = LinkedHashMap<String, String>()
        if (keyPresets.size == keys.size) keys.zip(keyPresets) { key, preset -> presets[key.keyID] = SonyButtons.presetID(preset) }
        cycle?.let { presets[SonyButtons.CYCLE_KEY] = SonyButtons.cycleID(it) }
        val bindings = keys.zip(overrides).flatMap { (key, own) ->
            own.actions.map { ButtonBinding(key.side, key.input, SonyButtons.gesture(it.gesture), SonyButtons.action(it.function)) }
        }
        return HeadphoneSnapshot(
            identity, connected, battery, noiseMode = n?.mode,
            noiseState = n?.let { NoiseControlState.from(it.mode, it.level.takeIf { _ -> n.mode == NoiseControlMode.transparency }, it.voiceFocus) },
            equalizer = equalizer, ultMode = ult?.mode, ultButton = ultButton,
            buttonBindings = bindings.ifEmpty { null }, buttonPresets = presets.ifEmpty { null },
            multipoint = if (caps?.has(HeadphoneFeature.multipoint) == true) MultipointState(multipointOn, maxConnected, devices) else null,
            wearStatus = wearing, autoPowerOffMinutes = autoOff?.minutes, speakToChat = speakToChat, safeListening = limit,
            codecInfo = quality?.let { CodecInfo(if (it) "LDAC / Quality" else "Stable Connection", it) },
            upscalingEnabled = upscaling, firmwareVersion = firmware,
        )
    }
}
