package dev.anypods.core

import dev.anypods.core.HeadphoneCommand.*
import org.junit.Assert.assertEquals
import org.junit.Test

class PendingChangesTest {
    private val real = HeadphoneSnapshot(
        DeviceIdentity("Test"), true, noiseMode = NoiseControlMode.noiseCancellation, noiseState = NoiseControlState.Anc(3, false, true),
        equalizer = EqualizerState("bass", listOf(0, 0, 0)), lowLatency = false,
    )
    private val changes = PendingChanges()

    @Test fun twoBandsInQuickSuccessionKeepBoth() {
        changes.add(SetEqualizerBands(listOf(4.0, 0.0, 0.0)))
        val bands = changes.shown(real).equalizer!!.bands
        changes.add(SetEqualizerBands(bands.map(Int::toDouble).toMutableList().also { it[1] = -2.0 }))
        assertEquals(listOf(SetEqualizerBands(listOf(4.0, -2.0, 0.0))), changes.take())
    }

    @Test fun aHeldKeyIsOneWriteAndOrderIsKept() {
        for (level in 1..20) changes.add(SetAmbientLevel(level))
        changes.add(SetLowLatency(true))
        changes.add(SetAmbientLevel(9))
        assertEquals(listOf(SetLowLatency(true), SetAmbientLevel(9)), changes.take())
        assertEquals(emptyList<HeadphoneCommand>(), changes.take())
    }

    @Test fun shownUntilTheHeadsetAnswers() {
        changes.add(SetLowLatency(true))
        val command = changes.take().single()
        assertEquals(true, changes.shown(real).lowLatency)
        changes.done(command)
        assertEquals(real, changes.shown(real))
    }

    @Test fun strengthKeepsTheWindSetting() {
        val now = real.after(SetNoiseState(NoiseControlState.Anc(1)))
        assertEquals(NoiseControlState.Anc(1, false, true), now.noiseState)
        assertEquals(NoiseControlMode.noiseCancellation, now.noiseMode)
        assertEquals(real, real.after(SetNoiseMode(NoiseControlMode.noiseCancellation)))
    }
}
