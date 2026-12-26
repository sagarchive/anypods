package dev.anypods.core

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Matches replies to requests on a serial link. One request is on the wire at a time; the calling thread waits for its reply.
 * Packets nobody waits for are the caller's to handle ([deliver] returns false).
 */
class Exchange<P : Any> {
    class Item<P>(val matches: (P) -> Boolean, val send: () -> Unit)

    private class Waiter<P>(val matches: (P) -> Boolean) {
        val done = CountDownLatch(1)
        @Volatile var packet: P? = null
        @Volatile var error: Exception? = null
    }

    private val turn = Any()
    private val waiters = ArrayList<Waiter<P>>()

    fun request(timeoutMs: Long, matches: (P) -> Boolean, send: () -> Unit): P = synchronized(turn) {
        val waiter = add(matches)
        try {
            send()
            if (!waiter.done.await(timeoutMs, TimeUnit.MILLISECONDS)) throw DriverError.Timeout()
        } finally {
            remove(waiter)
        }
        waiter.error?.let { throw it }
        waiter.packet ?: throw DriverError.Timeout()
    }

    /** Sends every request at once, in order, and waits for all replies up to one shared deadline. A missing one is null. */
    fun batch(timeoutMs: Long, items: List<Item<P>>): List<P?> = synchronized(turn) {
        val mine = items.map { add(it.matches) }
        val deadline = System.nanoTime() + timeoutMs * 1_000_000
        try {
            items.forEach { it.send() }
            mine.map {
                it.done.await(maxOf(0, deadline - System.nanoTime()), TimeUnit.NANOSECONDS)
                it.packet
            }
        } finally {
            mine.forEach(::remove)
        }
    }

    fun deliver(packet: P): Boolean {
        val waiter = synchronized(waiters) { waiters.firstOrNull { it.matches(packet) }?.also { waiters.remove(it) } } ?: return false
        waiter.packet = packet
        waiter.done.countDown()
        return true
    }

    fun failAll(error: Exception) {
        val all = synchronized(waiters) { waiters.toList().also { waiters.clear() } }
        all.forEach { it.error = error; it.done.countDown() }
    }

    private fun add(matches: (P) -> Boolean) = Waiter(matches).also { synchronized(waiters) { waiters.add(it) } }
    private fun remove(waiter: Waiter<P>) { synchronized(waiters) { waiters.remove(waiter) } }
}
