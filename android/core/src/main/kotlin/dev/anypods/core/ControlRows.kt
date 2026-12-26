package dev.anypods.core

import dev.anypods.core.HeadphoneFeature.*

/** One line on a screen that is driven with a remote: left and right change it, OK opens or toggles it. */
sealed interface ControlRow {
    /** Stays the same when the value changes, so that the remote's focus stays where it was. */
    val id: String
    val title: String

    data class Header(override val id: String, override val title: String) : ControlRow
    data class Info(override val id: String, override val title: String, val value: String) : ControlRow
    data class Toggle(override val id: String, override val title: String, val on: Boolean, val command: (Boolean) -> HeadphoneCommand) : ControlRow
    /** [none] is what to show while no option fits what the headset reports. */
    data class Choice(override val id: String, override val title: String, val options: List<Option>, val selected: Int?, val none: String = "–") : ControlRow
    data class Level(override val id: String, override val title: String, val range: IntRange, val value: Int, val label: String, val command: (Int) -> HeadphoneCommand) : ControlRow
    /** [confirm] asks first, for what cannot be undone from here. */
    data class Action(override val id: String, override val title: String, val command: HeadphoneCommand, val confirm: String? = null) : ControlRow

    data class Option(val title: String, val command: HeadphoneCommand)
}

/** What a headset can do, as lines on a screen. Shows only what this headset has answered for. */
object ControlRows {
    fun build(caps: HeadphoneCapabilities, now: HeadphoneSnapshot): List<ControlRow> =
        section("noise", "Noise control", noise(caps, now)) + section("sound", "Sound", sound(caps, now)) +
            section("buttons", "Buttons", buttons(caps, now)) + section("devices", "Connected devices", devices(caps, now)) +
            section("settings", "Settings", settings(caps, now))

    private fun section(id: String, title: String, rows: List<ControlRow>) = if (rows.isEmpty()) emptyList() else listOf(ControlRow.Header("header.$id", title)) + rows

    private fun choice(id: String, title: String, options: List<ControlRow.Option>, selected: Int) =
        ControlRow.Choice(id, title, options, selected.takeIf { it >= 0 })

    private fun signed(value: Int) = if (value > 0) "+$value" else "$value"

    private fun noise(caps: HeadphoneCapabilities, now: HeadphoneSnapshot) = buildList {
        if (!caps.has(noiseControl)) return@buildList
        val state = now.noiseState
        val mode = now.noiseMode ?: state?.primaryMode
        add(choice("noise.mode", "Mode", caps.noiseModes.map { ControlRow.Option(it.title, HeadphoneCommand.SetNoiseMode(it)) }, caps.noiseModes.indexOf(mode)))
        caps.ancLevelRange?.let { range ->
            val level = (state as? NoiseControlState.Anc)?.level
            if (mode == NoiseControlMode.noiseCancellation) {
                add(choice("noise.strength", "Strength", range.map { ControlRow.Option(strength(it, range), HeadphoneCommand.SetNoiseState(NoiseControlState.Anc(it))) }, range.indexOf(level)))
            }
        }
        if (caps.supportsWindReduction && state is NoiseControlState.Anc) {
            add(ControlRow.Toggle("noise.wind", "Wind reduction", state.windReduction == true) { HeadphoneCommand.SetNoiseState(NoiseControlState.Anc(windReduction = it)) })
        }
        if (state is NoiseControlState.Transparency) {
            val range = caps.ambientLevelRange
            if (caps.has(ambientLevel) && range != null) state.level?.let { add(ControlRow.Level("noise.ambient", "Ambient level", range, it, "$it", HeadphoneCommand::SetAmbientLevel)) }
            if (caps.has(ambientVoiceFocus)) add(ControlRow.Toggle("noise.voice", "Focus on voices", state.voiceFocus == true, HeadphoneCommand::SetVoiceFocus))
        }
    }

    private fun strength(level: Int, range: IntRange) = when (level) {
        range.first -> "Light"
        range.last -> "Strong"
        else -> if (range.count() == 3) "Medium" else "$level"
    }

    private fun sound(caps: HeadphoneCapabilities, now: HeadphoneSnapshot) = buildList {
        val eq = now.equalizer
        if (caps.has(equalizerPresets) && caps.equalizerPresets.isNotEmpty()) {
            add(choice("eq.preset", "Equalizer", caps.equalizerPresets.map { ControlRow.Option(it.title, HeadphoneCommand.SetEqualizerPreset(it.id)) }, caps.equalizerPresets.indexOfFirst { it.id == eq?.preset }))
        }
        val range = caps.equalizerRange
        if (caps.has(customEqualizer) && range != null && caps.equalizerBandLabels.isNotEmpty()) addAll(bands(caps.equalizerBandLabels, range, eq, caps.equalizerPresets.isNotEmpty()))
        if (caps.has(ultMode)) add(choice("ult", "ULT bass", UltMode.entries.map { ControlRow.Option(it.title, HeadphoneCommand.SetUltMode(it)) }, UltMode.entries.indexOf(now.ultMode)))
        caps.bassBoostRange?.let { bass ->
            if (caps.has(bassBoost)) now.bassBoostLevel?.let { add(ControlRow.Level("bass", "Dynamic bass", bass, it, signed(it), HeadphoneCommand::SetBassBoostLevel)) }
        }
        if (caps.has(spatialAudio)) {
            val modes = caps.spatialAudioModes
            if (modes.size == 2) add(ControlRow.Toggle("spatial", "Spatial sound", now.spatialAudio?.let { it != SpatialAudioMode.off } == true) { HeadphoneCommand.SetSpatialAudio(modes[if (it) 1 else 0]) })
            else add(choice("spatial", "Spatial sound", modes.map { ControlRow.Option(it.title, HeadphoneCommand.SetSpatialAudio(it)) }, modes.indexOf(now.spatialAudio)))
        }
        if (caps.has(codecPriority)) now.codecInfo?.prioritizeQuality?.let {
            add(choice("codec", "Connection", listOf(ControlRow.Option("Sound quality", HeadphoneCommand.SetCodecPriority(true)), ControlRow.Option("Stability", HeadphoneCommand.SetCodecPriority(false))), if (it) 0 else 1))
        }
        if (caps.has(upscaling)) now.upscalingEnabled?.let { add(ControlRow.Toggle("upscaling", "DSEE upscaling", it, HeadphoneCommand::SetUpscaling)) }
        if (caps.has(lowLatencyMode)) now.lowLatency?.let { add(ControlRow.Toggle("latency", "Game mode (less delay)", it, HeadphoneCommand::SetLowLatency)) }
    }

    /** AnyPods' own profiles, then each band. While a preset of the headset's own is in charge, no profile is selected. */
    private fun bands(labels: List<String>, range: IntRange, eq: EqualizerState?, hasPresets: Boolean) = buildList {
        val gains = labels.indices.map { eq?.bands?.getOrNull(it) ?: 0 }
        val frequencies = SoundProfile.frequencies(labels)
        val active = if (hasPresets && eq?.preset?.startsWith("custom") != true) null else SoundProfile.matching(gains, frequencies, range)
        add(choice("eq.profile", "Sound profile", SoundProfile.all.map { ControlRow.Option(it.title, HeadphoneCommand.SetEqualizerBands(it.gains(frequencies, range))) }, SoundProfile.all.indexOf(active)).copy(none = if (hasPresets && eq?.preset?.startsWith("custom") != true) "–" else "Custom"))
        labels.forEachIndexed { i, label ->
            add(ControlRow.Level("eq.band.$i", label, range, gains[i], signed(gains[i])) { v -> HeadphoneCommand.SetEqualizerBands(gains.mapIndexed { n, g -> (if (n == i) v else g).toDouble() }) })
        }
    }

    private fun buttons(caps: HeadphoneCapabilities, now: HeadphoneSnapshot) = buildList {
        if (caps.has(gestureConfiguration)) for (key in caps.buttonCapabilities) {
            val several = caps.buttonCapabilities.count { it.side == key.side } > 1
            val name = if (key.keyID == "nc_amb_button") "NC/AMB button" else key.side.title + if (several) ", ${key.input.title.lowercase()}" else ""
            val options = key.presets
            val keyID = key.keyID
            val current = keyID?.let { now.buttonPresets?.get(it) }
            if (options != null && keyID != null) {
                add(choice("button.${key.id}", name, options.map { ControlRow.Option(it.title, HeadphoneCommand.SetButtonPreset(keyID, it.id)) }, options.indexOfFirst { it.id == current }))
                for (own in options.firstOrNull { it.id == current }?.customizableGestures.orEmpty()) add(gesture(key, name, own.gesture, own.allowedActions, now))
            } else {
                for (g in key.gestures) add(gesture(key, name, g, key.allowedActions, now))
            }
        }
        if (caps.has(buttonSoundEffects)) for (slot in now.ultButton.orEmpty()) {
            add(ControlRow.Toggle("ultbutton.${slot.id}", "ULT button includes ${slot.title}", slot.enabled) { HeadphoneCommand.SetButtonSoundEffect(slot.id, it) })
        }
    }

    private fun gesture(key: ButtonCapability, name: String, gesture: ControlGesture, actions: List<ButtonAction>, now: HeadphoneSnapshot): ControlRow {
        val current = now.buttonBindings?.firstOrNull { it.side == key.side && it.input == key.input && it.gesture == gesture }?.action
        val all = if (current == null || current in actions) actions else listOf(current) + actions
        return choice("button.${key.id}.$gesture", "$name: ${gesture.title(key.input).lowercase()}",
            all.map { ControlRow.Option(it.title, HeadphoneCommand.SetButtonBinding(ButtonBinding(key.side, key.input, gesture, it))) }, all.indexOf(current))
    }

    private fun devices(caps: HeadphoneCapabilities, now: HeadphoneSnapshot) = buildList {
        val state = now.multipoint
        if (!caps.has(multipoint) || state == null) return@buildList
        add(ControlRow.Toggle("multipoint", "Connect to two devices", state.enabled, HeadphoneCommand::SetMultipointEnabled))
        for (d in state.devices) {
            val name = d.name.ifBlank { d.id }
            fun action(kind: MultipointAction, title: String, confirm: String? = null) =
                ControlRow.Action("host.${d.id}.$kind", title, HeadphoneCommand.Multipoint(kind, d.id), confirm)
            add(ControlRow.Info("host.${d.id}", name, if (d.isCurrentSource) "Playing" else if (d.connected) "Connected" else "Not connected"))
            if (!d.connected) {
                add(action(MultipointAction.connect, "Connect $name"))
                add(action(MultipointAction.forget, "Forget $name", "The headphones will have to be paired with $name again."))
            } else {
                add(action(MultipointAction.disconnect, "Disconnect $name", "If $name is this TV, the sound comes back to the TV's own speakers."))
            }
        }
    }

    private fun settings(caps: HeadphoneCapabilities, now: HeadphoneSnapshot) = buildList {
        if (caps.has(speakToChat)) now.speakToChat?.let { add(ControlRow.Toggle("speak", "Speak-to-Chat", it, HeadphoneCommand::SetSpeakToChat)) }
        if (caps.has(automaticPowerOff) && caps.autoPowerOffOptions.isNotEmpty()) {
            val minutes: List<Int?> = listOf<Int?>(null) + caps.autoPowerOffOptions
            add(choice("autooff", "Turn off when not worn", minutes.map { ControlRow.Option(duration(it), HeadphoneCommand.SetAutomaticPowerOff(it)) }, minutes.indexOf(now.autoPowerOffMinutes)))
        }
        if (caps.has(safeListening)) now.safeListening?.let { add(ControlRow.Toggle("limit", "Limit loud volume", it.limitEnabled) { on -> HeadphoneCommand.SetSafeListeningLimit(on, null) }) }
        now.wearStatus?.takeIf { it != WearStatus.unknown }?.let { add(ControlRow.Info("wear", "Worn", worn(it))) }
        (now.firmwareVersion ?: now.identity.firmwareVersion)?.let { add(ControlRow.Info("firmware", "Firmware", it)) }
    }

    private fun duration(minutes: Int?) = when {
        minutes == null -> "Never"
        minutes % 60 == 0 -> if (minutes == 60) "After 1 hour" else "After ${minutes / 60} hours"
        else -> "After $minutes minutes"
    }

    private fun worn(status: WearStatus) = when (status) {
        WearStatus.worn -> "Yes"
        WearStatus.leftOnly -> "Left only"
        WearStatus.rightOnly -> "Right only"
        WearStatus.inCase -> "In the case"
        else -> "No"
    }
}
