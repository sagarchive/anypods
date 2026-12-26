package dev.anypods.tv

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import dev.anypods.core.ByteTransport
import dev.anypods.core.bytes
import dev.anypods.core.sony.SonyDriver
import dev.anypods.core.sony.SonyFrame
import dev.anypods.core.sony.SonyReassembler
import dev.anypods.core.wire
import java.util.concurrent.Executors

/**
 * Plays headphones, from the raw advert or the raw bytes up, so that everything above the radio is the real code:
 *
 *     adb shell am broadcast -n dev.anypods.tv/.DemoReceiver --es advert f78624 --ei rssi -45
 *     adb shell am broadcast -n dev.anypods.tv/.DemoReceiver --es connect "WH-ULT900N"
 *     adb shell am broadcast -n dev.anypods.tv/.DemoReceiver --es hear 69170101010010
 *     adb shell am broadcast -n dev.anypods.tv/.DemoReceiver --ez disconnect true
 */
class DemoReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val engine = context.engine
        engine.start()
        fun hex(text: String) = text.chunked(2).map { it.toInt(16) }.toIntArray()
        intent.getStringExtra("advert")?.let { engine.radio.heard(hex(it).wire(), intent.getStringExtra("from") ?: "demo", intent.getIntExtra("rssi", -45), -13, intent.getStringExtra("name")) }
        intent.getStringExtra("connect")?.let { name ->
            val headset = ConnectedHeadset(ADDRESS, name)
            engine.attach(headset, announce = true)
            engine.openSession(headset, SonyDriver.registration) { DemoHeadset().also { demo = it } }
        }
        intent.getStringExtra("hear")?.let { demo?.say(hex(it)) }
        if (intent.getBooleanExtra("disconnect", false)) engine.detach(ADDRESS)
    }

    private companion object {
        const val ADDRESS = "00:00:00:00:00:01"
        var demo: DemoHeadset? = null
    }
}

/** A Sony headset made of memory: it answers with what was last written to it, and announces changes like a real one. */
private class DemoHeadset : ByteTransport {
    private val air = Executors.newSingleThreadExecutor()
    private val reassembler = SonyReassembler()
    private lateinit var receive: (ByteArray?) -> Unit
    private val answers = HashMap<List<Int>, IntArray>()

    init {
        fun text(vararg head: Int, text: String) = head + text.length + text.toByteArray().map { it.toInt() }
        val functions1 = listOf(0x20, 0x21, 0x22, 0x24, 0x53, 0x58, 0x62, 0x69, 0xD1, 0xE1, 0xE2, 0xF2, 0xF3)
        val functions2 = listOf(0x32, 0x52, 0x55, 0xF0)
        fun list(ids: List<Int>) = bytes(7, 0, ids.size) + ids.flatMap { listOf(it, 0) }
        val hosts = listOf("11:22:33:44:55:01" to "Living room TV", "11:22:33:44:55:02" to "Pixel 9")
        val multipoint = hosts.withIndex().fold(bytes(0x37, 2, hosts.size)) { all, (i, host) ->
            all + host.first.map { it.code } + bytes(if (i == 0) 1 else 0, 0, 0, 0, host.second.length) + host.second.map { it.code }
        } + 0
        listOf(
            bytes(1, 0, 2, 0, 1, 1), text(5, 1, text = "WH-ULT900N"), text(5, 2, text = "2.0.1"), list(functions1), bytes(0x23, 0, 62, 0), bytes(0x23, 1, 74, 0, 68, 0), bytes(0x23, 2, 41, 1),
            bytes(0x27, 4, 1, 1), bytes(0x51, 3, 6, 21, 3, 4, 0, 0, 0x10, 0, 0x16, 0, 0xA0, 0), bytes(0x57, 3, 0xA0, 1, 6, 13, 12, 10, 10, 11, 12),
            bytes(0x51, 0x40, 1, 0), bytes(0x57, 0x40, 3, 0, 0, 2, 1, 3, 1), bytes(0x67, 0x17, 1, 1, 0, 0, 12), bytes(0x67, 0x30, 1),
            bytes(0xD1, 0xD1, 1, 0) + "Connect to 2 devices simultaneously".map { it.code }, bytes(0xD7, 0xD1, 0, 0), bytes(0xE7, 0, 0), bytes(0xE7, 1, 1), bytes(0xF7, 2, 1),
            bytes(0xF1, 3, 1, 1, 0, 0x20, 2, 0x20, 1, 0, 0, 0x20, 0x71, 0, 1, 0x10, 1, 3, 0, 1, 0x30), bytes(0xF7, 3, 1, 0x71), bytes(0xFB, 3, 1, 0x71, 1, 0x10, 1),
        ).forEach { answer(SonyFrame.TABLE1, it) }
        listOf(list(functions2), bytes(0x31, 2, 8, 2, 1), multipoint, bytes(0x51, 2, 0, 0), bytes(0x53, 5, 1), bytes(0x57, 5, 1), bytes(0xF3, 0, 0)).forEach { answer(SonyFrame.TABLE2, it) }
    }

    private fun answer(table: Int, payload: IntArray) { answers[listOf(table, payload[0] - 1, if (payload[0] == 1) 0 else payload[1])] = payload }

    override fun start(receive: (ByteArray?) -> Unit) { this.receive = receive }
    override fun close() { air.shutdown() }

    override fun send(data: ByteArray) = air.execute {
        for (frame in reassembler.feed(data)) if (frame.type != SonyFrame.ACK) {
            Thread.sleep(8)
            receive(SonyFrame(SonyFrame.ACK, 1 - frame.sequence).encode())
            val p = frame.payload
            val asked = answers[listOf(frame.type, p[0], p[1])]
            val written = answers[listOf(frame.type, p[0] - 2, p[1])]
            if (asked != null) say(frame.type, asked)
            else if (written != null) {
                // A preset travels without its bands, and the answer has them.
                val body = if (p[0] == 0x58 && p[1] == 3 && p.last() == 0 && p.size == 5) p.copyOfRange(1, 4) + written.drop(4) else p.copyOfRange(1, p.size)
                answer(frame.type, bytes(p[0] - 1) + body)
                say(frame.type, bytes(p[0] + 1) + body)
            }
        }
    }

    private fun say(table: Int, payload: IntArray) = receive(SonyFrame(table, 0, payload).encode())

    /** Something changed on the headset itself. */
    fun say(payload: IntArray) = air.execute { answer(SonyFrame.TABLE1, bytes(payload[0] - 2) + payload.drop(1)); say(SonyFrame.TABLE1, payload) }
}
