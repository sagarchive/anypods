package dev.anypods.core

enum class PopupKind { nearby, caseOpened, connected, modeChanged, lowBattery }
enum class PopupAdmission { show, morph, drop }

/** Which card may replace which. Mirrors PopupPolicy.swift. */
object PopupPolicy {
    fun admit(visible: PopupKind?, visibleDevice: String?, incoming: PopupKind, incomingDevice: String?, userInitiated: Boolean): PopupAdmission {
        if (visible == null) return PopupAdmission.show
        val same = !visibleDevice.isNullOrEmpty() && visibleDevice.equals(incomingDevice, ignoreCase = true)
        val live = visible == PopupKind.caseOpened || visible == PopupKind.nearby || visible == PopupKind.connected
        return when {
            same && incoming == PopupKind.connected && (visible == PopupKind.caseOpened || visible == PopupKind.nearby) -> PopupAdmission.morph
            same && visible == PopupKind.connected && (incoming == PopupKind.connected || incoming == PopupKind.caseOpened) -> PopupAdmission.drop
            same && visible == PopupKind.caseOpened && incoming == PopupKind.caseOpened -> PopupAdmission.drop
            live && incoming == PopupKind.modeChanged -> if (userInitiated) PopupAdmission.show else PopupAdmission.drop
            else -> PopupAdmission.show
        }
    }
}

/** Warns once per step on the way down, and again only after a charge. */
class LowBatteryWatch(private val steps: List<Int> = listOf(20, 10)) {
    private var warned: Int? = null

    fun shouldWarn(battery: BatterySnapshot?): Int? {
        val buds = battery ?: return null
        val level = buds.device ?: listOfNotNull(buds.left, buds.right).minOrNull() ?: return null
        val step = steps.filter { level <= it }.minOrNull()
        if (step == null) { warned = null; return null }
        if (warned?.let { step >= it } == true) return null
        warned = step
        return level
    }
}

/** Pauses playback when both buds come out, and resumes only what it paused. Mirrors AutoPauseStateMachine. */
class AutoPause {
    enum class Action { none, pause, resume }

    private var last: WearStatus? = null
    private var pausedByApp = false

    fun handle(status: WearStatus, enabled: Boolean): Action {
        val before = last
        last = status
        if (!enabled) { pausedByApp = false; return Action.none }
        if (status == WearStatus.notWorn && before?.isWorn == true) { pausedByApp = true; return Action.pause }
        if (status.isWorn && pausedByApp) { pausedByApp = false; return Action.resume }
        return Action.none
    }
}

/** Model names by 3-byte Fast Pair ID, and the rules for recognising a model by name. */
class ModelNames(private val byFastPairID: Map<String, String>) {
    fun name(modelID: Int): String? = byFastPairID[hexID(modelID)]

    companion object {
        fun hexID(modelID: Int) = "%06X".format(modelID)

        /**
         * Whether two names are the same model. Ignores case, spaces, punctuation and a brand prefix on either side.
         * "CMF Buds" is not "CMF Buds Pro": pressing Pair on one must never pair the other.
         */
        fun isSameModel(a: String?, b: String?): Boolean {
            fun plain(s: String?) = (s ?: "").lowercase().filter { it.isLetterOrDigit() }
            val x = plain(a)
            val y = plain(b)
            if (x.length < 4 || y.length < 4) return x == y && x.isNotEmpty()
            return x.endsWith(y) || y.endsWith(x)
        }
    }
}
