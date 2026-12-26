package dev.anypods.core

import dev.anypods.core.HeadphoneCommand.*
import java.util.Locale

/** One text form for state, commands and errors, written the same way by AndroidConformanceCanonical.swift. */
object Canonical {
    fun hex(b: IntArray) = if (b.isEmpty()) "-" else b.joinToString("") { hex2(it).lowercase(Locale.ROOT) }
    fun bytes(hex: String) = if (hex == "-") IntArray(0) else IntArray(hex.length / 2) { hex.substring(it * 2, it * 2 + 2).toInt(16) }
    fun value(v: Any?) = v?.toString() ?: "-"
    fun list(v: Iterable<String>) = v.joinToString(",", "[", "]")
    fun printable(s: String) = buildString { s.codePoints().forEach { if (it in 0x20..0x7E) appendCodePoint(it) else append("{${it.toString(16)}}") } }

    fun text(b: BatterySnapshot?) = if (b == null) "-" else
        "L${value(b.left)}/${value(b.isLeftCharging)} R${value(b.right)}/${value(b.isRightCharging)} " +
            "C${value(b.caseLevel)}/${value(b.isCaseCharging)} D${value(b.device)}/${value(b.isCharging)}"

    fun text(s: NoiseControlState?) = when (s) {
        null -> "-"
        NoiseControlState.Off -> "off"
        is NoiseControlState.Anc -> "anc(${value(s.level)},${value(s.adaptive)},${value(s.windReduction)})"
        is NoiseControlState.Transparency -> "transparency(${value(s.level)},${value(s.voiceFocus)})"
    }

    fun text(e: EqualizerState?) = e?.let { it.preset + list(it.bands.map(Int::toString)) } ?: "-"
    fun text(a: ButtonAction) = "${a.id}'${a.title}'"
    fun bindings(b: List<ButtonBinding>?) = b?.let { all -> list(all.map { "${it.id}:${text(it.action)}" }) } ?: "-"
    fun devices(d: List<MultipointDevice>) = list(d.map { "${it.id}'${it.name}'${it.connected}/${it.isCurrentSource}" })
    fun slots(s: List<SoundEffectSlot>?) = s?.let { all -> list(all.map { "${it.id}'${it.title}'${it.enabled}" }) } ?: "-"

    fun text(s: HeadphoneSnapshot) = listOf(
        "battery=${text(s.battery)}", "mode=${value(s.noiseMode)}", "noise=${text(s.noiseState)}", "game=${value(s.lowLatency)}",
        "eq=${text(s.equalizer)}", "ult=${value(s.ultMode)}", "ultButton=${slots(s.ultButton)}", "bindings=${bindings(s.buttonBindings)}",
        "presets=${s.buttonPresets?.let { p -> list(p.keys.sorted().map { "$it:${p[it]}" }) } ?: "-"}",
        "multipoint=${s.multipoint?.let { "${it.enabled}/${value(it.maxConnected)}${devices(it.devices)}" } ?: "-"}",
        "wear=${value(s.wearStatus)}", "autooff=${value(s.autoPowerOffMinutes)}", "speak=${value(s.speakToChat)}",
        "limit=${s.safeListening?.let { "${it.limitEnabled}/${value(it.limitDb)}" } ?: "-"}",
        "codec=${s.codecInfo?.let { "${it.codecName}/${value(it.prioritizeQuality)}" } ?: "-"}",
        "upscale=${value(s.upscalingEnabled)}", "spatial=${value(s.spatialAudio)}", "bass=${value(s.bassBoostLevel)}",
        "firmware=${value(s.firmwareVersion)}",
    ).joinToString("; ")

    private fun text(r: IntRange?) = r?.let { "${it.first}...${it.last}" } ?: "-"

    fun text(c: ButtonCapability): String {
        val presets = c.presets?.let { all ->
            list(all.map { p ->
                val fixed = p.fixedBindings.keys.sortedBy { it.name }.map { "$it:${text(p.fixedBindings.getValue(it))}" }
                val own = p.customizableGestures.map { "${it.gesture}=${text(it.defaultAction)}${list(it.allowedActions.map(::text))}" }
                "${p.id}'${p.title}'${list(fixed)}${list(own)}"
            })
        } ?: "-"
        return "${c.id} ${c.side}/${c.input} ${list(c.gestures.map { it.name })} ${list(c.allowedActions.map(::text).sorted())} $presets ${value(c.defaultPresetID)}"
    }

    fun text(c: HeadphoneCapabilities) = listOf(
        "features=${list(c.features.map { it.name }.sorted())}", "modes=${list(c.noiseModes.map { it.name })}", "ambient=${text(c.ambientLevelRange)}",
        "anc=${text(c.ancLevelRange)}", "wind=${c.supportsWindReduction}", "presets=${list(c.equalizerPresets.map { "${it.id}'${it.title}'" })}",
        "bands=${list(c.equalizerBandLabels)}", "range=${text(c.equalizerRange)}", "buttons=${list(c.buttonCapabilities.map(::text))}",
        "hosts=${c.supportsMultipointList}", "bass=${text(c.bassBoostRange)}", "autooff=${list(c.autoPowerOffOptions.map(Int::toString))}",
    ).joinToString("; ")

    fun text(e: DriverError) = when (e) {
        is DriverError.UnsupportedCommand -> "unsupported"
        is DriverError.NotConnected -> "notConnected"
        is DriverError.MalformedResponse -> "malformed"
        is DriverError.DeviceRejected -> "rejected"
        is DriverError.NotWorn -> "notWorn"
        is DriverError.Timeout -> "timeout"
    }

    fun command(line: String): HeadphoneCommand {
        val w = line.split(" ")
        val on = w.last() == "on"
        fun side() = ControlSide.valueOf(w[1])
        fun input() = ControlInput.valueOf(w[2])
        fun gesture() = ControlGesture.valueOf(w[3])
        return when (w[0]) {
            "noise" -> SetNoiseMode(NoiseControlMode.valueOf(w[1]))
            "anc" -> SetNoiseState(NoiseControlState.Anc(w[1].toInt(), null, w.getOrNull(2)?.let { it == "wind" }))
            "see" -> SetNoiseState(NoiseControlState.Transparency(w[1].toInt(), w.size > 2))
            "ambient" -> SetAmbientLevel(w[1].toInt())
            "voice" -> SetVoiceFocus(on)
            "game" -> SetLowLatency(on)
            "quality" -> SetCodecPriority(on)
            "upscale" -> SetUpscaling(on)
            "spatial" -> SetSpatialAudio(SpatialAudioMode.valueOf(w[1]))
            "preset" -> SetEqualizerPreset(w[1])
            "bands" -> SetEqualizerBands(w[1].split(",").map(String::toDouble))
            "bass" -> SetBassBoostLevel(w[1].toInt())
            "ult" -> SetUltMode(UltMode.valueOf(w[1]))
            "effect" -> SetButtonSoundEffect(w[1], on)
            "keypreset" -> SetButtonPreset(w[1], w[2])
            "bind" -> SetButtonBinding(ButtonBinding(side(), input(), gesture(), mapOf(
                "volumeUp" to ButtonAction.volumeUp, "voiceAssistant" to ButtonAction.voiceAssistant, "nextTrack" to ButtonAction.nextTrack).getValue(w[4])))
            "unbind" -> ResetButtonBinding(side(), input(), gesture())
            "multipoint" -> SetMultipointEnabled(on)
            "host" -> Multipoint(MultipointAction.valueOf(w[1]), w[2])
            "speak" -> SetSpeakToChat(on)
            "autooff" -> SetAutomaticPowerOff(w[1].toIntOrNull())
            "limit" -> SetSafeListeningLimit(w[1] == "on", w.getOrNull(2)?.toInt())
            else -> error("unknown command: $line")
        }
    }
}
