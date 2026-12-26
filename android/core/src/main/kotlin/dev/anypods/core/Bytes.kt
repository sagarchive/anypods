package dev.anypods.core

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import kotlin.math.abs
import kotlin.math.floor

/** Protocol payloads are unsigned bytes, held as `IntArray` so that comparisons with 0x80 and up mean what they say. */
fun bytes(vararg values: Int): IntArray = values
fun ByteArray.unsigned(): IntArray = IntArray(size) { this[it].toInt() and 0xFF }
fun IntArray.wire(): ByteArray = ByteArray(size) { this[it].toByte() }

/** One byte read as a signed number. */
fun signed(value: Int): Int = value.toByte().toInt()

/** A number as one signed byte, limited to what fits. */
fun signedByte(value: Int): Int = value.coerceIn(-128, 127) and 0xFF

fun IntArray.text(from: Int, length: Int): String = String(copyOfRange(from, from + length).wire(), Charsets.UTF_8)

/** `null` when the bytes are not valid UTF-8. */
fun IntArray.strictText(from: Int, length: Int): String? = try {
    Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(copyOfRange(from, from + length).wire())).toString()
} catch (_: CharacterCodingException) { null }

fun hex2(value: Int): String = "%02X".format(value)

/** Halves go away from zero, as in Swift. `roundToInt` would send -2.5 to -2 and 2.5 to 3. */
fun roundAway(value: Double): Int = (floor(abs(value) + 0.5) * (if (value < 0) -1 else 1)).toInt()
