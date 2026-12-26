package dev.anypods.core.sony

import dev.anypods.core.*
import dev.anypods.core.HeadphoneFeature.*
import dev.anypods.core.sony.SonySystem.Fn

/** Sony headphones on the MDR v2 protocol. Mirrors SonyMDRDriver.swift. Commands are in SonyCommands.kt. */
class SonyDriver(
    private val onChange: (HeadphoneSnapshot) -> Unit,
    private val trace: ((String) -> Unit)? = null,
    private val timeoutMs: Long = 3000,
) : HeadphoneDriver {
    @Volatile private var link: SonyLink? = null
    @Volatile private var identity: DeviceIdentity? = null
    @Volatile private var known: HeadphoneCapabilities? = null
    private var functions1 = emptySet<Int>()
    private var functions2 = emptySet<Int>()
    @Volatile internal var lastFullRead = 0L
    internal val state = SonyState()

    override val capabilities get() = known ?: throw DriverError.NotConnected()

    override fun connect(identity: DeviceIdentity, transport: ByteTransport) {
        this.identity = identity
        val open = SonyLink(transport, trace, ::announced, ::dropped)
        link = open
        open.open()
        try {
            handshake()
        } catch (e: Exception) {
            disconnect()
            throw e
        }
    }

    override fun disconnect() {
        val open = link
        link = null
        known = null
        open?.close()
    }

    private fun dropped() {
        if (link == null) return
        link = null
        known = null
        identity?.let { onChange(HeadphoneSnapshot(it, connected = false)) }
    }

    // The wire

    internal fun ask(command: SonyCommand, opcode: Int, sub: Int?, timeout: Long = timeoutMs): IntArray =
        (link ?: throw DriverError.NotConnected()).ask(command, opcode, sub, timeout)

    internal fun tell(command: SonyCommand) = (link ?: throw DriverError.NotConnected()).tell(command, timeoutMs)

    /** `null` when the headset does not answer or the answer makes no sense: then the feature is not offered. */
    private fun <T> maybe(command: SonyCommand, opcode: Int, sub: Int?, quick: Boolean = false, parse: (IntArray) -> T?): T? = try {
        parse(ask(command, opcode, sub, if (quick) QUICK_MS else timeoutMs))
    } catch (_: DriverError) { null }

    // Connecting: only what decides which controls exist. Every command costs one round trip.

    private fun handshake() {
        val info = SonySystem.protocolInfo(ask(SonyCommand.t1(0, 0), 0x01, null))
        functions1 = maybe(SonyCommand.t1(6, 0), 0x07, 0, quick = true, SonySystem::functions).orEmpty()
        functions2 = if (info?.hasTable2 == false) emptySet() else maybe(SonyCommand.t2(6, 0), 0x07, 0, quick = true, SonySystem::functions).orEmpty()
        known = essentials()
        lastFullRead = System.nanoTime()
    }

    private fun essentials(): HeadphoneCapabilities {
        val features = LinkedHashSet<HeadphoneFeature>()
        for ((type, function, feature) in batteryParts) {
            if (function !in functions1) continue
            state.battery = maybe(SonySystem.getBattery(type), 0x23, type) { SonySystem.battery(it, state.battery) } ?: continue
            features += feature
            if (type == 1) features += battery
        }
        var caps = HeadphoneCapabilities()
        if (functions1.any { it in Fn.noise }) maybe(SonySound.getNoise, 0x67, SonySound.NOISE, parse = SonySound::noise)?.let {
            state.note(it)
            features += listOf(noiseControl, transparency, ambientLevel, ambientVoiceFocus)
            caps = caps.copy(noiseModes = modes, ambientLevelRange = SonySound.ambientLevels)
        }
        if (Fn.PRESET_EQ_ULT in functions1) {
            state.eqViaUlt = true
            caps = equalizer(SonySound.WITH_ULT, caps, features)
            maybe(SonySound.getParam(SonySound.WITH_ULT), 0x57, SonySound.WITH_ULT, parse = SonySound::ult)?.let {
                state.ult = it
                state.equalizer = it.equalizer(state.levelSteps)
                if (isUltModel()) features += ultMode
            }
        } else if (Fn.PRESET_EQ in functions1 || Fn.CUSTOM_EQ in functions1) {
            caps = equalizer(SonySound.PLAIN, caps, features)
            maybe(SonySound.getParam(SonySound.PLAIN), 0x57, SonySound.PLAIN) { SonySound.plain(it, state.levelSteps) }?.let { state.equalizer = it }
        }
        if (Fn.ULT_BUTTON in functions1) {
            state.ultButtonMinimum = maybe(SonySound.getCapability(SonySound.ULT_BUTTON), 0x51, SonySound.ULT_BUTTON, quick = true, SonySound::ultButtonMinimum) ?: 1
            maybe(SonySound.getParam(SonySound.ULT_BUTTON), 0x57, SonySound.ULT_BUTTON, parse = SonySound::ultButton)?.takeIf { it.isNotEmpty() }?.let {
                state.ultButton = it
                features += buttonSoundEffects
            }
        }
        return caps.copy(features = features)
    }

    private fun isUltModel() = listOf(identity?.displayName, identity?.model).any { it?.contains("ULT", ignoreCase = true) == true } || Fn.ULT_BUTTON in functions1

    private fun equalizer(type: Int, caps: HeadphoneCapabilities, features: MutableSet<HeadphoneFeature>): HeadphoneCapabilities {
        val own = maybe(SonySound.getCapability(type), 0x51, type, quick = true, SonySound::capability)
        state.eqCapability = own
        val custom = own?.customPreset?.let(SonySound::presetID)
        val presets = (own?.presets?.map { EqualizerPreset(SonySound.presetID(it.byte), it.title) } ?: SonySound.presets.map { EqualizerPreset(it.id, it.title) })
            .filter { it.id !in SonySound.hiddenPresets || it.id == custom }
        val labels = maybe(SonySound.getBandLabels(type), 0x5B, type, quick = true, SonySound::bandLabels) ?: SonySound.defaultBands.take(state.bandCount)
        if (presets.isNotEmpty()) features += equalizerPresets
        if (presets.isNotEmpty() && (own == null || custom != null)) features += customEqualizer
        return caps.copy(equalizerPresets = presets, equalizerBandLabels = labels, equalizerRange = -state.gainLimit..state.gainLimit)
    }

    // Everything else, once the first card is up

    override fun completeDiscovery() {
        var caps = known ?: return
        val features = LinkedHashSet(caps.features)
        val model = maybe(SonyCommand.t1(4, 1), 0x05, 1, quick = true) { SonySystem.infoText(it, 1) }
        state.firmware = maybe(SonyCommand.t1(4, 2), 0x05, 2, quick = true) { SonySystem.infoText(it, 2) }
        identity = identity?.let { it.copy(brand = HeadphoneBrand.sony, model = model ?: it.model, firmwareVersion = state.firmware ?: it.firmwareVersion) }
        if (state.firmware != null) features += firmwareInformation
        if (state.ult != null && isUltModel()) features += ultMode
        val buttons = discoverButtons()
        if (buttons.isNotEmpty()) features += gestureConfiguration
        discoverSettings(features)
        val hasList = discoverMultipoint()
        if (hasList) features += multipoint
        if (Fn.T2_WEARING in functions2) maybe(SonySystem.getWearing, 0xF3, 0, parse = SonySystem::wearing)?.let { state.wearing = it; features += wearDetection }
        discoverVolumeLimit(features)
        if (link == null) return
        caps = caps.copy(
            features = features, buttonCapabilities = buttons, supportsMultipointList = hasList,
            autoPowerOffOptions = if (automaticPowerOff in features) listOf(5, 15, 30, 60, 180) else emptyList(),
        )
        known = caps
        onChange(snapshot())
    }

    private fun discoverButtons(): List<ButtonCapability> {
        val found = ArrayList<ButtonCapability>()
        if (Fn.BUTTONS in functions1 || Fn.BUTTONS_LIMITED in functions1) {
            val type = if (Fn.BUTTONS in functions1) SonyButtons.STANDARD else SonyButtons.LIMITED
            state.buttonType = type
            maybe(SonyButtons.getKeys(type), 0xF1, type, parse = SonyButtons::keys)?.takeIf { it.isNotEmpty() }?.let { keys ->
                state.keys = keys
                found += keys.map(SonyButtons::capability)
                maybe(SonyButtons.getPresets(type), 0xF7, type, parse = SonyButtons::assigned)?.let { state.keyPresets = it }
                if (keys.any { key -> key.presets.any { SonyButtons.isCustom(it.byte) } }) {
                    maybe(SonyButtons.getOverrides(type), 0xFB, type, quick = true, SonyButtons::overrides)?.let { state.overrides = it }
                }
            }
        }
        if (Fn.NOISE_BUTTON in functions1) maybe(SonyButtons.getCycle, 0x67, SonyButtons.CYCLE, quick = true, SonyButtons::cycle)?.let {
            state.cycle = it
            found += SonyButtons.cycleCapability
        }
        return found
    }

    private fun discoverSettings(features: MutableSet<HeadphoneFeature>) {
        if (Fn.SPEAK_TO_CHAT in functions1 || Fn.SPEAK_TO_CHAT_ALT in functions1) {
            state.speakType = if (Fn.SPEAK_TO_CHAT in functions1) 0x02 else 0x0C
            maybe(SonySystem.getSpeakToChat(state.speakType), 0xF7, state.speakType, parse = SonySystem::speakToChat)?.let { state.speakToChat = it; features += speakToChat }
        }
        if (Fn.AUTO_OFF in functions1 || Fn.AUTO_OFF_WEAR in functions1) {
            state.autoOffType = if (Fn.AUTO_OFF in functions1) SonySystem.AUTO_OFF_TIMER else SonySystem.AUTO_OFF_WEAR
            maybe(SonySystem.getAutoOff(state.autoOffType), 0x27, state.autoOffType, parse = SonySystem::autoOff)?.let { state.autoOff = it; features += automaticPowerOff }
        }
        if (Fn.CONNECTION_MODE in functions1) maybe(SonySystem.getPriority, 0xE7, 0, parse = SonySystem::priority)?.let { state.quality = it; features += codecPriority }
        if (Fn.UPSCALING in functions1) maybe(SonySystem.getUpscaling, 0xE7, 1, parse = SonySystem::upscaling)?.let { state.upscaling = it; features += upscaling }
        for (slot in Fn.generalSettings) {
            if (slot !in functions1) continue
            if (maybe(SonySystem.getSettingInfo(slot), 0xD1, slot, quick = true, SonySystem::isMultipointTitle) != true) continue
            state.multipointSlot = slot
            maybe(SonySystem.getSetting(slot), 0xD7, slot, quick = true, SonySystem::setting)?.let { state.multipointOn = it.on }
            break
        }
    }

    private fun discoverMultipoint(): Boolean {
        state.multipointType = if (Fn.T2_MULTIPOINT_COD in functions2) SonySystem.CLASSIC_COD else if (Fn.T2_MULTIPOINT in functions2) SonySystem.CLASSIC else return false
        val type = state.multipointType
        state.maxConnected = maybe(SonySystem.getMultipointCapability(type), 0x31, type, quick = true, SonySystem::maxConnected)
        state.devices = maybe(SonySystem.getDevices(type), 0x37, type, parse = SonySystem::devices) ?: return false
        return true
    }

    private fun discoverVolumeLimit(features: MutableSet<HeadphoneFeature>) {
        Fn.t2SafeListening.firstOrNull { it.first in functions2 }?.let { (_, type) -> maybe(SonySystem.getSafeListening(type), 0x51, type, quick = true) { it } }
        if (Fn.T2_VOLUME_LIMIT !in functions2) return
        val on = maybe(SonySystem.getLimitOn, 0x53, SonySystem.LIMIT, quick = true, SonySystem::limitOn)
        val level = maybe(SonySystem.getLimitLevel, 0x57, SonySystem.LIMIT, quick = true, SonySystem::limitLevel)
        state.limit = SafeListeningState(on ?: false, level)
        features += safeListening
    }

    // Reading

    override fun readSnapshot(): HeadphoneSnapshot {
        val caps = capabilities
        // The headset also announces changes, so a read in the last 3 s adds nothing.
        if (System.nanoTime() - lastFullRead < 3_000_000_000) return snapshot()
        for ((type, function, _) in batteryParts) {
            if (function in functions1) maybe(SonySystem.getBattery(type), 0x23, type) { SonySystem.battery(it, state.battery) }?.let { state.battery = it }
        }
        if (caps.has(noiseControl)) maybe(SonySound.getNoise, 0x67, SonySound.NOISE, parse = SonySound::noise)?.let(state::note)
        if (caps.has(equalizerPresets)) quietly { readEqualizer() }
        if (caps.has(buttonSoundEffects)) quietly { readUltButton() }
        if (caps.has(multipoint)) quietly { readDevices() }
        lastFullRead = System.nanoTime()
        return snapshot()
    }

    private inline fun quietly(read: () -> Unit) { try { read() } catch (_: DriverError) { } }

    internal fun readUlt(): SonySound.Ult =
        (SonySound.ult(ask(SonySound.getParam(SonySound.WITH_ULT), 0x57, SonySound.WITH_ULT)) ?: throw DriverError.MalformedResponse("ULT state")).also { state.ult = it }

    internal fun readEqualizer(): EqualizerState {
        val now = if (state.eqViaUlt) state.keepBands(readUlt().equalizer(state.levelSteps))
        else SonySound.plain(ask(SonySound.getParam(SonySound.PLAIN), 0x57, SonySound.PLAIN), state.levelSteps) ?: throw DriverError.MalformedResponse("equalizer state")
        state.equalizer = now
        return now
    }

    internal fun readUltButton(): List<SoundEffectSlot> =
        (SonySound.ultButton(ask(SonySound.getParam(SonySound.ULT_BUTTON), 0x57, SonySound.ULT_BUTTON)) ?: throw DriverError.MalformedResponse("ULT button")).also { state.ultButton = it }

    internal fun readDevices(): List<MultipointDevice> =
        (SonySystem.devices(ask(SonySystem.getDevices(state.multipointType), 0x37, state.multipointType)) ?: throw DriverError.MalformedResponse("multipoint list")).also { state.devices = it }

    private fun snapshot() = state.snapshot(identity ?: DeviceIdentity("Sony Headphones", brand = HeadphoneBrand.sony), link != null, known)

    override fun perform(command: HeadphoneCommand) = SonyCommands(this).perform(command)

    private fun announced(table: Int, payload: IntArray) {
        if (identity == null) return
        when (state.note(table, payload)) {
            SonyState.Heard.changed -> onChange(snapshot())
            // Something changed, but not in a form we can read: make the owner's next read a real one.
            SonyState.Heard.unreadable -> { lastFullRead = 0; onChange(snapshot()) }
            SonyState.Heard.nothing -> {}
        }
    }

    companion object {
        private const val QUICK_MS = 350L
        private val modes = listOf(NoiseControlMode.off, NoiseControlMode.noiseCancellation, NoiseControlMode.transparency)
        private val batteryParts = listOf(
            Triple(0, Fn.BATTERY, battery), Triple(1, Fn.LR_BATTERY, perEarbudBattery), Triple(2, Fn.CASE_BATTERY, caseBattery),
        )
        val registration = DriverRegistration("sony.mdr.v2", setOf(HeadphoneBrand.sony), listOf("956C7B26-D49A-4BA8-B03F-B17D393CB6E2")) { onChange, trace ->
            SonyDriver(onChange, trace)
        }
    }
}
