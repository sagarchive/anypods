package dev.anypods.core

/**
 * What the user changed and the headset has not confirmed yet. The screen shows [shown], so a change is visible at once and
 * quick changes build on each other: raising one equalizer band and then the next must not put the first one back.
 *
 * Only for use on one thread.
 */
class PendingChanges {
    private val unsent = LinkedHashMap<String, HeadphoneCommand>()
    private val sent = ArrayList<HeadphoneCommand>()

    /** Later values of the same control replace earlier unsent ones: holding a key down is one write, not twenty. */
    fun add(command: HeadphoneCommand) {
        unsent.remove(command.control)
        unsent[command.control] = command
    }

    /** What has to be sent now, in the order the user did it. Each has to come back through [done]. */
    fun take(): List<HeadphoneCommand> = unsent.values.toList().also { sent += it; unsent.clear() }
    fun done(command: HeadphoneCommand) { sent.remove(command) }
    fun clear() { unsent.clear(); sent.clear() }

    fun shown(real: HeadphoneSnapshot): HeadphoneSnapshot = (sent + unsent.values).fold(real) { state, command -> state.after(command) }
}

/** The control a command belongs to. */
private val HeadphoneCommand.control: String get() = when (this) {
    is HeadphoneCommand.SetEqualizerPreset, is HeadphoneCommand.SetEqualizerBands -> "equalizer"
    is HeadphoneCommand.SetNoiseMode, is HeadphoneCommand.SetNoiseState -> "noise"
    is HeadphoneCommand.SetButtonBinding -> "button." + binding.id
    is HeadphoneCommand.SetButtonPreset -> "button.$keyID"
    is HeadphoneCommand.SetButtonSoundEffect -> "effect.$id"
    is HeadphoneCommand.Multipoint -> "host.$deviceID"
    else -> javaClass.name
}

/** The state this command is meant to lead to. What the headset really did replaces it a moment later. */
fun HeadphoneSnapshot.after(command: HeadphoneCommand): HeadphoneSnapshot = when (command) {
    is HeadphoneCommand.SetNoiseMode ->
        if (command.mode == noiseMode) this else copy(noiseMode = command.mode, noiseState = NoiseControlState.from(command.mode))
    is HeadphoneCommand.SetNoiseState -> {
        val wanted = command.state
        val before = noiseState
        val merged = if (wanted is NoiseControlState.Anc && before is NoiseControlState.Anc) {
            NoiseControlState.Anc(wanted.level ?: before.level, wanted.adaptive ?: before.adaptive, wanted.windReduction ?: before.windReduction)
        } else wanted
        copy(noiseMode = merged.primaryMode.takeIf { it != NoiseControlMode.windReduction } ?: noiseMode, noiseState = merged)
    }
    is HeadphoneCommand.SetAmbientLevel -> copy(noiseState = (noiseState as? NoiseControlState.Transparency)?.copy(level = command.level) ?: noiseState)
    is HeadphoneCommand.SetVoiceFocus -> copy(noiseState = (noiseState as? NoiseControlState.Transparency)?.copy(voiceFocus = command.on) ?: noiseState)
    is HeadphoneCommand.SetLowLatency -> copy(lowLatency = command.on)
    is HeadphoneCommand.SetEqualizerPreset -> copy(equalizer = EqualizerState(command.id, equalizer?.bands.orEmpty()))
    is HeadphoneCommand.SetEqualizerBands -> copy(equalizer = EqualizerState("custom", command.gains.map(::roundAway)))
    is HeadphoneCommand.SetUltMode -> copy(ultMode = command.mode)
    is HeadphoneCommand.SetButtonSoundEffect -> copy(ultButton = ultButton?.map { if (it.id == command.id) it.copy(enabled = command.on) else it })
    is HeadphoneCommand.SetButtonPreset -> copy(buttonPresets = buttonPresets.orEmpty() + (command.keyID to command.presetID))
    is HeadphoneCommand.SetButtonBinding -> copy(buttonBindings = buttonBindings.orEmpty().filter { it.id != command.binding.id } + command.binding)
    is HeadphoneCommand.SetMultipointEnabled -> copy(multipoint = multipoint?.copy(enabled = command.on))
    is HeadphoneCommand.SetSpeakToChat -> copy(speakToChat = command.on)
    is HeadphoneCommand.SetAutomaticPowerOff -> copy(autoPowerOffMinutes = command.minutes)
    is HeadphoneCommand.SetSafeListeningLimit -> copy(safeListening = safeListening?.copy(limitEnabled = command.on))
    is HeadphoneCommand.SetCodecPriority -> copy(codecInfo = codecInfo?.copy(prioritizeQuality = command.prioritizeQuality))
    is HeadphoneCommand.SetUpscaling -> copy(upscalingEnabled = command.on)
    is HeadphoneCommand.SetSpatialAudio -> copy(spatialAudio = command.mode)
    is HeadphoneCommand.SetBassBoostLevel -> copy(bassBoostLevel = command.level)
    else -> this   // connecting another device and the like: only the headset knows how that ends
}
