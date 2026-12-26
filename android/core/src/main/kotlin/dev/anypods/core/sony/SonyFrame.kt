package dev.anypods.core.sony

import dev.anypods.core.DriverError
import dev.anypods.core.bytes
import dev.anypods.core.hex2
import dev.anypods.core.unsigned
import dev.anypods.core.wire

/** One message on Sony's link: start, type, sequence, length, payload, checksum, end. Mirrors SonyFrameCodec.swift. */
class SonyFrame(val type: Int, val sequence: Int, val payload: IntArray = IntArray(0)) {
    fun encode(): ByteArray {
        val n = payload.size
        val body = bytes(type, sequence, n ushr 24 and 0xFF, n shr 16 and 0xFF, n shr 8 and 0xFF, n and 0xFF) + payload
        val out = ArrayList<Int>(body.size + 8).apply { add(START) }
        for (b in body + (body.sum() and 0xFF)) {
            if (b == START || b == END || b == ESCAPE) { out += ESCAPE; out += b and 0xEF } else out += b
        }
        out += END
        return out.toIntArray().wire()
    }

    companion object {
        const val ACK = 0x01
        const val TABLE1 = 0x0C
        const val TABLE2 = 0x0E
        const val START = 0x3E
        const val END = 0x3C
        const val ESCAPE = 0x3D

        /** `null` for anything that is not a whole, undamaged frame. */
        fun decode(raw: IntArray): SonyFrame? {
            if (raw.size < 2 || raw.first() != START || raw.last() != END) return null
            val body = ArrayList<Int>(raw.size)
            var i = 1
            while (i < raw.size - 1) {
                if (raw[i] == ESCAPE) {
                    i += 1
                    if (i >= raw.size - 1 || raw[i] !in 0x2C..0x2E) return null
                    body += raw[i] or 0x10
                } else body += raw[i]
                i += 1
            }
            if (body.size < 7) return null
            val size = body[2].toLong() shl 24 or (body[3].toLong() shl 16) or (body[4].toLong() shl 8) or body[5].toLong()
            if (size != (body.size - 7).toLong()) return null
            if (body.last() != body.dropLast(1).sum() and 0xFF) return null
            return SonyFrame(body[0], body[1], body.subList(6, body.size - 1).toIntArray())
        }
    }
}

class SonyReassembler {
    private val current = ArrayList<Int>()

    fun feed(chunk: ByteArray): List<SonyFrame> {
        val frames = ArrayList<SonyFrame>()
        for (b in chunk.unsigned()) {
            if (b == SonyFrame.START) { current.clear(); current += b; continue }
            if (current.isEmpty()) continue
            current += b
            if (b == SonyFrame.END) {
                SonyFrame.decode(current.toIntArray())?.let(frames::add)
                current.clear()
            } else if (current.size > 4096) current.clear()
        }
        return frames
    }
}

/** A payload and the command table it belongs to. The same opcode means different things in each table. */
class SonyCommand(val table: Int, vararg val payload: Int) {
    /** Refuses firmware flashing, factory reset, power-off and engineering tests, whatever asks for them. */
    fun encode(sequence: Int): ByteArray {
        val op = payload.firstOrNull() ?: throw DriverError.UnsupportedCommand("empty Sony payload")
        val sub = payload.getOrNull(1)
        val blocked = table == SonyFrame.TABLE1 && when (op) {
            in 0x30..0x3F, 0x0F -> true                       // firmware update; internal test
            0x24 -> sub == 0x03                               // power off
            0x66, 0x68 -> sub == 0x40                         // noise cancelling test mode
            0xF6 -> sub == 0x0B || sub == 0x10                // tap test, head gesture training
            0xF8 -> sub in setOf(0x08, 0x09, 0x0B, 0x10)      // call test sound, factory reset, tap test, head gesture training
            else -> false
        }
        if (blocked) throw DriverError.UnsupportedCommand("blocked Sony opcode ${hex2(op)} ${hex2(sub ?: 0)}")
        return SonyFrame(table, sequence, payload).encode()
    }

    companion object {
        fun t1(vararg payload: Int) = SonyCommand(SonyFrame.TABLE1, *payload)
        fun t2(vararg payload: Int) = SonyCommand(SonyFrame.TABLE2, *payload)
        /** Sony writes on as 0 and off as 1 in most places. */
        fun flag(on: Boolean) = if (on) 0 else 1
        fun flag(byte: Int): Boolean? = when (byte) { 0 -> true; 1 -> false; else -> null }
    }
}
