package dev.anypods.core.realme

import dev.anypods.core.BatterySnapshot
import dev.anypods.core.NoiseControlMode
import dev.anypods.core.NoiseControlState
import dev.anypods.core.bytes
import dev.anypods.core.unsigned
import dev.anypods.core.wire

/** One HeyTap TL message. Mirrors RealmeTLCodec.swift. */
class RealmePacket(val command: Int, val transferID: Int, val data: IntArray = IntArray(0)) {
    val status: Int? get() = data.firstOrNull()

    fun isReply(request: Int, tx: Int) =
        transferID == tx && ((command and 0x7F7F) == (request and 0x7F7F) || command and 0x8080 != 0)

    fun encode(): ByteArray {
        val link = bytes(0, 0, command and 0xFF, command shr 8, transferID, data.size and 0xFF, data.size shr 8) + data
        val length = if (link.size <= 0x7F) bytes(link.size) else bytes(link.size and 0x7F or 0x80, link.size shr 7)
        return (bytes(0xAA) + length + link).wire()
    }
}

/** Cuts the byte stream back into messages, skipping anything that is not one. */
class RealmeReassembler {
    private var buffer = IntArray(0)

    fun feed(chunk: ByteArray): List<RealmePacket> {
        buffer += chunk.unsigned()
        val packets = ArrayList<RealmePacket>()
        while (true) {
            val start = buffer.indexOf(0xAA)
            if (start < 0) { buffer = IntArray(0); break }
            if (start > 0) buffer = buffer.copyOfRange(start, buffer.size)
            if (buffer.size < 2) break
            var lengthBytes = 1
            var linkLength = buffer[1] and 0x7F
            if (buffer[1] and 0x80 != 0) {
                if (buffer.size < 3) break
                linkLength = linkLength or ((buffer[2] and 0x7F) shl 7)
                lengthBytes = 2
            }
            if (linkLength > MAX_LINK) { buffer = buffer.copyOfRange(1, buffer.size); continue }   // not a real frame: resync
            val total = 1 + lengthBytes + linkLength
            if (buffer.size < total) break
            parse(buffer.copyOfRange(1 + lengthBytes, total))?.let(packets::add)
            buffer = buffer.copyOfRange(total, buffer.size)
        }
        return packets
    }

    private fun parse(body: IntArray): RealmePacket? {
        if (body.size < 7 || body[0] and 0x0F != 0) return null   // single, plain, not a link ACK
        val length = body[5] or (body[6] shl 8)
        // Real earbuds append bytes after the declared data, so a longer body is fine and a shorter one is a cut-off frame.
        if (body.size < 7 + length) return null
        return RealmePacket(body[2] or (body[3] shl 8), body[4], body.copyOfRange(7, 7 + length))
    }

    private companion object { const val MAX_LINK = 4096 }
}

/** Battery and noise control payloads. */
object RealmeState {
    val ancLevels = 1..3

    fun battery(d: IntArray) = if (d.firstOrNull() == 0) entries(d) else null
    fun batteryEvent(d: IntArray) = if (d.firstOrNull() == 1) entries(d) else null

    private fun entries(d: IntArray): BatterySnapshot? {
        if (d.size < 2) return null
        val count = d[1]
        if (d.size < 2 + count * 2) return null
        val level = HashMap<Int, Pair<Int, Boolean>>()
        for (i in 0 until count) {
            val role = d[2 + i * 2]
            val raw = d[3 + i * 2]
            val percent = raw and 0x7F
            if (percent > 100) continue   // 0x7F = bud not present
            // The case reads 0 while a bud is out of it (seen on a real Buds Air 5 Pro): "not reporting", never an empty case.
            if (role == 3 && percent == 0 && raw and 0x80 == 0) continue
            level[role] = percent to (raw and 0x80 != 0)
        }
        return BatterySnapshot(
            left = level[1]?.first, right = level[2]?.first, caseLevel = level[3]?.first,
            isLeftCharging = level[1]?.second, isRightCharging = level[2]?.second, isCaseCharging = level[3]?.second,
        ).takeUnless { it.isEmpty }
    }

    fun noiseAnswered(d: IntArray) = d.size >= 4 && d[0] == 0

    fun noiseState(d: IntArray): NoiseControlState? = if (!noiseAnswered(d)) null else when (d[3]) {
        0x01 -> NoiseControlState.Off
        0x02 -> NoiseControlState.Transparency()
        0x04 -> NoiseControlState.Anc(level = 3)
        0x08 -> NoiseControlState.Anc(adaptive = true)
        0x10 -> NoiseControlState.Anc(level = 2)
        0x20 -> NoiseControlState.Anc(level = 1)
        else -> null
    }

    fun noiseMode(d: IntArray): NoiseControlMode? = noiseState(d)?.primaryMode

    /** The earbuds announce a mode change as event 3; the rest of it reads like a reply. */
    fun noiseEventAsReply(d: IntArray): IntArray? =
        if (d.size >= 4 && d[0] == 3) d.copyOf().also { it[0] = 0 } else null

    fun ancWire(level: Int): Int? = when (level) { 1 -> 0x20; 2 -> 0x10; 3 -> 0x04; else -> null }

    fun noiseWire(mode: NoiseControlMode): Int? = when (mode) {
        NoiseControlMode.off -> 0x01
        NoiseControlMode.transparency -> 0x02
        NoiseControlMode.noiseCancellation -> 0x04
        NoiseControlMode.adaptive -> 0x08
        NoiseControlMode.windReduction -> null
    }
}
