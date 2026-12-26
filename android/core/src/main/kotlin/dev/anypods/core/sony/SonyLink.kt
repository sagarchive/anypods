package dev.anypods.core.sony

import dev.anypods.core.ByteTransport
import dev.anypods.core.DriverError
import dev.anypods.core.Exchange
import dev.anypods.core.hex2

/** Sends commands and matches replies, and acknowledges everything the headset says: it repeats what is not acknowledged. */
internal class SonyLink(
    private val transport: ByteTransport,
    private val trace: ((String) -> Unit)?,
    private val announced: (table: Int, payload: IntArray) -> Unit,
    private val dropped: () -> Unit,
) {
    private val replies = Exchange<SonyFrame>()
    private val acks = Exchange<SonyFrame>()
    private val reassembler = SonyReassembler()
    private val turn = Any()
    @Volatile private var sequence = 0

    fun open() = transport.start(::ingest)
    fun close() { fail(); transport.close() }
    private fun fail() { DriverError.NotConnected().let { replies.failAll(it); acks.failAll(it) } }

    /** Waits for the reply `<opcode> <sub> ...` in the command's own table. */
    fun ask(command: SonyCommand, opcode: Int, sub: Int?, timeoutMs: Long): IntArray = synchronized(turn) {
        replies.request(timeoutMs, { it.type == command.table && it.payload.firstOrNull() == opcode && (sub == null || it.payload.getOrNull(1) == sub) }) { send(command) }.payload
    }

    /** Waits only for the acknowledgement. */
    fun tell(command: SonyCommand, timeoutMs: Long) {
        synchronized(turn) { acks.request(timeoutMs, { true }) { send(command) } }
    }

    private fun send(command: SonyCommand) {
        val frame = command.encode(sequence)
        sequence = sequence xor 1
        transport.send(frame)
    }

    private fun ingest(chunk: ByteArray?) {
        if (chunk == null) { fail(); dropped(); return }
        for (frame in reassembler.feed(chunk)) when (frame.type) {
            SonyFrame.ACK -> { sequence = frame.sequence; acks.deliver(frame) }
            SonyFrame.TABLE1, SonyFrame.TABLE2 -> {
                try { transport.send(SonyFrame(SonyFrame.ACK, 1 - frame.sequence and 0xFF).encode()) } catch (_: java.io.IOException) { }
                val opcode = frame.payload.firstOrNull() ?: continue
                trace?.invoke("rx t=${if (frame.type == SonyFrame.TABLE2) "T2" else "T1"} cmd=0x${hex2(opcode)} len=${frame.payload.size}")
                if (!replies.deliver(frame)) announced(frame.type, frame.payload)
            }
        }
    }
}
