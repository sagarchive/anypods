package dev.anypods.core

import dev.anypods.core.realme.RealmeDriver
import dev.anypods.core.sony.SonyDriver
import dev.anypods.core.sony.SonySystem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/**
 * Replays conversations recorded from the Swift drivers (AndroidConformanceTests.swift). Every byte this driver sends has to be
 * the byte the Swift driver sent, in the same order, and the state after each command has to read the same.
 */
class ConversationTest {
    @Test fun realme() = replay("realme.txt", ::realmeDriver)
    @Test fun realmeWithoutASavedEqualizer() = replay("realme-new.txt", ::realmeDriver)
    @Test fun sonyUlt() = replay("sony-ult.txt", ::sonyDriver)
    @Test fun sonyWithTheOtherFunctions() = replay("sony-other.txt", ::sonyDriver)
    @Test fun sonyThatAppliesWritesLate() = replay("sony-slow.txt", ::sonyDriver)
    @Test fun sonyThatIgnoresWrites() = replay("sony-stubborn.txt", ::sonyDriver)

    /** Every command in the recordings is acknowledged, which hides whether the driver counts by itself when one is not. */
    @Test fun sonyCountsOnWhenAnAcknowledgementIsLost() {
        val sequences = LinkedBlockingQueue<Int>()
        val driver = SonyDriver({}, timeoutMs = 30)
        val silent = object : ByteTransport {
            override fun start(receive: (ByteArray?) -> Unit) = receive(Canonical.bytes("3e0c0000000006010002000101173c").wire())
            override fun send(data: ByteArray) { if (data[1].toInt() != 1) sequences += data[2].toInt() }
            override fun close() {}
        }
        repeat(2) { try { driver.connect(DeviceIdentity("WH"), silent); fail() } catch (_: DriverError.Timeout) { } }
        assertEquals(listOf(0, 0), sequences.toList())   // a new link starts from zero

        val link = dev.anypods.core.sony.SonyLink(silent, null, { _, _ -> }, {})
        repeat(4) { try { link.tell(SonySystem.getPriority, 1); fail() } catch (_: DriverError.Timeout) { } }
        assertEquals(listOf(0, 0, 0, 1, 0, 1), sequences.toList())
    }

    /** [reread] makes the next `readSnapshot` ask the headset, or not. */
    private class Subject(val driver: HeadphoneDriver, val reread: (Boolean) -> Unit)

    private fun realmeDriver(onChange: (HeadphoneSnapshot) -> Unit): Subject {
        val driver = RealmeDriver(onChange)
        return Subject(driver) { driver.lastFullRead = if (it) 0 else System.nanoTime() }
    }

    private fun sonyDriver(onChange: (HeadphoneSnapshot) -> Unit): Subject {
        val driver = SonyDriver(onChange)
        return Subject(driver) { driver.lastFullRead = if (it) 0 else System.nanoTime() }
    }

    private fun replay(file: String, make: ((HeadphoneSnapshot) -> Unit) -> Subject) {
        val lines = javaClass.getResource("/conformance/$file")!!.readText().trimEnd().lines()
        val changes = AtomicInteger()
        val subject = make { changes.incrementAndGet() }
        val driver = subject.driver
        val headset = RecordedHeadset(lines.first().removePrefix("> connect "))
        var at = 0
        while (at < lines.size) {
            val step = lines[at++].removePrefix("> ")
            val wire = ArrayList<String>()
            while (lines[at][0] in "TRP") wire += lines[at++]
            headset.expect(step, wire)
            val expected = ArrayList<String>()
            while (at < lines.size && lines[at][0] in "!X=") expected += lines[at++]
            val actual = ArrayList<String>()
            val words = step.split(" ")
            when (words[0]) {
                "connect" -> {
                    driver.connect(DeviceIdentity(step.removePrefix("connect ")), headset)
                    driver.completeDiscovery()
                    actual += "! " + Canonical.text(driver.capabilities)
                }
                "hear" -> {
                    val before = changes.get()
                    subject.reread(false)
                    headset.say()
                    waitUntil("the driver to react to: $step") { changes.get() > before }
                    driver.readSnapshot()   // like the session does on every change; it only asks when the announcement was unreadable
                }
                "refresh" -> { subject.reread(true); driver.readSnapshot() }
                else -> try { driver.perform(Canonical.command(step)) } catch (e: DriverError) { actual += "X " + Canonical.text(e) }
            }
            headset.finish()
            subject.reread(false)
            actual += "= " + Canonical.text(driver.readSnapshot())
            assertEquals("$file, after: $step", expected.joinToString("\n"), actual.joinToString("\n"))
        }
        assertTrue("$file has no steps", at > 1)
        driver.disconnect()
    }

    /** Answers from the recording, on its own thread like a real link, and only to exactly the recorded bytes. */
    private class RecordedHeadset(name: String) : ByteTransport {
        private val chunks = LinkedBlockingQueue<ByteArray>()
        private lateinit var receive: (ByteArray?) -> Unit
        private val script = ArrayDeque<String>()
        private var step = name
        private var problem: String? = null

        override fun start(receive: (ByteArray?) -> Unit) {
            this.receive = receive
            thread(isDaemon = true) { while (true) receive(chunks.take()) }
        }

        @Synchronized fun expect(step: String, wire: List<String>) { this.step = step; script.clear(); script.addAll(wire) }
        @Synchronized fun say() = deliver(0, 'P')

        private fun deliver(from: Int, kind: Char) {
            var i = from
            while (i < script.size && (script[i][0] == kind || isAck(script[i]))) if (script[i][0] == kind) chunks += Canonical.bytes(script.removeAt(i).drop(2)).wire() else i++
        }

        /** Sony only. Our acknowledgements keep their own order, but one may go out just before or just after the next command. */
        private fun isAck(line: String) = line.startsWith("T 3e01")

        @Synchronized override fun send(data: ByteArray) {
            val sent = "T " + Canonical.hex(data.unsigned())
            val at = script.indexOfFirst { it[0] == 'T' && isAck(it) == isAck(sent) }
            val wanted = if (at < 0) null else script.removeAt(at)
            if (sent != wanted) problem = problem ?: "after '$step'\n  Swift sent: $wanted\n  Kotlin sent: $sent"
            if (at >= 0 && !isAck(sent)) deliver(at, 'R')
        }

        override fun close() {}

        fun finish() {
            waitUntil("'$step' to send: ${synchronized(this) { script.firstOrNull() }}") { synchronized(this) { problem != null || script.isEmpty() } }
            synchronized(this) { problem?.let(::fail) }
        }
    }

    private companion object {
        fun waitUntil(what: String, done: () -> Boolean) {
            val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
            while (!done()) {
                if (System.nanoTime() > end) fail("waited in vain for $what")
                Thread.sleep(2)
            }
        }
    }
}
