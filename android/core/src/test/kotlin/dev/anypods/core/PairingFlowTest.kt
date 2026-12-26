package dev.anypods.core

import dev.anypods.core.PairingFlow.Effect
import dev.anypods.core.PairingFlow.Found
import dev.anypods.core.PairingFlow.Status
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingFlowTest {
    private val buds = 0xF78624
    private val pairedNames = HashSet<String>()
    private val flow = PairingFlow(ModelNames(mapOf("F78624" to "realme Buds Air 5 Pro"))) { name -> pairedNames.any { ModelNames.isSameModel(it, name) } }
    private fun shown(effects: List<Effect>) = effects.filterIsInstance<Effect.ShowCard>().single().headset

    @Test fun theCardComesBeforeTheSearchEnds() {
        val effects = flow.advert(buds, null)
        assertEquals("realme Buds Air 5 Pro", shown(effects).name)
        assertEquals(Effect.StartSearch, effects.last())
        assertEquals(listOf(Effect.StopSearch), flow.saw(Found("AA", "realme Buds Air 5 Pro"), false))
        assertEquals(listOf(Effect.Pair("AA")), flow.pair(flow.card!!))
        flow.bonded("AA")
        assertEquals(Status.Paired("AA"), flow.status)
    }

    @Test fun pairBeforeTheHeadsetIsFoundWaitsForIt() {
        val card = shown(flow.advert(buds, null))
        assertEquals(emptyList<Effect>(), flow.pair(card))
        assertEquals(Status.Pairing, flow.status)
        assertEquals(emptyList<Effect>(), flow.saw(Found("BB", "Living Room Speaker"), false))
        assertEquals(emptyList<Effect>(), flow.saw(Found("AA", null), false))                       // the name comes later
        assertEquals(listOf(Effect.StopSearch, Effect.Pair("AA")), flow.saw(Found("AA", "Buds Air5 Pro"), false))
    }

    @Test fun neverPairsAnotherModel() {
        val card = shown(flow.advert(buds, null))
        flow.pair(card)
        flow.saw(Found("BB", "realme Buds Air 5"), false)
        flow.searchEnded()
        assertTrue(flow.status is Status.Failed)      // one other headset around: named on the card, but not paired unasked
        assertEquals("realme Buds Air 5", flow.card!!.name)
        assertEquals(listOf(Effect.Pair("BB")), flow.pair(flow.card!!))
    }

    @Test fun nothingFoundSaysSo() {
        flow.pair(shown(flow.advert(buds, null)))
        flow.searchEnded()
        assertTrue(flow.status is Status.Failed)
    }

    @Test fun headsetsPairedWithThisTVGetNoCard() {
        pairedNames += "realme Buds Air 5 Pro"
        assertEquals(emptyList<Effect>(), flow.advert(buds, null))
        assertEquals("New headphones", shown(flow.advert(0x123456, null)).name)
        assertEquals(listOf(Effect.WithdrawCard), flow.saw(Found("CC", "WH-1000XM5"), true))
    }

    @Test fun aSearchByHandShowsEachHeadsetOnce() {
        assertEquals(listOf(Effect.StartSearch), flow.search())
        assertEquals("Bluetooth headphones", shown(flow.saw(Found("AA", null), false)).name)
        assertEquals(emptyList<Effect>(), flow.saw(Found("AA", "WF-C510"), false))
        assertEquals("WF-C510", flow.found.single().name)
        assertEquals(emptyList<Effect>(), flow.search())
        assertEquals(listOf(Effect.StopSearch, Effect.Pair("AA")), flow.pair(flow.found.single()))
    }

    @Test fun lateAndForeignResultsChangeNothing() {
        flow.pairingFailed("late")
        flow.bonded("ZZ")
        assertEquals(Status.Idle, flow.status)
        flow.pair(shown(flow.advert(buds, null)))
        flow.saw(Found("AA", "realme Buds Air 5 Pro"), false)
        assertEquals(emptyList<Effect>(), flow.advert(buds, null))   // still advertising while it pairs
        flow.bonded("ZZ")
        assertEquals(Status.Pairing, flow.status)
        flow.pairingFailed("no answer")
        assertEquals(Status.Failed("no answer"), flow.status)
        assertEquals(listOf(Effect.Pair("AA")), flow.pair(flow.card!!))
    }
}
