package dev.anypods.core

import dev.anypods.core.Canonical.hex
import dev.anypods.core.Canonical.list
import dev.anypods.core.Canonical.text
import dev.anypods.core.Canonical.value
import dev.anypods.core.realme.RealmeProtocol
import dev.anypods.core.realme.RealmeReassembler
import dev.anypods.core.realme.RealmeState
import dev.anypods.core.sony.SonyButtons
import dev.anypods.core.sony.SonyReassembler
import dev.anypods.core.sony.SonySound
import dev.anypods.core.sony.SonySystem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** What the Swift parsers made of healthy and damaged payloads (AndroidConformanceTests.swift), these have to make of them too. */
class ParserTest {
    private val parsers: Map<String, (IntArray) -> String> = mapOf(
        "fastpair" to { p ->
            when (val a = FastPairAdvert.parse(p)) {
                is FastPairAdvert.PairingMode -> "pairing ${a.modelID}"
                is FastPairAdvert.AccountData -> "account ${a.showUI} ${text(a.battery)}"
                null -> "-"
            }
        },
        "realme.stream" to { p -> list(RealmeReassembler().feed(p.wire()).map { "${it.command}/${it.transferID}/${hex(it.data)}" }) },
        "realme.battery" to { text(RealmeState.battery(it)) },
        "realme.batteryEvent" to { text(RealmeState.batteryEvent(it)) },
        "realme.noise" to { text(RealmeState.noiseState(it)) + " " + value(RealmeState.noiseMode(it)) },
        "realme.noiseEvent" to { p -> RealmeState.noiseEventAsReply(p)?.let(::hex) ?: "-" },
        "realme.preset" to { value(RealmeProtocol.eqPreset(it)) },
        "realme.customEq" to { p ->
            RealmeProtocol.customEq(p)?.let { all ->
                list(all.map {
                    "${it.isSelected}/${it.minDb}/${it.maxDb}/${it.eqID}/${hex(it.name.toByteArray().unsigned())}/${it.frequencies}/${it.gains}/" +
                        hex(RealmeProtocol.setCustomEq(2, it))
                })
            } ?: "-"
        },
        "realme.bass" to { p -> RealmeProtocol.dynamicBass(p)?.let { "${it.min}/${it.max}/${it.current}/${hex(RealmeProtocol.setDynamicBass(it))}" } ?: "-" },
        "realme.gestures" to { p ->
            RealmeProtocol.gestures(p)?.let { all -> Canonical.bindings(all) + list(all.map { b -> RealmeProtocol.setGesture(b)?.let(::hex) ?: "-" }) } ?: "-"
        },
        "realme.switches" to { p ->
            RealmeProtocol.switches(p)?.let { s -> list(RealmeProtocol.Switch.entries.mapNotNull { k -> s[k]?.let { "$k=$it" } }) } ?: "-"
        },
        "realme.hosts" to { p -> RealmeProtocol.multipoint(p)?.let(Canonical::devices) ?: "-" },
        "sony.frame" to { p -> list(SonyReassembler().feed(p.wire()).map { "${it.type}/${it.sequence}/${hex(it.payload)}/${hex(it.encode().unsigned())}" }) },
        "sony.noise" to { p -> SonySound.noise(p)?.let { "${it.mode}/${it.level}/${it.voiceFocus}" } ?: "-" },
        "sony.capability" to { p ->
            SonySound.capability(p)?.let { c ->
                "${c.type}/${c.bandCount}/${c.levelSteps}/${c.ultLevels}/${value(c.customPreset)}" + list(c.presets.map { "${SonySound.presetID(it.byte)}'${it.title}'" })
            } ?: "-"
        },
        "sony.labels" to { p -> SonySound.bandLabels(p)?.let { list(it) } ?: "-" },
        "sony.plain" to { text(SonySound.plain(it, 21)) },
        "sony.ult" to { p -> SonySound.ult(p)?.let { "${it.mode}/" + text(it.equalizer(21)) } ?: "-" },
        "sony.ultButton" to { p -> SonySound.ultButton(p).let { slots -> Canonical.slots(slots) + (slots?.let { hex(SonySound.setUltButton(it).payload) } ?: "-") } },
        "sony.battery" to { text(SonySystem.battery(it, BatterySnapshot(1, 2, 3, 4, isCharging = true, isCaseCharging = false))) },
        "sony.functions" to { p -> SonySystem.functions(p)?.sorted()?.toString() ?: "-" },
        "sony.info" to { p -> SonySystem.infoText(p, 1)?.let { hex(it.toByteArray().unsigned()) } ?: "-" },
        "sony.wearing" to { value(SonySystem.wearing(it)) },
        "sony.settings" to { p ->
            listOf(SonySystem.speakToChat(p), SonySystem.priority(p), SonySystem.upscaling(p), SonySystem.limitOn(p), SonySystem.limitLevel(p),
                SonySystem.setting(p)?.let { "${it.slot}/${it.on}" }, SonySystem.maxConnected(p), SonyButtons.cycle(p)).joinToString(" ", transform = ::value)
        },
        "sony.autooff" to { p -> SonySystem.autoOff(p)?.let { "${value(it.minutes)}/${it.lastByte}" } ?: "-" },
        "sony.title" to { SonySystem.isMultipointTitle(it).toString() },
        "sony.devices" to { p -> SonySystem.devices(p)?.let(Canonical::devices) ?: "-" },
        "sony.keys" to { p -> SonyButtons.keys(p)?.let { keys -> list(keys.map { text(SonyButtons.capability(it)) }) } ?: "-" },
        "sony.assigned" to { value(SonyButtons.assigned(it)) },
        "sony.overrides" to { p -> SonyButtons.overrides(p)?.let { hex(SonyButtons.setOverrides(SonyButtons.STANDARD, it).payload) } ?: "-" },
    )

    /** `ANYPODS_CONFORMANCE_FILE` points at a bigger file made with `ANYPODS_CONFORMANCE_CASES` on the Swift side. */
    private val lines = (System.getenv("ANYPODS_CONFORMANCE_FILE")?.let { File(it).readText() }
        ?: javaClass.getResource("/conformance/parsers.txt")!!.readText()).trimEnd().lines()

    @Test fun payloads() {
        val seen = HashMap<String, Int>()
        val wrong = ArrayList<String>()
        for (line in lines) {
            val (name, input, expected) = line.split(" ", limit = 3).takeIf { it.size == 3 && it[0] in parsers } ?: continue
            seen.merge(name, 1, Int::plus)
            val actual = Canonical.printable(parsers.getValue(name)(Canonical.bytes(input)))
            if (actual != expected) wrong += "$name $input\n  Swift:  $expected\n  Kotlin: $actual"
        }
        assertEquals("parsers without a vector", emptySet<String>(), parsers.keys - seen.keys)
        assertTrue("${wrong.size} of ${seen.values.sum()} differ:\n" + wrong.take(12).joinToString("\n"), wrong.isEmpty())
    }

    @Test fun names() {
        val names = lines.filter { it.startsWith("name '") }.map { it.substringAfter('\'').substringBeforeLast('\'') }
        assertTrue(names.size > 10)
        for (line in lines) when {
            line.startsWith("name '") -> line.substringAfter('\'').substringBeforeLast('\'').let {
                assertEquals(line, "name '$it' ${HeadphoneBrand.infer(it)} ${FormFactor.infer(it)}")
            }
            line.startsWith("same '") -> line.substringAfter('\'').substringBefore("' [").let { a ->
                assertEquals(line, "same '$a' ${list(names.filter { ModelNames.isSameModel(a, it) })}")
            }
        }
    }

    @Test fun soundProfiles() {
        val rows = lines.filter { it.startsWith("sound ") }
        assertEquals(SoundProfile.all.size * 6, rows.size)
        for (row in rows) {
            val id = row.split(" ")[1]
            val bands = row.substringAfter('[').substringBefore(']').split(", ").map(String::toDouble)
            val limit = row.substringAfter("] ").substringBefore(" [").toInt()
            val gains = SoundProfile.all.first { it.id == id }.gains(bands, -limit..limit).map { it.toInt() }
            assertEquals(row, "sound $id ${bands.map { it.toInt() }} $limit $gains")
        }
    }

    @Test fun distance() {
        val rows = lines.filter { it.startsWith("close ") }
        assertTrue(rows.size > 10)
        for (row in rows) {
            val rssi = row.split(" ")[1].toInt()
            val results = listOf(null, -13, 4).flatMap { tx -> listOf(6, -3).map { FastPairAdvert.isClose(rssi, tx, it) } }
            assertEquals(row, "close $rssi ${results.joinToString(" ")}")
        }
    }
}
