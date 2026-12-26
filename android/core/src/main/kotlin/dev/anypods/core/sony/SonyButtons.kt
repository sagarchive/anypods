package dev.anypods.core.sony

import dev.anypods.core.*
import dev.anypods.core.sony.SonyCommand.Companion.t1

/** Touch and button assignment. Mirrors SonyButtons.swift. */
object SonyButtons {
    const val STANDARD = 0x03
    const val LIMITED = 0x0E

    /** What the headset says a key can do. */
    data class Key(val key: Int, val hardware: Int, val defaultPreset: Int, val presets: List<Preset>) {
        val keyID get() = keyID(key)
        val side get() = when (key) { 0 -> ControlSide.left; 1 -> ControlSide.right; else -> ControlSide.headset }
        val input get() = if (hardware == 1) ControlInput.button else ControlInput.touchSurface
    }
    data class Preset(val byte: Int, val fixed: List<Assignment>, val custom: List<CustomAction>)
    data class Assignment(val gesture: Int, val function: Int)
    data class CustomAction(val gesture: Int, val default: Int, val allowed: List<Int>)
    /** The user's own gestures for one key. */
    data class Override(val preset: Int, val actions: List<Assignment>)

    fun getKeys(type: Int) = t1(0xF0, type)
    fun getPresets(type: Int) = t1(0xF6, type)
    fun setPresets(type: Int, presets: List<Int>) = t1(0xF8, type, presets.size, *presets.toIntArray())
    fun getOverrides(type: Int) = t1(0xFA, type)

    fun setOverrides(type: Int, all: List<Override>): SonyCommand {
        val body = all.flatMap { o -> listOf(o.preset, o.actions.size) + o.actions.flatMap { listOf(it.gesture, it.function) } }
        return t1(0xFC, type, all.size, *body.toIntArray())
    }

    private class CutShort : Exception()
    private class Reader(private val p: IntArray, private var i: Int) {
        fun next(): Int = p.getOrNull(i++) ?: throw CutShort()
        fun assignments(count: Int) = List(count) { Assignment(next(), next()) }
    }

    private fun <T> read(p: IntArray, vararg opcodes: Int, body: Reader.() -> T): T? {
        if (p.size < 3 || p[0] !in opcodes || (p[1] != STANDARD && p[1] != LIMITED)) return null
        return try { Reader(p, 2).body() } catch (_: CutShort) { null }
    }

    fun keys(p: IntArray): List<Key>? = read(p, 0xF1) {
        List(next()) {
            val key = next(); val hardware = next(); val default = next()
            Key(key, hardware, default, List(next()) {
                val byte = next(); val fixed = next(); val custom = next()
                Preset(byte, assignments(fixed), List(custom) { CustomAction(next(), next(), List(next()) { next() }) })
            })
        }
    }

    fun assigned(p: IntArray): List<Int>? = read(p, 0xF7, 0xF9) { List(next()) { next() } }
    fun overrides(p: IntArray): List<Override>? = read(p, 0xFB, 0xFD) { List(next()) { Override(next(), assignments(next())) } }

    fun isCustom(preset: Int) = preset == 0x71 || preset == 0x72

    fun capability(key: Key): ButtonCapability {
        val options = key.presets.map { p ->
            ButtonPresetOption(
                presetID(p.byte), presetTitle(p.byte), p.fixed.associate { gesture(it.gesture) to action(it.function) },
                p.custom.map { ButtonGestureConstraint(gesture(it.gesture), action(it.default), it.allowed.map(::action)) },
            )
        }
        return ButtonCapability(
            key.side, key.input,
            gestures = options.flatMap { o -> o.fixedBindings.keys + o.customizableGestures.map { it.gesture } }.distinct().sortedBy { it.name },
            allowedActions = options.flatMap { o -> o.customizableGestures.flatMap { it.allowedActions } }.distinct(),
            keyID = key.keyID, presets = options, defaultPresetID = presetID(key.defaultPreset),
        )
    }

    private fun keyID(key: Int) = when (key) {
        0x00 -> "left_side"
        0x01 -> "right_side"
        0x02 -> "custom_key"
        0x03 -> "c_key"
        0x04 -> "nc_amb_key"
        0x05 -> "nc_ambient_key"
        else -> "key_0x%02x".format(key)
    }

    fun gesture(byte: Int) = when (byte) {
        0x01 -> ControlGesture.doubleTap
        0x02 -> ControlGesture.tripleTap
        0x03 -> ControlGesture.repeatTap
        0x10, 0x22 -> ControlGesture.hold
        0x11 -> ControlGesture.doubleTapHold
        0x21 -> ControlGesture.longPress
        else -> ControlGesture.singleTap
    }

    fun gestureByte(gesture: ControlGesture): Int? = when (gesture) {
        ControlGesture.singleTap -> 0x00
        ControlGesture.doubleTap -> 0x01
        ControlGesture.tripleTap -> 0x02
        ControlGesture.repeatTap -> 0x03
        ControlGesture.hold -> 0x10
        ControlGesture.doubleTapHold -> 0x11
        ControlGesture.longPress -> 0x21
        else -> null
    }

    private val presetTable = mapOf(
        0x00 to ("ambient_sound_control" to "Ambient Sound Control"), 0x10 to ("volume_control" to "Volume Control"),
        0x20 to ("playback_control" to "Playback Control"), 0x21 to ("track_control" to "Track Control"),
        0x30 to ("voice_recognition" to "Voice Recognition"), 0x31 to ("google_assist" to "Google Assistant"),
        0x32 to ("amazon_alexa" to "Amazon Alexa"), 0x35 to ("ambient_quick_access" to "Ambient & Quick Access"),
        0x36 to ("quick_access" to "Quick Access"), 0x38 to ("teams" to "Microsoft Teams"), 0x45 to ("ambient_mic" to "Ambient & Mic"),
        0x47 to ("ambient_listening_mode" to "Ambient & Listening Mode"), 0x70 to ("chat_mix" to "Chat Mix"),
        0x71 to ("custom1" to "Custom 1"), 0x72 to ("custom2" to "Custom 2"), 0xFF to ("no_function" to "Not Assigned"),
    )
    fun presetID(byte: Int) = presetTable[byte]?.first ?: "0x%02x".format(byte)
    private fun presetTitle(byte: Int) = presetTable[byte]?.second ?: "Preset 0x%02X".format(byte)
    fun presetByte(id: String): Int? = presetTable.entries.firstOrNull { it.value.first == id }?.key
        ?: id.lowercase().takeIf { it.startsWith("0x") }?.drop(2)?.toIntOrNull(16)?.takeIf { it in 0..255 }

    private const val OWN = "sony_fn_0x"
    private val known = mapOf(
        0x00 to ButtonAction.none, 0x01 to ButtonAction.noiseControlCycle, 0x20 to ButtonAction.playPause, 0x21 to ButtonAction.nextTrack,
        0x22 to ButtonAction.previousTrack, 0x23 to ButtonAction.volumeUp, 0x24 to ButtonAction.volumeDown, 0x30 to ButtonAction.voiceAssistant,
        0x43 to ButtonAction.quickAccess, 0x57 to ButtonAction.ambientSoundControl, 0x70 to ButtonAction.muteMicrophone,
    )
    private val ownTitles = mapOf(
        0x02 to "NC / Ambient", 0x03 to "NC / Off", 0x04 to "Ambient / Off", 0x10 to "Quick Attention", 0x11 to "NC Optimizer",
        0x42 to "Spotify Tap", 0x44 to "Quick Access 2", 0x50 to "NC / Ambient / Off",
    )
    fun action(function: Int): ButtonAction =
        known[function] ?: ButtonAction.custom(OWN + "%02x".format(function), ownTitles[function] ?: "Function 0x%02X".format(function))
    fun functionByte(action: ButtonAction): Int? = known.entries.firstOrNull { it.value == action }?.key
        ?: action.customID?.takeIf { it.startsWith(OWN) }?.removePrefix(OWN)?.toIntOrNull(16)

    // The physical NC/AMB button: which modes it cycles through

    const val CYCLE = 0x30
    const val CYCLE_KEY = "nc_amb_button"
    private val cycles = mapOf(
        1 to ("nc_asm_off" to "Noise Cancel · Transparency · Off"), 2 to ("nc_asm" to "Noise Cancel · Transparency"),
        3 to ("nc_off" to "Noise Cancel · Off"), 4 to ("asm_off" to "Transparency · Off"),
    )
    val getCycle = t1(0x66, CYCLE)
    fun setCycle(byte: Int) = t1(0x68, CYCLE, byte)
    fun cycle(p: IntArray): Int? = if (p.size < 3 || (p[0] != 0x67 && p[0] != 0x69) || p[1] != CYCLE) null else p[2].takeIf(cycles::containsKey)
    fun cycleID(byte: Int) = cycles.getValue(byte).first
    fun cycleByte(id: String): Int? = cycles.entries.firstOrNull { it.value.first == id }?.key
    val cycleCapability = ButtonCapability(
        ControlSide.headset, ControlInput.button, listOf(ControlGesture.shortPress), cycles.keys.map(::action), keyID = CYCLE_KEY,
        presets = cycles.map { (byte, name) -> ButtonPresetOption(name.first, name.second, mapOf(ControlGesture.shortPress to action(byte))) },
        defaultPresetID = "nc_asm_off",
    )
}
