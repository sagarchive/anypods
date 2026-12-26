package dev.anypods.core.sony

import dev.anypods.core.BatterySnapshot
import dev.anypods.core.MultipointDevice
import dev.anypods.core.WearStatus
import dev.anypods.core.bytes
import dev.anypods.core.sony.SonyCommand.Companion.flag
import dev.anypods.core.sony.SonyCommand.Companion.t1
import dev.anypods.core.sony.SonyCommand.Companion.t2
import dev.anypods.core.text

/** Discovery, battery, system settings and multipoint. Mirrors SonyDiscovery, SonySystemAndAudio and SonyMultipoint.swift. */
object SonySystem {
    /** Function ids a headset lists as supported. */
    object Fn {
        const val BATTERY = 0x20
        const val LR_BATTERY = 0x21
        const val CASE_BATTERY = 0x22
        const val AUTO_OFF = 0x24
        const val AUTO_OFF_WEAR = 0x25
        const val PRESET_EQ = 0x50
        const val PRESET_EQ_ULT = 0x53
        const val CUSTOM_EQ = 0x55
        const val ULT_BUTTON = 0x58
        val noise = 0x61..0x6D
        const val NOISE_BUTTON = 0x69
        val generalSettings = 0xD1..0xD4
        const val CONNECTION_MODE = 0xE1
        const val UPSCALING = 0xE2
        const val SPEAK_TO_CHAT = 0xF2
        const val BUTTONS = 0xF3
        const val SPEAK_TO_CHAT_ALT = 0xFC
        const val BUTTONS_LIMITED = 0xFE
        // Table 2
        const val T2_MULTIPOINT = 0x30
        const val T2_MULTIPOINT_COD = 0x32
        const val T2_VOLUME_LIMIT = 0x55
        const val T2_WEARING = 0xF0
        /** Safe Listening variants, the preferred one first, with the type to ask for. */
        val t2SafeListening = listOf(0x52 to 2, 0x53 to 3, 0x50 to 0, 0x51 to 1)
    }

    // Discovery

    data class ProtocolInfo(val version: Int, val hasTable2: Boolean)

    fun protocolInfo(p: IntArray): ProtocolInfo? =
        if (p.size < 4 || p[0] != 1 || p[1] != 0) null else ProtocolInfo(p[2] shl 8 or p[3], p.size >= 6 && p[5] != 0)

    fun functions(p: IntArray): Set<Int>? =
        if (p.size < 3 || p[0] != 7 || p[1] != 0 || p.size < 3 + p[2] * 2) null else (0 until p[2]).mapTo(LinkedHashSet()) { p[3 + it * 2] }

    fun infoText(p: IntArray, type: Int): String? =
        if (p.size < 3 || p[0] != 5 || p[1] != type || p[2] == 0 || p.size < 3 + p[2]) null
        else p.text(3, p[2]).trim { it.isWhitespace() || it.isISOControl() }

    // Battery: 23 (reply) or 25 (announcement), <type>, <level>, <charging>, and the same again for the right bud

    fun getBattery(type: Int) = t1(0x22, type)

    fun battery(p: IntArray, over: BatterySnapshot?): BatterySnapshot? {
        if (p.size < 4 || (p[0] != 0x23 && p[0] != 0x25)) return null
        fun level(b: Int) = b.takeIf { it <= 100 }
        val o = over ?: BatterySnapshot()
        return when (p[1]) {
            0 -> BatterySnapshot(o.left, o.right, o.caseLevel, level(p[2]), p[3] != 0, o.isLeftCharging, o.isRightCharging, o.isCaseCharging)
            1 -> if (p.size < 6) null else
                BatterySnapshot(level(p[2]), level(p[4]), o.caseLevel, o.device, o.isCharging, p[3] != 0, p[5] != 0, o.isCaseCharging)
            2 -> BatterySnapshot(o.left, o.right, level(p[2]), o.device, o.isCharging, o.isLeftCharging, o.isRightCharging, p[3] != 0)
            else -> null
        }
    }

    // Wearing

    val getWearing = t2(0xF2, 0)

    fun wearing(p: IntArray): WearStatus? = if (p.size < 3 || (p[0] != 0xF3 && p[0] != 0xF5) || p[1] != 0) null else when (p[2]) {
        0 -> WearStatus.worn
        1 -> WearStatus.unknown
        2 -> WearStatus.rightOnly
        3 -> WearStatus.leftOnly
        4 -> WearStatus.notWorn
        else -> null
    }

    // Speak-to-Chat

    fun getSpeakToChat(type: Int) = t1(0xF6, type)
    fun setSpeakToChat(type: Int, on: Boolean) = t1(0xF8, type, flag(on), flag(false))
    fun speakToChat(p: IntArray): Boolean? =
        if (p.size < 3 || (p[0] != 0xF7 && p[0] != 0xF9) || (p[1] != 0x02 && p[1] != 0x0C)) null else flag(p[2])

    // Auto power-off

    const val AUTO_OFF_TIMER = 0x04
    const val AUTO_OFF_WEAR = 0x05
    private const val AUTO_OFF_DISABLED = 0x11
    val autoOffMinutes = linkedMapOf(0x00 to 5, 0x04 to 15, 0x01 to 30, 0x02 to 60, 0x03 to 180, AUTO_OFF_DISABLED to null)
    data class AutoOff(val minutes: Int?, val lastByte: Int)

    fun getAutoOff(type: Int) = t1(0x26, type)

    fun setAutoOff(type: Int, minutes: Int?, lastByte: Int): SonyCommand? {
        val byte = autoOffMinutes.entries.firstOrNull { it.value == minutes }?.key ?: return null
        return t1(0x28, type, byte, if (byte == AUTO_OFF_DISABLED) lastByte else byte)
    }

    fun autoOff(p: IntArray): AutoOff? {
        if (p.size < 4 || (p[0] != 0x27 && p[0] != 0x29) || (p[1] != AUTO_OFF_TIMER && p[1] != AUTO_OFF_WEAR) || p[2] !in autoOffMinutes) return null
        return AutoOff(autoOffMinutes[p[2]], p[3])
    }

    // Sound quality or a steady connection; DSEE upscaling

    val getPriority = t1(0xE6, 0)
    fun setPriority(quality: Boolean) = t1(0xE8, 0, if (quality) 0 else 1)
    fun priority(p: IntArray): Boolean? = if (p.size < 3 || (p[0] != 0xE7 && p[0] != 0xE9) || p[1] != 0) null else flag(p[2])

    val getUpscaling = t1(0xE6, 1)
    fun setUpscaling(on: Boolean) = t1(0xE8, 1, if (on) 1 else 0)
    fun upscaling(p: IntArray): Boolean? =
        if (p.size < 3 || (p[0] != 0xE7 && p[0] != 0xE9) || p[1] != 1) null else when (p[2]) { 0 -> false; 1 -> true; else -> null }

    // Volume limit (Safe Listening)

    const val LIMIT = 0x05
    fun getSafeListening(type: Int) = t2(0x50, type)
    val getLimitOn = t2(0x52, LIMIT)
    fun setLimitOn(on: Boolean) = t2(0x54, LIMIT, flag(on))
    val getLimitLevel = t2(0x56, LIMIT)
    fun setLimitLevel(level: Int) = t2(0x58, LIMIT, level.coerceIn(0, 4))
    fun limitOn(p: IntArray): Boolean? = if (p.size < 3 || (p[0] != 0x53 && p[0] != 0x55) || p[1] != LIMIT) null else flag(p[2])
    fun limitLevel(p: IntArray): Int? = if (p.size < 3 || (p[0] != 0x57 && p[0] != 0x59) || p[1] != LIMIT) null else p[2].takeIf { it <= 4 }

    // Multipoint. The on/off switch is a "general setting" that is only recognisable by its title.

    fun getSettingInfo(slot: Int) = t1(0xD0, slot)
    fun getSetting(slot: Int) = t1(0xD6, slot)
    fun setSetting(slot: Int, on: Boolean) = t1(0xD8, slot, 0, flag(on))
    data class Setting(val slot: Int, val on: Boolean)

    fun isMultipointTitle(p: IntArray): Boolean {
        if (p.size < 5 || p[0] != 0xD1) return false
        val title = p.text(2, p.size - 2).lowercase()
        return listOf("multipoint", "connect to 2", "2 devices").any(title::contains)
    }

    fun setting(p: IntArray): Setting? =
        if (p.size < 4 || (p[0] != 0xD7 && p[0] != 0xD9) || p[2] != 0) null else flag(p[3])?.let { Setting(p[1], it) }

    const val CLASSIC = 0x00
    const val SWITCH_SOURCE = 0x01
    const val CLASSIC_COD = 0x02
    fun getMultipointCapability(type: Int) = t2(0x30, type)
    fun maxConnected(p: IntArray): Int? = if (p.size < 5 || p[0] != 0x31 || (p[1] != CLASSIC && p[1] != CLASSIC_COD)) null else p[3]
    fun getDevices(type: Int) = t2(0x36, type)

    /** Per device: address as text (17), order (1, 0 = not connected), class of device (3, one type only), name. Then who is playing. */
    fun devices(p: IntArray): List<MultipointDevice>? {
        if (p.size < 4 || (p[0] != 0x37 && p[0] != 0x39) || (p[1] != CLASSIC && p[1] != CLASSIC_COD)) return null
        val skip = if (p[1] == CLASSIC_COD) 3 else 0
        var i = 3
        val list = List(p[2]) {
            if (i + 19 + skip > p.size) return null
            val address = p.text(i, 17).uppercase()
            val connected = p[i + 17] > 0
            val length = p[i + 18 + skip]
            i += 19 + skip
            if (i + length > p.size) return null
            MultipointDevice(address, p.text(i, length).ifEmpty { "Bluetooth Device" }, connected, false).also { i += length }
        }
        if (i >= p.size) return null
        val playing = p[i]
        return list.mapIndexed { n, device -> device.copy(isCurrentSource = device.connected && n == playing) }
    }

    /** [action]: 0 disconnect, 1 connect, 2 unpair. */
    fun setDevice(type: Int, action: Int, address: String): SonyCommand? = macText(address)?.let { t2(*(bytes(0x3C, type, action) + it)) }
    fun switchSource(address: String): SonyCommand? = macText(address)?.let { t2(*(bytes(0x3C, SWITCH_SOURCE) + it)) }

    private val mac = Regex("([0-9A-F]{2}:){5}[0-9A-F]{2}")
    private fun macText(address: String): IntArray? =
        address.trim().replace("-", ":").uppercase().takeIf(mac::matches)?.map { it.code }?.toIntArray()
}
