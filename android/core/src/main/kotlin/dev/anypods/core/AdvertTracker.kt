package dev.anypods.core

/**
 * Turns the stream of Fast Pair adverts into one card per lid-open or pairing session. Mirrors AdvertTracker.swift.
 *
 * Every headset has its own small history, so a packet from one never delays another. Times are seconds on any clock that
 * only moves forward.
 */
class AdvertTracker {
    sealed interface Card {
        data class Pairing(val modelID: Int) : Card
        data class CaseOpen(val battery: BatterySnapshot) : Card
    }

    private enum class Kind { pairing, caseOpen }

    private class Headset(var lastSeen: Double) {
        var samples = emptyList<Pair<Double, Boolean>>()
        var shown: Kind? = null
        var closeLookFrom: Double? = null
        var closeLooks = 0

        fun looksClosely(now: Double) = shown == null && closeLookFrom?.let { now - it < CLOSE_LOOK } ?: false
    }

    private class Shown(val card: Card, val id: String, val at: Double)

    private val headsets = HashMap<String, Headset>()
    private val lastCard = HashMap<Kind, Shown>()

    /** Records one packet. Returns a card the first time a headset is both worth showing and close. */
    fun receive(advert: FastPairAdvert, id: String, rssi: Int, txPower: Int?, now: Double): Card? {
        if (rssi >= 0) return null   // 127 and 0 mean "no reading"
        headsets.values.removeIf { now - it.lastSeen > GONE }
        val headset = headsets.getOrPut(id) { Headset(now) }
        headset.lastSeen = now
        val close = FastPairAdvert.isClose(rssi, txPower)
        headset.samples = headset.samples.filter { now - it.first < SAMPLE_WINDOW }.takeLast(SAMPLES_NEEDED - 1) + (now to close)

        val (kind, card) = when (advert) {
            is FastPairAdvert.PairingMode -> Kind.pairing to Card.Pairing(advert.modelID)
            is FastPairAdvert.AccountData -> when {
                advert.showUI && advert.battery != null -> Kind.caseOpen to Card.CaseOpen(advert.battery)
                advert.showUI -> return null   // says nothing either way
                else -> {                      // lid closed, or buds in use: the next lid-open is a new one
                    headset.shown = null
                    headset.closeLookFrom = null
                    headset.closeLooks = 0
                    return null
                }
            }
        }
        if (headset.shown == kind) return null
        headset.shown = null

        // One strong packet is proof. A middling one is not: reflections lift a headset at 3 m over the line now and then,
        // so it takes three in a row.
        val certain = FastPairAdvert.isClose(rssi, txPower, margin = -3)
        if (certain || (headset.samples.size == SAMPLES_NEEDED && headset.samples.all { it.second })) {
            headset.shown = kind
            headset.closeLookFrom = null
            // The same card is still up: a bud was lifted out and put back, or the other bud of the pair advertises too.
            val last = lastCard[kind]
            if (last != null && now - last.at < CARD_LIFETIME && (last.id == id || last.card == card)) return null
            lastCard[kind] = Shown(card, id, now)
            return card
        }
        if (!headset.looksClosely(now) && (headset.closeLooks == 0 || (close && headset.closeLooks < MAX_CLOSE_LOOKS))) {
            headset.closeLookFrom = now
            headset.closeLooks += 1
        }
        return null
    }

    /** Seconds for which the radio should listen as hard as it can, because a headset is deciding whether it is close. */
    fun closeLookLeft(now: Double): Double =
        headsets.values.filter { it.looksClosely(now) }.maxOfOrNull { it.closeLookFrom!! + CLOSE_LOOK - now } ?: 0.0

    private companion object {
        const val GONE = 45.0
        const val CLOSE_LOOK = 5.0
        const val MAX_CLOSE_LOOKS = 3
        const val SAMPLES_NEEDED = 3
        const val SAMPLE_WINDOW = 3.0
        const val CARD_LIFETIME = 10.0
    }
}

/**
 * Android quietly ignores an app that starts more than 5 scans in 30 s, and after some minutes turns a long scan into one
 * that hears nothing. This says when a (re)start is allowed and when one is due.
 */
class ScanBudget(private val perWindow: Int = 4, private val window: Double = 31.0, private val maxAge: Double = 480.0) {
    private var starts = emptyList<Double>()

    /** Takes one start if there is room for it. */
    fun tryStart(now: Double): Boolean {
        starts = starts.filter { now - it < window }
        if (starts.size >= perWindow) return false
        starts = starts + now
        return true
    }

    fun isStale(now: Double) = starts.lastOrNull()?.let { now - it > maxAge } ?: true
}
