package dev.anypods.core

import kotlin.math.abs
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sqrt

/** A ready-made sound, turned into gains for whatever bands the headset has. Mirrors SoundProfile.swift. */
class SoundProfile private constructor(val id: String, val title: String, private val shape: List<Filter>) {
    private enum class Type { lowShelf, peaking, highShelf }
    private class Filter(val hz: Double, val gainDb: Double, val q: Double, val type: Type) {
        fun responseDb(at: Double): Double {
            val a = 10.0.pow(gainDb / 40)
            val w = at / hz
            val s = sqrt(a) / q
            return 10 * log10(when (type) {
                Type.peaking -> mag2(1.0, a / q, 1.0, w) / mag2(1.0, 1 / (a * q), 1.0, w)
                Type.lowShelf -> a * a * mag2(1.0, s, a, w) / mag2(a, s, 1.0, w)
                Type.highShelf -> a * a * mag2(a, s, 1.0, w) / mag2(1.0, s, a, w)
            })
        }

        private fun mag2(a: Double, b: Double, c: Double, w: Double): Double {
            val re = c - a * w * w
            val im = b * w
            return re * re + im * im
        }
    }

    /** Gains for these bands, scaled as one so that the shape survives a narrow range. */
    fun gains(frequencies: List<Double>, range: IntRange): List<Double> {
        val raw = frequencies.map { hz -> shape.sumOf { it.responseDb(hz) } }
        val fit = raw.fold(1.0) { factor, g ->
            val limit = (if (g > 0) range.last else -range.first).toDouble()
            if (g == 0.0 || limit <= 0) factor else min(factor, limit / abs(g))
        }
        return raw.map { min(max(roundAway(it * fit).toDouble(), range.first.toDouble()), range.last.toDouble()) }
    }

    companion object {
        val all = listOf(
            SoundProfile("flat", "Flat", emptyList()),
            SoundProfile("bass", "Bass", listOf(Filter(105.0, 6.0, 0.7, Type.lowShelf))),
            SoundProfile("warm", "Warm", listOf(Filter(200.0, 3.0, 0.7, Type.lowShelf), Filter(6000.0, -2.0, 0.7, Type.highShelf))),
            SoundProfile("vocal", "Vocal", listOf(Filter(150.0, -2.0, 0.7, Type.lowShelf), Filter(2500.0, 3.0, 0.9, Type.peaking))),
            SoundProfile("bright", "Bright", listOf(Filter(5000.0, 4.0, 0.7, Type.highShelf))),
        )

        fun matching(gains: List<Int>, frequencies: List<Double>, range: IntRange): SoundProfile? =
            all.firstOrNull { p -> p.gains(frequencies, range).map { it.toInt() } == gains }

        /** Frequencies for a headset's bands. One without a number ("Clear Bass") borrows a spot below the next band. */
        fun frequencies(labels: List<String>): List<Double> = labels.mapIndexed { i, label ->
            frequency(label) ?: max((labels.drop(i + 1).firstNotNullOfOrNull(::frequency) ?: 1000.0) / 4, 40.0)
        }

        /** "62 Hz", "2.5 kHz" or "Clear Bass" (no number, so no frequency). */
        fun frequency(label: String): Double? {
            val value = label.filter { it.isDigit() || it == '.' }.toDoubleOrNull() ?: return null
            return when {
                label.contains("khz", ignoreCase = true) -> value * 1000
                label.contains("hz", ignoreCase = true) -> value
                else -> null
            }
        }
    }
}
