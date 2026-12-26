package dev.anypods.core.realme

import dev.anypods.core.ButtonAction
import dev.anypods.core.ButtonBinding
import dev.anypods.core.ControlGesture
import dev.anypods.core.ControlInput
import dev.anypods.core.ControlSide
import dev.anypods.core.DriverError
import dev.anypods.core.EqualizerPreset
import dev.anypods.core.MultipointDevice
import dev.anypods.core.bytes
import dev.anypods.core.hex2
import dev.anypods.core.signed
import dev.anypods.core.signedByte
import dev.anypods.core.strictText
import dev.anypods.core.text
import dev.anypods.core.unsigned

/** Commands and payloads. Mirrors RealmeTLProtocol.swift. */
object RealmeProtocol {
    const val PROTOCOL_VERSION = 0x0100
    const val CAPABILITY = 0x0104
    const val BATTERY = 0x0106
    const val GET_GESTURES = 0x0108
    const val GET_NOISE = 0x010C
    const val GET_SWITCHES = 0x010D
    const val GET_EQ_PRESET = 0x010F
    const val GET_MULTIPOINT = 0x0112
    const val GET_CUSTOM_EQ = 0x0122
    const val GET_DYNAMIC_BASS = 0x0124
    const val SET_GESTURES = 0x0401
    const val SET_SWITCH = 0x0403
    const val SET_NOISE = 0x0404
    const val SET_EQ_PRESET = 0x0406
    const val SET_MULTIPOINT = 0x040B
    const val SET_CUSTOM_EQ = 0x0418
    const val SET_DYNAMIC_BASS = 0x041B
    val noiseQuery = bytes(1)
    val gestureQuery = bytes(0x0E, 0x01, 0x03, 0x04, 0x05, 0x06, 0x0B, 0x0C, 0x08, 0x0D, 0x11, 0x1F, 0x1A, 0x1B, 0x00)

    /** Hardware diagnostics and firmware logging. Never sent, whatever asks for it. */
    private val blocked = setOf(0x012A, 0x0F00, 0x0F01, 0x0F02)

    fun assertAllowed(command: Int) {
        if (command in blocked) throw DriverError.DeviceRejected("Blocked unsafe realme TL opcode 0x%04X".format(command))
    }

    enum class Switch(val id: Int) {
        gameMode(0x08), dualConnection(0x11), highQualityAudio(0x18), windNoiseReduction(0x1A), spatialAudio3D(0x1B), dynamicBass(0x1D)
    }

    fun switchQuery(switches: List<Switch>) = bytes(switches.size) + switches.map { it.id }

    fun switches(d: IntArray): Map<Switch, Boolean>? {
        if (d.size < 2 || d[0] != 0) return null
        val count = d[1]
        if (count == 0 || d.size < 2 + count * 2) return null
        val result = LinkedHashMap<Switch, Boolean>()
        for (i in 0 until count) Switch.entries.firstOrNull { it.id == d[2 + i * 2] }?.let { result[it] = d[3 + i * 2] != 0 }
        return result.ifEmpty { null }
    }

    // Equalizer

    val eqPresets = listOf(
        EqualizerPreset("serenade", "Serenade"), EqualizerPreset("original", "Original"),
        EqualizerPreset("deep_bass", "Deep Bass"), EqualizerPreset("pure_bass", "Pure Bass"),
    )

    /** Any id past the four built-ins is a saved custom profile. */
    fun eqPreset(d: IntArray): String? = if (d.size < 2 || d[0] != 0) null else eqPresets.getOrNull(d[1])?.id ?: "custom"

    fun eqPresetWire(id: String): Int? = eqPresets.indexOfFirst { it.id == id }.takeIf { it >= 0 }
        ?: id.takeIf { it.startsWith("preset_") }?.drop(7)?.toIntOrNull()?.takeIf { it in 0..255 }

    data class CustomEq(
        val isSelected: Boolean, val minDb: Int, val maxDb: Int, val eqID: Int, val name: String,
        val frequencies: List<Int>, val gains: List<Int>,
    )

    val defaultFrequencies = listOf(62, 250, 1000, 4000, 8000, 16000)

    fun customEq(d: IntArray): List<CustomEq>? {
        if (d.size < 2 || d[0] != 0 || d[1] == 0) return null
        var i = 2
        return List(d[1]) {
            if (i + 5 > d.size) return null
            val head = d.copyOfRange(i, i + 5)
            i += 5
            if (i + head[4] + 1 > d.size) return null
            val name = d.strictText(i, head[4]) ?: "Custom"
            i += head[4]
            val bands = d[i]
            i += 1
            if (bands == 0 || i + bands * 3 > d.size) return null
            val at = i
            i += bands * 3
            CustomEq(
                head[0] != 0, signed(head[1]), signed(head[2]), head[3], name,
                List(bands) { b -> d[at + b * 3] or (d[at + b * 3 + 1] shl 8) },
                List(bands) { b -> signed(d[at + b * 3 + 2]) },
            )
        }
    }

    fun setCustomEq(action: Int, p: CustomEq): IntArray {
        val name = p.name.toByteArray().unsigned().take(32)
        var out = bytes(action, signedByte(p.minDb), signedByte(p.maxDb), p.eqID, name.size) + name + p.frequencies.size
        for ((hz, gain) in p.frequencies.zip(p.gains)) {
            out += bytes(hz and 0xFF, hz shr 8, signedByte(minOf(p.maxDb, maxOf(p.minDb, gain))))
        }
        return out
    }

    data class DynamicBass(val min: Int, val max: Int, val current: Int)

    fun dynamicBass(d: IntArray): DynamicBass? =
        if (d.size < 4 || d[0] != 0) null else DynamicBass(signed(d[1]), signed(d[2]), signed(d[3])).takeIf { it.min <= it.max }

    fun setDynamicBass(s: DynamicBass) =
        bytes(signedByte(s.min), signedByte(s.max), signedByte(minOf(s.max, maxOf(s.min, s.current))))

    // Gestures

    val allowedActions = with(ButtonAction) {
        listOf(none, playPause, voiceAssistant, previousTrack, nextTrack, noiseControlCycle, volumeUp, volumeDown, lowLatencyToggle)
    }
    private val sides = mapOf(1 to ControlSide.left, 2 to ControlSide.right, 4 to ControlSide.both)
    private val inputs = mapOf(1 to ControlInput.touchSurface, 4 to ControlInput.button)
    private val gestures = mapOf(
        1 to ControlGesture.singleTap, 2 to ControlGesture.doubleTap, 3 to ControlGesture.tripleTap, 4 to ControlGesture.hold,
        5 to ControlGesture.doubleTapHold, 6 to ControlGesture.swipeUp,
    )
    private val actions = mapOf(
        0x00 to ButtonAction.none, 0x01 to ButtonAction.playPause, 0x03 to ButtonAction.voiceAssistant, 0x04 to ButtonAction.voiceAssistant,
        0x05 to ButtonAction.previousTrack, 0x06 to ButtonAction.nextTrack, 0x08 to ButtonAction.noiseControlCycle,
        0x0B to ButtonAction.volumeUp, 0x0C to ButtonAction.volumeDown, 0x0D to ButtonAction.lowLatencyToggle,
    )

    fun action(id: Int): ButtonAction = actions[id] ?: ButtonAction.custom("0x${hex2(id)}", "Action 0x${hex2(id)}")

    fun actionWire(action: ButtonAction): Int? {
        val custom = action.customID
        if (custom != null) {
            return (if (custom.lowercase().startsWith("0x")) custom.drop(2).toIntOrNull(16) else custom.toIntOrNull())?.takeIf { it in 0..255 }
        }
        if (action == ButtonAction.ambientSoundControl) return 0x08
        return actions.entries.firstOrNull { it.value == action }?.key
    }

    fun gestures(d: IntArray): List<ButtonBinding>? {
        if (d.size < 2 || d[0] != 0 || d[1] == 0 || d.size < 2 + d[1] * 4) return null
        return List(d[1]) { 2 + it * 4 }.mapNotNull { at ->
            ButtonBinding(
                sides[d[at]] ?: return@mapNotNull null, inputs[d[at + 1]] ?: return@mapNotNull null,
                gestures[d[at + 2]] ?: return@mapNotNull null, action(d[at + 3]),
            )
        }
    }

    fun setGesture(b: ButtonBinding): IntArray? {
        val side = sides.entries.firstOrNull { it.value == b.side }?.key
        val input = if (b.input == ControlInput.pinchStem) 1 else inputs.entries.firstOrNull { it.value == b.input }?.key
        val gesture = when (b.gesture) {
            ControlGesture.longPress -> 4
            ControlGesture.swipeDown -> 6
            else -> gestures.entries.firstOrNull { it.value == b.gesture }?.key
        }
        return bytes(1, side ?: return null, input ?: return null, gesture ?: return null, actionWire(b.action) ?: return null)
    }

    // Multipoint: <mac, reversed> <entry length> <connection state> <flag> <name length> <name>

    fun multipoint(d: IntArray): List<MultipointDevice>? {
        if (d.size < 2 || d[0] != 0) return null
        val devices = ArrayList<MultipointDevice>()
        var i = 2
        repeat(d[1]) {
            if (i + 10 > d.size || i + 10 + d[i + 9] > d.size) return devices
            val state = d[i + 7]
            devices += MultipointDevice(
                id = d.copyOfRange(i, i + 6).reversed().joinToString(":", transform = ::hex2),
                name = d.strictText(i + 10, d[i + 9]) ?: "Bluetooth Device",
                connected = state != 0,
                isCurrentSource = d[i + 8] and 1 != 0 || state == 2,
            )
            i += 10 + d[i + 9]
        }
        return devices
    }

    fun multipointAction(mac: String, action: Int): IntArray? {
        val digits = mac.replace(":", "").replace("-", "")
        if (digits.length != 12) return null
        val address = digits.chunked(2).map { it.toIntOrNull(16) ?: return null }
        return bytes(1) + address.reversed() + action
    }
}
