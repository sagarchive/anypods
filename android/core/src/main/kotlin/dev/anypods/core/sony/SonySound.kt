package dev.anypods.core.sony

import dev.anypods.core.EqualizerState
import dev.anypods.core.NoiseControlMode
import dev.anypods.core.SoundEffectSlot
import dev.anypods.core.UltMode
import dev.anypods.core.bytes
import dev.anypods.core.sony.SonyCommand.Companion.flag
import dev.anypods.core.sony.SonyCommand.Companion.t1
import dev.anypods.core.text

/** Noise control, equalizer and ULT. Mirrors SonyV2Protocol.swift and SonyEqualizer.swift. */
object SonySound {
    // Noise control: 68 17 01 <on> <ambient> <voice> <level>

    const val NOISE = 0x17
    val ambientLevels = 0..20
    data class Noise(val mode: NoiseControlMode, val level: Int, val voiceFocus: Boolean)
    val getNoise = t1(0x66, NOISE)

    fun setNoise(mode: NoiseControlMode, level: Int, voice: Boolean): SonyCommand {
        val ambient = mode == NoiseControlMode.transparency
        return t1(0x68, NOISE, 1, if (mode == NoiseControlMode.off) 0 else 1, if (ambient) 1 else 0, if (voice) 1 else 0,
            if (ambient) level.coerceIn(ambientLevels) else 0)
    }

    /** Works on replies (67) and on the headset's own announcements (69). */
    fun noise(p: IntArray): Noise? {
        if (p.size < 7 || (p[0] != 0x67 && p[0] != 0x69) || p[1] != NOISE || p[2] != 1) return null
        val mode = if (p[3] == 0) NoiseControlMode.off else if (p[4] != 0) NoiseControlMode.transparency else NoiseControlMode.noiseCancellation
        return Noise(mode, p[6], p[5] != 0)
    }

    // Equalizer

    const val PLAIN = 0x00
    const val WITH_ULT = 0x03
    const val ULT_BUTTON = 0x40
    const val CUSTOM = 0xA0
    val defaultBands = listOf("Bass", "400 Hz", "1 kHz", "2.5 kHz", "6.3 kHz", "16 kHz")
    val hiddenPresets = setOf("relaxed", "0xa1", "0xa2")
    class Named(val id: String, val title: String, val byte: Int)
    val presets = listOf(
        Named("off", "Off", 0x00), Named("bright", "Bright", 0x10), Named("excited", "Excited", 0x11), Named("mellow", "Mellow", 0x12),
        Named("relaxed", "Relaxed", 0x13), Named("vocal", "Vocal", 0x14), Named("treble", "Treble Boost", 0x15),
        Named("bass", "Bass Boost", 0x16), Named("speech", "Speech", 0x17), Named("custom", "Custom", CUSTOM),
    )
    private val effects = listOf(
        Named("off", "Off", 0), Named("ult", "ULT", 1), Named("ult1", "ULT 1", 2), Named("ult2", "ULT 2", 3),
        Named("custom", "Custom", 4), Named("flat", "Flat", 5), Named("live", "Live", 6),
    )

    fun presetID(byte: Int) = presets.firstOrNull { it.byte == byte }?.id ?: "0x%02x".format(byte)

    data class Preset(val byte: Int, val name: String) {
        val title get() = presets.firstOrNull { it.byte == byte }?.title ?: name.ifEmpty { "Preset 0x%02X".format(byte) }
    }

    data class Capability(val type: Int, val bandCount: Int, val levelSteps: Int, val ultLevels: Int, val presets: List<Preset>) {
        val offset get() = maxOf(0, (levelSteps - 1) / 2)
        val customPreset get() = (0xA0..0xA5).firstOrNull { byte -> presets.any { it.byte == byte } }
    }

    fun getCapability(type: Int) = t1(0x50, type)
    fun getBandLabels(type: Int) = t1(0x5A, type)
    fun getParam(type: Int) = t1(0x56, type)

    fun capability(p: IntArray): Capability? {
        if (p.size < 5 || p[0] != 0x51 || p[2] == 0 || p[3] == 0) return null
        val ult = p[1] == WITH_ULT
        if (!ult && p[1] != PLAIN || ult && p.size < 6) return null
        var i = if (ult) 6 else 5
        val list = List(p[i - 1]) {
            if (i + 2 > p.size || i + 2 + p[i + 1] > p.size) return null
            Preset(p[i], p.text(i + 2, p[i + 1])).also { i += 2 + p[i + 1] }
        }
        return Capability(p[1], p[2], p[3], if (ult) p[4] else 0, list)
    }

    fun bandLabels(p: IntArray): List<String>? {
        if (p.size < 3 || p[0] != 0x5B || p[2] == 0 || p.size < 3 + p[2] * 3) return null
        return List(p[2]) { n ->
            val at = 3 + n * 3
            val value = p[at + 1] shl 8 or p[at + 2]
            when {
                p[at] == 0x10 && value == 1 -> "Clear Bass"
                p[at] == 0x01 -> hertz(value)
                p[at] == 0x02 -> "$value kHz"
                else -> "Band ${n + 1}"
            }
        }
    }

    private fun hertz(hz: Int) = when {
        hz < 1000 -> "$hz Hz"
        hz % 1000 == 0 -> "${hz / 1000} kHz"
        else -> "%.1f kHz".format(java.util.Locale.ROOT, java.math.BigDecimal(hz / 1000.0).setScale(1, java.math.RoundingMode.HALF_EVEN))
    }

    private fun encode(gains: List<Int>, count: Int, steps: Int): IntArray {
        val offset = maxOf(0, (steps - 1) / 2)
        return IntArray(count) { (gains.getOrElse(it) { 0 }.coerceIn(-offset, offset) + offset).coerceIn(0, maxOf(0, steps - 1)) }
    }

    fun setPreset(byte: Int, ult: UltMode?) = if (ult != null) t1(0x58, WITH_ULT, byte, ult.ordinal, 0) else t1(0x58, PLAIN, byte, 0)

    fun setCustom(byte: Int, ult: UltMode?, gains: List<Int>, count: Int, steps: Int): SonyCommand {
        val bands = encode(gains, count, steps)
        return if (ult != null) t1(0x58, WITH_ULT, byte, ult.ordinal, bands.size, *bands) else t1(0x58, PLAIN, byte, bands.size, *bands)
    }

    fun plain(p: IntArray, steps: Int): EqualizerState? {
        if (p.size < 4 || (p[0] != 0x57 && p[0] != 0x59) || p[1] != PLAIN) return null
        val offset = maxOf(0, (steps - 1) / 2)
        val count = p[3]
        // The WH-ULT900N answers the plain question in the ULT layout: <preset> <ult> <count> <bands>.
        if (p.size >= 5 && p.size == 5 + p[4] && p.size != 4 + count) return EqualizerState(presetID(p[2]), p.drop(5).map { it - offset })
        if (count == 0 || p.size < 4 + count) return null
        return EqualizerState(presetID(p[2]), p.slice(4 until 4 + count).map { it - offset })
    }

    // ULT

    data class Ult(val preset: Int, val mode: UltMode, val rawBands: List<Int>) {
        fun equalizer(steps: Int) = EqualizerState(presetID(preset), rawBands.map { it - maxOf(0, (steps - 1) / 2) })
    }

    fun ult(p: IntArray): Ult? {
        if (p.size < 5 || (p[0] != 0x57 && p[0] != 0x59) || p[1] != WITH_ULT) return null
        val mode = UltMode.entries.getOrNull(p[3]) ?: return null
        if (p.size < 5 + p[4]) return null
        return Ult(p[2], mode, p.slice(5 until 5 + p[4]))
    }

    fun ultButtonMinimum(p: IntArray): Int? = if (p.size >= 4 && p[0] == 0x51 && p[1] == ULT_BUTTON) p[2] else null

    fun ultButton(p: IntArray): List<SoundEffectSlot>? {
        if (p.size < 3 || (p[0] != 0x57 && p[0] != 0x59) || p[1] != ULT_BUTTON || p.size < 3 + p[2] * 2) return null
        return (0 until p[2]).mapNotNull { i ->
            val on = flag(p[4 + i * 2]) ?: return@mapNotNull null
            effects.firstOrNull { it.byte == p[3 + i * 2] }?.let { SoundEffectSlot(it.id, it.title, on) }
        }
    }

    fun setUltButton(slots: List<SoundEffectSlot>): SonyCommand {
        val pairs = slots.mapNotNull { slot -> effects.firstOrNull { it.id == slot.id }?.let { listOf(it.byte, flag(slot.enabled)) } }
        return t1(*(bytes(0x58, ULT_BUTTON, pairs.size) + pairs.flatten()))
    }
}
