package dev.anypods.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ControlRowsTest {
    private val identity = DeviceIdentity("Test Buds")
    private val caps = HeadphoneCapabilities(
        features = HeadphoneFeature.entries.toSet(),
        noiseModes = listOf(NoiseControlMode.off, NoiseControlMode.noiseCancellation, NoiseControlMode.transparency),
        ambientLevelRange = 0..20, ancLevelRange = 1..3, supportsWindReduction = true,
        equalizerPresets = listOf(EqualizerPreset("off", "Off"), EqualizerPreset("bass", "Bass")),
        equalizerBandLabels = listOf("Clear Bass", "400 Hz", "2.5 kHz"), equalizerRange = -10..10,
        buttonCapabilities = listOf(
            ButtonCapability(ControlSide.left, ControlInput.touchSurface, listOf(ControlGesture.hold), listOf(ButtonAction.none, ButtonAction.playPause)),
        ),
        supportsMultipointList = true, bassBoostRange = -5..5, autoPowerOffOptions = listOf(5, 60, 180),
    )
    private val now = HeadphoneSnapshot(
        identity, true, noiseMode = NoiseControlMode.noiseCancellation, noiseState = NoiseControlState.Anc(2, windReduction = false),
        lowLatency = false, equalizer = EqualizerState("bass", listOf(1, 2, 3)), bassBoostLevel = 3, multipoint = MultipointState(true, 2, listOf(
            MultipointDevice("AA", "Phone", connected = false, isCurrentSource = false), MultipointDevice("BB", "TV", connected = true, isCurrentSource = true))),
        buttonBindings = listOf(ButtonBinding(ControlSide.left, ControlInput.touchSurface, ControlGesture.hold, ButtonAction.nextTrack)), autoPowerOffMinutes = 60,
    )
    private fun rows(c: HeadphoneCapabilities = caps, s: HeadphoneSnapshot = now) = ControlRows.build(c, s)
    private inline fun <reified R : ControlRow> row(id: String, all: List<ControlRow> = rows()) = all.single { it.id == id } as R

    @Test fun aHeadsetThatOffersNothingGetsNoRows() = assertTrue(rows(HeadphoneCapabilities(), HeadphoneSnapshot(identity, true)).isEmpty())

    @Test fun everyRowHasItsOwnID() {
        val ids = rows().map { it.id }
        assertEquals(ids.distinct(), ids)
    }

    @Test fun noiseRowsFollowTheMode() {
        assertEquals(1, row<ControlRow.Choice>("noise.mode").selected)
        assertEquals("Medium", row<ControlRow.Choice>("noise.strength").let { it.options[it.selected!!].title })
        assertFalse(rows().any { it.id == "noise.ambient" })
        val ambient = rows(s = now.copy(noiseMode = NoiseControlMode.transparency, noiseState = NoiseControlState.Transparency(12, true)))
        assertEquals(12, row<ControlRow.Level>("noise.ambient", ambient).value)
        assertFalse(ambient.any { it.id == "noise.strength" || it.id == "noise.wind" })
    }

    @Test fun oneBandChangesOnlyThatBand() =
        assertEquals(HeadphoneCommand.SetEqualizerBands(listOf(1.0, -4.0, 3.0)), row<ControlRow.Level>("eq.band.1").command(-4))

    /** Like on the Mac: Clear Bass counts as a band below the next one, and a built-in preset hides the profile. */
    @Test fun profilesMeanTheSameAsOnTheMac() {
        assertEquals(listOf(100.0, 400.0, 2500.0), SoundProfile.frequencies(caps.equalizerBandLabels))
        val bass = row<ControlRow.Choice>("eq.profile").options.single { it.title == "Bass" }.command as HeadphoneCommand.SetEqualizerBands
        assertTrue(bass.gains[0] > 0)
        fun selected(preset: String): Int? = row<ControlRow.Choice>("eq.profile", rows(s = now.copy(equalizer = EqualizerState(preset, bass.gains.map(Double::toInt))))).selected
        assertEquals(1, selected("custom"))
        assertEquals(null, selected("bass"))
    }

    @Test fun anActionTheListDoesNotKnowIsStillShown() =
        assertEquals("Next track", row<ControlRow.Choice>("button.left.touchSurface.hold").let { it.options[it.selected!!].title })

    @Test fun forgettingAndDisconnectingAskFirst() {
        assertTrue(row<ControlRow.Action>("host.AA.forget").confirm != null)
        assertTrue(row<ControlRow.Action>("host.BB.disconnect").confirm != null)
        assertFalse(rows().any { it.id == "host.BB.connect" })
    }

    @Test fun autoOffCanBeTurnedOff() {
        val row = row<ControlRow.Choice>("autooff")
        assertEquals(listOf("Never", "After 5 minutes", "After 1 hour", "After 3 hours"), row.options.map { it.title })
        assertEquals(HeadphoneCommand.SetAutomaticPowerOff(null), row.options[0].command)
        assertEquals(2, row.selected)
    }
}
