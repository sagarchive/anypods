package dev.anypods.core.realme

import dev.anypods.core.*
import dev.anypods.core.HeadphoneFeature.*
import dev.anypods.core.realme.RealmeProtocol as P

/** realme earbuds over the HeyTap TL protocol. Mirrors RealmeTLDriver.swift. */
class RealmeDriver(
    private val onChange: (HeadphoneSnapshot) -> Unit,
    private val trace: ((String) -> Unit)? = null,
    private val timeoutMs: Long = 3000,
) : HeadphoneDriver {
    private val bus = Exchange<RealmePacket>()
    private val reassembler = RealmeReassembler()
    @Volatile private var link: ByteTransport? = null
    @Volatile private var identity: DeviceIdentity? = null
    @Volatile private var known: HeadphoneCapabilities? = null
    private var nextTransfer = 0
    @Volatile internal var lastFullRead = 0L

    @Volatile private var battery: BatterySnapshot? = null
    @Volatile private var noiseMode: NoiseControlMode? = null
    @Volatile private var noiseState: NoiseControlState? = null
    @Volatile private var ancLevel = 3   // strength to come back to; Max until the user or the earbuds say otherwise
    @Volatile private var wind: Boolean? = null
    @Volatile private var lowLatency: Boolean? = null
    @Volatile private var highQuality: Boolean? = null
    @Volatile private var spatial: SpatialAudioMode? = null
    @Volatile private var eqPreset: String? = null
    @Volatile private var customEq: P.CustomEq? = null
    private var customEqIsPlaceholder = false
    @Volatile private var bass: P.DynamicBass? = null
    @Volatile private var bindings: List<ButtonBinding>? = null
    @Volatile private var multipoint: MultipointState? = null

    override val capabilities get() = known ?: throw DriverError.NotConnected()

    // Connecting

    override fun connect(identity: DeviceIdentity, transport: ByteTransport) {
        this.identity = identity
        link = transport
        transport.start(::ingest)
        try {
            request(P.PROTOCOL_VERSION)
            known = readEssentials()
            lastFullRead = System.nanoTime()
        } catch (e: Exception) {
            disconnect()
            throw e
        }
    }

    override fun disconnect() {
        val open = link
        drop()
        open?.close()
    }

    private fun drop() {
        link = null
        known = null
        bus.failAll(DriverError.NotConnected())
    }

    /** Three questions in one go; earbuds that cannot take that are asked one at a time. */
    private fun readEssentials(): HeadphoneCapabilities {
        val replies = bus.batch(900, listOf(item(P.CAPABILITY, "001".toByteArray().unsigned()), item(P.BATTERY), item(P.GET_NOISE, P.noiseQuery)))
        val b = replies[1]?.data
        val n = replies[2]?.data
        if (b != null && n != null && RealmeState.battery(b) != null && RealmeState.noiseAnswered(n)) return essentials(b, n)
        trace?.invoke("batch handshake incomplete: asking one at a time")
        attempt { request(P.CAPABILITY, "001".toByteArray().unsigned()) }
        return essentials(attempt { request(P.BATTERY) }?.data, attempt { request(P.GET_NOISE, P.noiseQuery) }?.data)
    }

    private fun item(command: Int, data: IntArray = IntArray(0)): Exchange.Item<RealmePacket> {
        val packet = packet(command, data)
        val open = link ?: throw DriverError.NotConnected()
        return Exchange.Item({ it.isReply(command, packet.transferID) }, { open.send(packet.encode()) })
    }

    private fun essentials(b: IntArray?, n: IntArray?): HeadphoneCapabilities {
        val features = LinkedHashSet<HeadphoneFeature>()
        b?.let(RealmeState::battery)?.let {
            battery = it
            features += HeadphoneFeature.battery
            if (it.hasPerEarbudLevels) features += perEarbudBattery
            if (it.caseLevel != null) features += caseBattery
        }
        // An answer at all means noise control exists. A value we cannot name leaves the mode unknown; it must not hide it.
        val hasNoise = n != null && RealmeState.noiseAnswered(n)
        if (hasNoise) {
            noteNoise(n!!)
            features += listOf(noiseControl, transparency)
        }
        return HeadphoneCapabilities(
            features = features,
            noiseModes = if (hasNoise) modes else emptyList(),
            ancLevelRange = if (hasNoise) RealmeState.ancLevels else null,
        )
    }

    override fun completeDiscovery() {
        var caps = known ?: return
        fun add(vararg found: HeadphoneFeature) { caps = caps.copy(features = caps.features + found) }

        optional(P.GET_EQ_PRESET)?.let(P::eqPreset)?.let {
            eqPreset = it
            caps = caps.copy(equalizerPresets = P.eqPresets)
            add(equalizerPresets)
        }
        optional(P.GET_CUSTOM_EQ)?.let(::noteCustomEq)?.let { eq ->
            caps = caps.copy(equalizerBandLabels = eq.frequencies.map(::label), equalizerRange = eq.minDb..eq.maxDb)
            add(customEqualizer)
        }
        optional(P.GET_DYNAMIC_BASS)?.let(P::dynamicBass)?.let {
            bass = it
            caps = caps.copy(bassBoostRange = it.min..it.max)
            add(bassBoost)
        }
        optional(P.GET_GESTURES, P.gestureQuery)?.let(P::gestures)?.takeIf { it.isNotEmpty() }?.let {
            bindings = it
            caps = caps.copy(buttonCapabilities = buttons(it))
            add(gestureConfiguration)
        }
        val switches = optional(P.GET_SWITCHES, P.switchQuery(P.Switch.entries))?.let(P::switches).orEmpty()
        switches[P.Switch.gameMode]?.let { lowLatency = it; add(lowLatencyMode) }
        switches[P.Switch.highQualityAudio]?.let { highQuality = it; add(codecPriority) }
        switches[P.Switch.spatialAudio3D]?.let { spatial = if (it) SpatialAudioMode.fixed else SpatialAudioMode.off; add(spatialAudio) }
        switches[P.Switch.windNoiseReduction]?.let { wind = it; caps = caps.copy(supportsWindReduction = true) }
        switches[P.Switch.dualConnection]?.let { on ->
            val devices = optional(P.GET_MULTIPOINT)?.let(P::multipoint)
            multipoint = MultipointState(on, 2, devices.orEmpty())
            caps = caps.copy(supportsMultipointList = devices != null)
            add(HeadphoneFeature.multipoint)
        }
        if (link == null) return
        known = caps
        onChange(snapshot())
    }

    private fun noteCustomEq(d: IntArray): P.CustomEq? {
        val profiles = P.customEq(d)
        customEqIsPlaceholder = profiles == null
        customEq = if (profiles != null) profiles.firstOrNull { it.isSelected } ?: profiles.first()
        // No profile saved yet: offer flat bands, and create one on the first change.
        else if (d.size >= 2 && d[0] == 0 && d[1] == 0) P.CustomEq(false, -6, 6, 1, "AnyPods", P.defaultFrequencies, List(6) { 0 })
        else null
        return customEq
    }

    private fun label(hz: Int) = if (hz >= 1000) "${hz / 1000} kHz" else "$hz Hz"

    private fun buttons(all: List<ButtonBinding>) = all.groupBy { it.side to it.input }.map { (key, group) ->
        val defaults = group.associate { it.gesture to it.action }
        ButtonCapability(key.first, key.second, group.map { it.gesture }.distinct(), (P.allowedActions + defaults.values).distinct(), defaultActions = defaults)
    }

    // Reading

    override fun readSnapshot(): HeadphoneSnapshot {
        val caps = capabilities
        // Battery and noise were read by connect or a moment ago, and the earbuds push changes.
        if (System.nanoTime() - lastFullRead < 3_000_000_000) return snapshot()
        if (caps.has(HeadphoneFeature.battery)) attempt { request(P.BATTERY) }?.data?.let(RealmeState::battery)?.let { battery = it }
        if (caps.has(noiseControl)) attempt { request(P.GET_NOISE, P.noiseQuery) }?.data?.takeIf { RealmeState.noiseMode(it) != null }?.let(::noteNoise)
        lastFullRead = System.nanoTime()
        return snapshot()
    }

    private fun noteNoise(d: IntArray) {
        noiseMode = RealmeState.noiseMode(d)
        noiseState = RealmeState.noiseState(d)
        (noiseState as? NoiseControlState.Anc)?.level?.let { ancLevel = it }
    }

    private fun snapshot(): HeadphoneSnapshot {
        val state = noiseState.let { if (it is NoiseControlState.Anc) it.copy(windReduction = wind) else it }
        return HeadphoneSnapshot(
            identity = identity ?: DeviceIdentity("realme"), connected = true, battery = battery, noiseMode = noiseMode,
            noiseState = state ?: noiseMode?.let { NoiseControlState.from(it) }, lowLatency = lowLatency,
            equalizer = customEq?.let { EqualizerState(eqPreset ?: "custom", it.gains) } ?: eqPreset?.let { EqualizerState(it, emptyList()) },
            buttonBindings = bindings, multipoint = multipoint,
            codecInfo = highQuality?.let { CodecInfo(if (it) "LDAC" else "AAC/SBC", it) },
            spatialAudio = spatial, bassBoostLevel = bass?.current,
        )
    }

    // Commands. Every write is read back: the earbuds acknowledge things they then do not do.

    override fun perform(command: HeadphoneCommand) {
        val caps = capabilities
        fun need(feature: HeadphoneFeature) { if (!caps.has(feature)) throw DriverError.UnsupportedCommand("$command") }
        when (command) {
            is HeadphoneCommand.SetNoiseMode -> if (command.mode in caps.noiseModes) setNoise(command.mode) else throw DriverError.UnsupportedCommand("$command")
            is HeadphoneCommand.SetNoiseState -> setNoiseState(command.state, caps)
            is HeadphoneCommand.SetLowLatency -> { need(lowLatencyMode); writeSwitch(P.Switch.gameMode, command.on); lowLatency = command.on }
            is HeadphoneCommand.SetCodecPriority -> {
                need(codecPriority)
                writeSwitch(P.Switch.highQualityAudio, command.prioritizeQuality)
                highQuality = command.prioritizeQuality
            }
            is HeadphoneCommand.SetSpatialAudio -> {
                need(spatialAudio)
                val on = command.mode != SpatialAudioMode.off
                writeSwitch(P.Switch.spatialAudio3D, on)
                spatial = if (on) SpatialAudioMode.fixed else SpatialAudioMode.off
            }
            is HeadphoneCommand.SetEqualizerPreset -> { need(equalizerPresets); setEqPreset(command.id) }
            is HeadphoneCommand.SetEqualizerBands -> { need(customEqualizer); setEqBands(command.gains) }
            is HeadphoneCommand.SetBassBoostLevel -> { need(bassBoost); setBass(command.level) }
            is HeadphoneCommand.SetButtonBinding -> { need(gestureConfiguration); setBinding(command.binding) }
            is HeadphoneCommand.ResetButtonBinding -> {
                need(gestureConfiguration)
                val button = caps.buttonCapabilities.firstOrNull { it.side == command.side && it.input == command.input }
                setBinding(ButtonBinding(command.side, command.input, command.gesture, button?.defaultActions?.get(command.gesture) ?: ButtonAction.none))
            }
            is HeadphoneCommand.SetMultipointEnabled -> {
                need(HeadphoneFeature.multipoint)
                writeSwitch(P.Switch.dualConnection, command.on)
                multipoint = MultipointState(command.on, 2, multipoint?.devices.orEmpty())
            }
            is HeadphoneCommand.Multipoint -> if (caps.supportsMultipointList) hostAction(command) else throw DriverError.UnsupportedCommand("$command")
            else -> throw DriverError.UnsupportedCommand("$command")
        }
    }

    private fun setNoise(mode: NoiseControlMode) {
        // Noise cancelling comes back at the last strength the user chose.
        val anc = mode == NoiseControlMode.noiseCancellation
        val wire = (if (anc) RealmeState.ancWire(ancLevel) else RealmeState.noiseWire(mode)) ?: throw DriverError.UnsupportedCommand("$mode")
        val ack = request(P.SET_NOISE, bytes(1, 1, wire))
        if (ack.status == 0x0E) throw DriverError.NotWorn()   // measured: 0x0E while both buds were in the case
        accepted(ack, "noise control")
        // Earbuds can apply a write a moment after acknowledging it, so read back a few times.
        var seen: NoiseControlMode? = null
        for (attempt in 0 until 4) {
            if (attempt > 0) Thread.sleep(150)
            val reply = request(P.GET_NOISE, P.noiseQuery).data
            seen = RealmeState.noiseMode(reply)
            if (if (anc) RealmeState.noiseState(reply) == NoiseControlState.Anc(level = ancLevel) else seen == mode) { noteNoise(reply); return }
        }
        throw if (seen == null) DriverError.MalformedResponse("noise control") else DriverError.DeviceRejected("asked for $mode, earbuds report $seen")
    }

    private fun setNoiseState(state: NoiseControlState, caps: HeadphoneCapabilities) {
        if (state !is NoiseControlState.Anc || state.adaptive == true) return perform(HeadphoneCommand.SetNoiseMode(state.primaryMode))
        state.level?.let {
            if (caps.ancLevelRange?.contains(it) != true) throw DriverError.UnsupportedCommand("ANC strength $it")
            ancLevel = it
        }
        if (noiseState != NoiseControlState.Anc(level = ancLevel)) perform(HeadphoneCommand.SetNoiseMode(NoiseControlMode.noiseCancellation))
        val wanted = state.windReduction ?: return
        if (caps.supportsWindReduction && wanted != wind) {
            writeSwitch(P.Switch.windNoiseReduction, wanted)
            wind = wanted
        }
    }

    private fun setEqPreset(id: String) {
        val wire = P.eqPresetWire(id) ?: throw DriverError.UnsupportedCommand("EQ preset $id")
        accepted(request(P.SET_EQ_PRESET, bytes(wire)), "EQ preset")
        val confirmed = P.eqPreset(request(P.GET_EQ_PRESET).data)
        if (confirmed != id) throw DriverError.DeviceRejected("EQ preset did not change")
        eqPreset = confirmed
    }

    private fun setEqBands(gains: List<Double>) {
        val base = customEq ?: P.CustomEq(true, -6, 6, 1, "Custom", P.defaultFrequencies, List(6) { 0 })
        if (gains.size != base.frequencies.size) throw DriverError.MalformedResponse("expected ${base.frequencies.size} EQ bands, got ${gains.size}")
        val wanted = base.copy(isSelected = true, gains = gains.map { minOf(base.maxDb, maxOf(base.minDb, roundAway(it))) })
        accepted(request(P.SET_CUSTOM_EQ, P.setCustomEq(if (customEqIsPlaceholder) 1 else 2, wanted)), "custom EQ")
        val profiles = P.customEq(request(P.GET_CUSTOM_EQ).data)
        var confirmed = profiles?.firstOrNull { it.eqID == wanted.eqID } ?: profiles?.firstOrNull()
        if (confirmed?.gains != wanted.gains) throw DriverError.DeviceRejected("custom EQ read-back mismatch")
        if (!confirmed.isSelected) {
            // A built-in preset was in charge, and an update leaves it there. Action 1 selects the profile.
            accepted(request(P.SET_CUSTOM_EQ, P.setCustomEq(1, wanted)), "custom EQ select")
            confirmed = P.customEq(request(P.GET_CUSTOM_EQ).data)?.firstOrNull { it.eqID == wanted.eqID }?.takeIf { it.isSelected }
                ?: throw DriverError.DeviceRejected("custom EQ was saved but the earbuds kept their built-in preset")
        }
        customEq = confirmed
        eqPreset = "custom"
        customEqIsPlaceholder = false
    }

    private fun setBass(level: Int) {
        val base = bass ?: P.DynamicBass(-5, 5, 0)
        val wanted = base.copy(current = minOf(base.max, maxOf(base.min, level)))
        accepted(request(P.SET_DYNAMIC_BASS, P.setDynamicBass(wanted)), "dynamic bass")
        val confirmed = P.dynamicBass(request(P.GET_DYNAMIC_BASS).data)
        if (confirmed?.current != wanted.current) throw DriverError.DeviceRejected("dynamic bass read-back mismatch")
        bass = confirmed
    }

    private fun setBinding(binding: ButtonBinding) {
        accepted(request(P.SET_GESTURES, P.setGesture(binding) ?: throw DriverError.UnsupportedCommand("gesture ${binding.id}")), "gesture write")
        val now = P.gestures(request(P.GET_GESTURES, P.gestureQuery).data) ?: throw DriverError.MalformedResponse("gesture read-back")
        if (binding !in now) throw DriverError.DeviceRejected("gesture ${binding.id} not applied")
        bindings = now
    }

    private fun hostAction(command: HeadphoneCommand.Multipoint) {
        val wire = when (command.action) {
            MultipointAction.disconnect -> 0
            MultipointAction.connect, MultipointAction.switchSource -> 1
            MultipointAction.forget -> 2
        }
        val payload = P.multipointAction(command.deviceID, wire) ?: throw DriverError.MalformedResponse("invalid MAC")
        accepted(request(P.SET_MULTIPOINT, payload), "multipoint action")
        val devices = P.multipoint(request(P.GET_MULTIPOINT).data) ?: throw DriverError.MalformedResponse("multipoint list")
        val host = devices.firstOrNull { it.id.equals(command.deviceID, ignoreCase = true) }
        val failed = when (wire) { 0 -> host?.connected == true; 1 -> host?.connected == false; else -> host != null }
        if (failed) throw DriverError.DeviceRejected("multipoint ${command.action} did not take effect")
        multipoint = MultipointState(multipoint?.enabled ?: true, 2, devices)
    }

    private fun writeSwitch(switch: P.Switch, on: Boolean) {
        val name = "switch 0x${hex2(switch.id)}"
        accepted(request(P.SET_SWITCH, bytes(switch.id, if (on) 1 else 0)), name)
        val confirmed = P.switches(request(P.GET_SWITCHES, P.switchQuery(listOf(switch))).data)?.get(switch) ?: throw DriverError.MalformedResponse("$name read-back")
        if (confirmed != on) throw DriverError.DeviceRejected("$name did not change")
    }

    private fun accepted(ack: RealmePacket, what: String) {
        if (ack.status != 0) throw DriverError.DeviceRejected("$what, status ${ack.status ?: "none"}")
    }

    // The wire

    private fun packet(command: Int, data: IntArray): RealmePacket {
        P.assertAllowed(command)
        nextTransfer = (nextTransfer + 1) and 0xFF
        trace?.invoke("tx cmd=0x%04X tx=%d len=%d".format(command, nextTransfer, data.size))
        return RealmePacket(command, nextTransfer, data)
    }

    private fun request(command: Int, data: IntArray = IntArray(0), timeout: Long = timeoutMs): RealmePacket {
        val open = link ?: throw DriverError.NotConnected()
        val packet = packet(command, data)
        return bus.request(timeout, { it.isReply(command, packet.transferID) }) { open.send(packet.encode()) }
    }

    private fun optional(command: Int, data: IntArray = IntArray(0)): IntArray? = attempt { request(command, data, 500) }?.data

    private inline fun <T> attempt(read: () -> T): T? = try { read() } catch (_: DriverError) { null }

    private fun ingest(chunk: ByteArray?) {
        if (chunk == null) {
            if (link == null) return
            drop()
            identity?.let { onChange(HeadphoneSnapshot(it, connected = false)) }
            return
        }
        for (packet in reassembler.feed(chunk)) {
            trace?.invoke("rx cmd=0x%04X tx=%d len=%d".format(packet.command, packet.transferID, packet.data.size))
            if (!bus.deliver(packet) && unsolicited(packet)) onChange(snapshot())
        }
    }

    /** Late replies and events the earbuds send by themselves. True when they changed something. */
    private fun unsolicited(packet: RealmePacket): Boolean {
        val d = packet.data
        when (packet.command and 0x7F7F) {
            P.BATTERY -> battery = RealmeState.battery(d) ?: return false
            P.GET_NOISE -> if (RealmeState.noiseMode(d) == null) return false else noteNoise(d)
            P.GET_EQ_PRESET -> eqPreset = P.eqPreset(d) ?: return false
            0x0504 -> eqPreset = P.eqPreset(bytes(0) + d) ?: return false   // sent after a preset change
            P.GET_DYNAMIC_BASS -> bass = P.dynamicBass(d) ?: return false   // a preset resets dynamic bass
            0x0204 -> {   // event 1: battery parts that changed; event 3: noise mode now in use
                val update = RealmeState.batteryEvent(d)
                val noise = RealmeState.noiseEventAsReply(d)?.takeIf { RealmeState.noiseMode(it) != null }
                if (update != null) battery = update.merged(over = battery) else if (noise != null) noteNoise(noise) else return false
            }
            else -> return false
        }
        return true
    }

    companion object {
        private val modes = listOf(
            NoiseControlMode.off, NoiseControlMode.noiseCancellation, NoiseControlMode.adaptive, NoiseControlMode.transparency,
        )
        val registration = DriverRegistration(
            "realme.tl", setOf(HeadphoneBrand.realme),
            listOf("0000079A-D102-11E1-9B23-00025B00A5A5", "DB764AC8-4B08-7F25-AAFE-59D03C27BAE3"),
        ) { onChange, trace -> RealmeDriver(onChange, trace) }
    }
}
