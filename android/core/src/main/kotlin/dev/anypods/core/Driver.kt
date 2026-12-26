package dev.anypods.core

sealed interface HeadphoneCommand {
    data class SetNoiseMode(val mode: NoiseControlMode) : HeadphoneCommand
    data class SetNoiseState(val state: NoiseControlState) : HeadphoneCommand
    data class SetAmbientLevel(val level: Int) : HeadphoneCommand
    data class SetVoiceFocus(val on: Boolean) : HeadphoneCommand
    data class SetLowLatency(val on: Boolean) : HeadphoneCommand
    data class SetEqualizerPreset(val id: String) : HeadphoneCommand
    data class SetEqualizerBands(val gains: List<Double>) : HeadphoneCommand
    data class SetUltMode(val mode: UltMode) : HeadphoneCommand
    data class SetButtonSoundEffect(val id: String, val on: Boolean) : HeadphoneCommand
    data class SetButtonPreset(val keyID: String, val presetID: String) : HeadphoneCommand
    data class SetButtonBinding(val binding: ButtonBinding) : HeadphoneCommand
    data class ResetButtonBinding(val side: ControlSide, val input: ControlInput, val gesture: ControlGesture) : HeadphoneCommand
    data class SetMultipointEnabled(val on: Boolean) : HeadphoneCommand
    data class Multipoint(val action: MultipointAction, val deviceID: String) : HeadphoneCommand
    data class SetWearDetection(val on: Boolean) : HeadphoneCommand
    data class SetAutoPause(val on: Boolean) : HeadphoneCommand
    data class SetTouchLock(val on: Boolean) : HeadphoneCommand
    data class SetTouchSensitivity(val level: Int) : HeadphoneCommand
    data class SetVoicePromptLanguage(val id: String) : HeadphoneCommand
    data class SetSpeakToChat(val on: Boolean) : HeadphoneCommand
    data class SetSafeListeningLimit(val on: Boolean, val limit: Int?) : HeadphoneCommand
    data class SetCodecPriority(val prioritizeQuality: Boolean) : HeadphoneCommand
    data class SetUpscaling(val on: Boolean) : HeadphoneCommand
    data class SetSidetoneLevel(val level: Int) : HeadphoneCommand
    data class SetSpatialAudio(val mode: SpatialAudioMode) : HeadphoneCommand
    data class SetBassBoostLevel(val level: Int) : HeadphoneCommand
    data class SetDeviceName(val name: String) : HeadphoneCommand
    data class FindEarbuds(val side: EarbudSide) : HeadphoneCommand
    /** `null` turns the timer off. */
    data class SetAutomaticPowerOff(val minutes: Int?) : HeadphoneCommand
}

sealed class DriverError(message: String) : Exception(message) {
    class UnsupportedCommand(what: String) : DriverError("This headset does not expose: $what")
    class NotConnected : DriverError("The headset is not connected.")
    class MalformedResponse(what: String) : DriverError("The headset returned an invalid response: $what")
    class DeviceRejected(what: String) : DriverError("The headset rejected the command: $what")
    class NotWorn : DriverError("Wear the earbuds to change this")
    class Timeout : DriverError("The headset did not respond before the timeout.")
}

/** An open control channel. `receive` hands over every chunk the headset sends, then `null` once when the link ends. */
interface ByteTransport {
    fun start(receive: (ByteArray?) -> Unit)
    fun send(data: ByteArray)
    fun close()
}

/**
 * One headset protocol. Calls block, so they run on the session's own thread; `onChange` comes from the transport's thread.
 *
 * The Swift drivers are actors with async calls. Here one thread owns the driver and waits, which keeps the same order of
 * bytes on the wire with far less machinery.
 */
interface HeadphoneDriver {
    // Whoever owns a driver calls readSnapshot() after every onChange. It asks the headset only when that is needed.

    /** Opens the conversation and learns the essentials: battery and noise control. */
    fun connect(identity: DeviceIdentity, transport: ByteTransport)
    /** Learns the rest. Separate from [connect] so that the first card does not wait for it. */
    fun completeDiscovery()
    val capabilities: HeadphoneCapabilities
    fun readSnapshot(): HeadphoneSnapshot
    fun perform(command: HeadphoneCommand)
    fun disconnect()
}

class DriverRegistration(
    val id: String,
    val brands: Set<HeadphoneBrand>,
    val serviceUUIDs: List<String>,
    val make: (onChange: (HeadphoneSnapshot) -> Unit, trace: ((String) -> Unit)?) -> HeadphoneDriver,
)

class DriverRegistry(private val registrations: List<DriverRegistration>) {
    data class Match(val registration: DriverRegistration, val serviceUUID: String)

    /** A vendor's own service first; the generic serial port only when the name says which vendor it is. */
    fun resolve(serviceUUIDs: Collection<String>, brand: HeadphoneBrand): Match? {
        val offered = serviceUUIDs.map { it.uppercase() }.toSet()
        for (r in registrations) for (uuid in r.serviceUUIDs) {
            if (uuid.uppercase() != GENERIC_SPP && uuid.uppercase() in offered) return Match(r, uuid.uppercase())
        }
        if (GENERIC_SPP !in offered) return null
        return registrations.firstOrNull { brand in it.brands && it.serviceUUIDs.any { u -> u.uppercase() == GENERIC_SPP } }
            ?.let { Match(it, GENERIC_SPP) }
    }

    /** For a headset whose services Android does not know: what its maker's headsets would offer. Never the generic port. */
    fun guess(brand: HeadphoneBrand): List<Match> = registrations.filter { brand in it.brands }
        .flatMap { r -> r.serviceUUIDs.map { it.uppercase() }.filter { it != GENERIC_SPP }.map { Match(r, it) } }

    companion object {
        const val GENERIC_SPP = "00001101-0000-1000-8000-00805F9B34FB"
    }
}
