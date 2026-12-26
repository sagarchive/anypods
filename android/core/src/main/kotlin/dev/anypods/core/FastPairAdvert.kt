package dev.anypods.core

/** Google Fast Pair service data (UUID 0xFE2C). Mirrors FastPairAdvert.swift. */
sealed interface FastPairAdvert {
    data class PairingMode(val modelID: Int) : FastPairAdvert
    data class AccountData(val showUI: Boolean, val battery: BatterySnapshot?) : FastPairAdvert

    companion object {
        fun parse(d: IntArray): FastPairAdvert? {
            if (d.size == 3) return PairingMode((d[0] shl 16) or (d[1] shl 8) or d[2])
            if (d.size < 4 || d[0] and 0x0F != 0) return null
            var i = 1
            fun field(): Pair<Int, IntArray>? {
                if (i >= d.size) return null
                val length = d[i] shr 4
                val type = d[i] and 0x0F
                if (i + 1 + length > d.size) return null
                return (type to d.copyOfRange(i + 1, i + 1 + length)).also { i += 1 + length }
            }
            val filter = field()?.takeIf { it.first == 0 || it.first == 2 } ?: return null
            field()?.takeIf { it.first == 1 } ?: return null   // salt
            var showUI = filter.first == 0
            val extra = field()?.takeIf { (it.first == 3 || it.first == 4) && it.second.size == 3 } ?: return AccountData(showUI, null)
            showUI = showUI && extra.first == 3
            return AccountData(showUI, battery(extra.second))
        }

        private fun battery(v: IntArray): BatterySnapshot? {
            fun level(b: Int) = (b and 0x7F).takeIf { it != 0x7F }
            fun charging(b: Int) = level(b)?.let { b and 0x80 != 0 }
            return BatterySnapshot(
                left = level(v[0]), right = level(v[1]), caseLevel = level(v[2]),
                isLeftCharging = charging(v[0]), isRightCharging = charging(v[1]), isCaseCharging = charging(v[2]),
            ).takeUnless { it.isEmpty }
        }

        /** Free-space loss puts the signal at `txPower - 41` one metre away. [margin] is how much weaker still counts as close. */
        fun isClose(rssi: Int, txPower: Int?, margin: Int = 6) = rssi < 0 && rssi >= (txPower ?: -13) - 41 - margin
    }
}
