package dev.anypods.tv

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothSocket
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import dev.anypods.core.ByteTransport
import dev.anypods.core.DeviceIdentity
import dev.anypods.core.DriverError
import dev.anypods.core.DriverRegistration
import dev.anypods.core.HeadphoneCapabilities
import dev.anypods.core.HeadphoneCommand
import dev.anypods.core.HeadphoneDriver
import dev.anypods.core.HeadphoneSnapshot
import java.io.IOException
import java.util.UUID
import kotlin.concurrent.thread

/** A serial link to one service of the headset. */
@SuppressLint("MissingPermission")
class RfcommTransport(private val device: BluetoothDevice, private val service: UUID) : ByteTransport {
    @Volatile private var socket: BluetoothSocket? = null
    @Volatile private var closed = false

    override fun start(receive: (ByteArray?) -> Unit) {
        val link = device.createRfcommSocketToServiceRecord(service)
        socket = link
        if (closed) throw IOException("closed")
        link.connect()
        thread(name = "headset-in", isDaemon = true) {
            val buffer = ByteArray(1024)
            try {
                while (true) {
                    val count = link.inputStream.read(buffer)
                    if (count < 0) break
                    receive(buffer.copyOf(count))
                }
            } catch (_: IOException) { }
            receive(null)
        }
    }

    override fun send(data: ByteArray) { (socket ?: throw IOException("not open")).outputStream.write(data) }

    override fun close() {
        closed = true
        try { socket?.close() } catch (_: IOException) { }
    }
}

/**
 * One headset's control link. Its driver blocks, so it runs on a thread of its own.
 *
 * Like on the Mac there is no polling, because it would drain the earbuds: they announce changes themselves, and [wake]
 * reads again when somebody opens the app. A refused link is tried five times in a minute and a half, then left until then.
 */
class HeadsetSession(
    private val identity: DeviceIdentity,
    private val type: DriverRegistration,
    private val open: () -> ByteTransport,
    private val events: Events,
) {
    /** All on the main thread. */
    interface Events {
        fun state(session: HeadsetSession, capabilities: HeadphoneCapabilities, snapshot: HeadphoneSnapshot)
        /** The link is down. [givenUp]: and it will not be tried again before [wake]. */
        fun lost(session: HeadsetSession, givenUp: Boolean)
        fun finished(session: HeadsetSession, command: HeadphoneCommand, error: String?)
    }

    private val worker = Handler(HandlerThread("headset").apply { start() }.looper)
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var stopped = false
    @Volatile private var transport: ByteTransport? = null
    private var driver: HeadphoneDriver? = null
    private var failures = 0
    private val again = Runnable { refresh() }

    fun start() { worker.post(::connect) }

    /** Somebody is looking: read again, or try the link again if it was given up. */
    fun wake() {
        worker.post {
            if (driver != null) refresh()
            else if (failures > RETRIES.size) { failures = 0; connect() }
        }
    }

    fun perform(command: HeadphoneCommand) { worker.post { run(command) } }

    fun stop() {
        stopped = true
        worker.removeCallbacksAndMessages(null)
        worker.post { driver?.disconnect(); worker.looper.quit() }
        transport?.close()   // wakes the worker if it is waiting for the headset
    }

    private fun connect() {
        val link = open()
        transport = link
        if (stopped) return link.close()
        lateinit var fresh: HeadphoneDriver
        fresh = type.make({ snapshot -> changed(fresh, snapshot) }, Trace::add)
        try {
            fresh.connect(identity, link)
            driver = fresh
            failures = 0
            publish(fresh.readSnapshot())
            fresh.completeDiscovery()
            refresh()
        } catch (e: Exception) {
            if (stopped) return
            Trace.add("control link: ${e.message ?: e}")
            fresh.disconnect()
            link.close()
            lost()
        }
    }

    /** From the link's thread. Reading after every change costs nothing unless the driver needs to ask the headset. */
    private fun changed(from: HeadphoneDriver, snapshot: HeadphoneSnapshot) {
        if (snapshot.connected) { worker.removeCallbacks(again); worker.post(again) }
        else worker.post { if (driver === from) lost() }
    }

    private fun lost() {
        driver = null
        worker.removeCallbacksAndMessages(null)
        if (stopped) return
        val wait = RETRIES.getOrNull(failures++)
        main.post { if (!stopped) events.lost(this, givenUp = wait == null) }
        if (wait != null) worker.postDelayed(::connect, wait * 1000L) else Trace.add("control link: given up for now")
    }

    private fun refresh() {
        worker.removeCallbacks(again)
        val now = driver ?: return
        try {
            publish(now.readSnapshot())
        } catch (e: DriverError) {
            Trace.add("refresh: ${e.message}")
        }
    }

    private fun run(command: HeadphoneCommand) {
        val now = driver
        val error = try {
            (now ?: throw DriverError.NotConnected()).perform(command)
            null
        } catch (e: Exception) { e.message ?: "$e" }
        if (error != null) Trace.add("${command.javaClass.simpleName}: $error")
        // The state first, then "finished": otherwise the screen would show the old value for a moment.
        if (now != null) try { publish(now.readSnapshot()) } catch (_: DriverError) { }
        main.post { if (!stopped) events.finished(this, command, error) }
    }

    private fun publish(snapshot: HeadphoneSnapshot) {
        val capabilities = try { driver?.capabilities } catch (_: DriverError) { null } ?: return
        main.post { if (!stopped) events.state(this, capabilities, snapshot) }
    }

    private companion object { val RETRIES = listOf(2, 5, 10, 25, 45) }
}
