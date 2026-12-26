package dev.anypods.core

import dev.anypods.core.AdvertTracker.Card
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Signal levels assume TX -13 dBm: 1 m is about -54, the "close" line is -60, "certain" is -51. */
class AdvertTrackerTest {
    private val tracker = AdvertTracker()
    private val battery = BatterySnapshot(left = 90, right = 80, caseLevel = 70)
    private val open = FastPairAdvert.AccountData(true, battery)
    private val closed = FastPairAdvert.AccountData(false, battery)
    private val pairing = FastPairAdvert.PairingMode(0xF78624)
    private fun hear(advert: FastPairAdvert, rssi: Int, at: Double, id: String = "a") = tracker.receive(advert, id, rssi, -13, at)

    @Test fun aStrongFirstPacketIsEnough() {
        assertEquals(Card.CaseOpen(battery), hear(open, -45, 0.0))
        assertEquals(Card.Pairing(0xF78624), hear(pairing, -45, 0.0, "b"))
    }

    @Test fun aMiddlingSignalNeedsThreeInARow() {
        assertNull(hear(open, -57, 0.0))
        assertTrue(tracker.closeLookLeft(0.1) > 4)
        assertNull(hear(open, -57, 0.3))
        assertEquals(Card.CaseOpen(battery), hear(open, -58, 0.6))
        assertEquals(0.0, tracker.closeLookLeft(0.7), 0.0)
    }

    @Test fun farAwayNeverShows() { repeat(200) { assertNull(hear(open, -66, it * 0.25)) } }

    @Test fun oneCardPerLidOpen() {
        assertTrue(hear(open, -45, 0.0) != null)
        repeat(100) { assertNull(hear(open, -45, 0.25 * it)) }
        assertNull(hear(closed, -45, 30.0))
        assertTrue(hear(open, -45, 31.0) != null)
    }

    @Test fun bothBudsAdvertisingIsOneCard() {
        assertTrue(hear(open, -45, 0.0, "left") != null)
        assertNull(hear(open, -45, 0.1, "right"))
    }

    @Test fun anotherHeadsetDoesNotDelayMine() {
        repeat(40) { hear(closed, -62, it * 0.25, "other") }
        assertTrue(hear(open, -45, 10.0, "mine") != null)
    }

    @Test fun noReadingIsNotStrong() { assertNull(hear(open, 127, 0.0)); assertNull(hear(open, 0, 0.0)) }

    @Test fun closeLooksAreRationed() {
        var hard = 0.0
        for (i in 0 until 2400) {
            val t = i * 0.25
            if (tracker.closeLookLeft(t) > 0) hard += 0.25
            hear(open, if (i % 7 == 0) -58 else -66, t)
        }
        assertTrue("$hard s", hard <= 16)
    }
}

class ScanBudgetTest {
    /** Android's own rule: more than 5 starts in 30 s, and the app hears nothing. */
    @Test fun neverMoreStartsThanAndroidAllows() {
        val budget = ScanBudget()
        val starts = (0..2000).map { it * 0.1 }.filter(budget::tryStart)
        assertTrue(starts.size > 10)
        for (t in starts) assertTrue(starts.count { it in t..t + 30 } <= 5)
    }

    @Test fun aLongScanIsDueForARestart() {
        val budget = ScanBudget()
        assertTrue(budget.isStale(0.0))
        budget.tryStart(0.0)
        assertFalse(budget.isStale(400.0))
        assertTrue(budget.isStale(500.0))
    }
}

class CardsTest {
    private fun admit(visible: PopupKind?, incoming: PopupKind, same: Boolean = true, user: Boolean = false) =
        PopupPolicy.admit(visible, "AA", incoming, if (same) "aa" else "BB", user)

    @Test fun whichCardMayReplaceWhich() {
        assertEquals(PopupAdmission.show, admit(null, PopupKind.connected))
        assertEquals(PopupAdmission.morph, admit(PopupKind.caseOpened, PopupKind.connected))
        assertEquals(PopupAdmission.drop, admit(PopupKind.connected, PopupKind.caseOpened))
        assertEquals(PopupAdmission.show, admit(PopupKind.connected, PopupKind.caseOpened, same = false))
        assertEquals(PopupAdmission.drop, admit(PopupKind.connected, PopupKind.modeChanged))
        assertEquals(PopupAdmission.show, admit(PopupKind.connected, PopupKind.modeChanged, user = true))
        assertEquals(PopupAdmission.show, admit(PopupKind.connected, PopupKind.lowBattery))
    }

    @Test fun lowBatteryWarnsOncePerStep() {
        val watch = LowBatteryWatch()
        fun at(left: Int, right: Int) = watch.shouldWarn(BatterySnapshot(left = left, right = right, caseLevel = 5))
        assertNull(at(50, 60))
        assertEquals(20, at(20, 60))
        assertNull(at(18, 60))
        assertEquals(9, at(9, 60))
        assertNull(at(12, 60))
        assertNull(at(50, 60))
        assertEquals(19, at(19, 60))
        assertNull(watch.shouldWarn(null))
        assertNull(watch.shouldWarn(BatterySnapshot(caseLevel = 5)))
    }

    @Test fun autoPauseResumesOnlyWhatItPaused() {
        val pause = AutoPause()
        assertEquals(AutoPause.Action.none, pause.handle(WearStatus.notWorn, true))
        assertEquals(AutoPause.Action.none, pause.handle(WearStatus.worn, true))
        assertEquals(AutoPause.Action.none, pause.handle(WearStatus.leftOnly, true))
        assertEquals(AutoPause.Action.pause, pause.handle(WearStatus.notWorn, true))
        assertEquals(AutoPause.Action.resume, pause.handle(WearStatus.rightOnly, true))
        assertEquals(AutoPause.Action.none, pause.handle(WearStatus.notWorn, false))
        assertEquals(AutoPause.Action.none, pause.handle(WearStatus.worn, true))
    }

    @Test fun driversAreChosenByServiceAndNeverGuessed() {
        val drivers = DriverRegistry.standard
        assertEquals("realme.tl", drivers.resolve(listOf("0000079a-d102-11e1-9b23-00025b00a5a5"), HeadphoneBrand.unknown)?.registration?.id)
        assertEquals("sony.mdr.v2", drivers.resolve(listOf("956C7B26-D49A-4BA8-B03F-B17D393CB6E2"), HeadphoneBrand.unknown)?.registration?.id)
        assertNull(drivers.resolve(listOf(DriverRegistry.GENERIC_SPP), HeadphoneBrand.sony))
        assertEquals(listOf("realme.tl", "realme.tl"), drivers.guess(HeadphoneBrand.realme).map { it.registration.id })
        assertTrue(drivers.guess(HeadphoneBrand.unknown).isEmpty())
    }
}
