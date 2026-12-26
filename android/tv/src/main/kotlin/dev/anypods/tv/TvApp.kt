package dev.anypods.tv

import android.app.Application
import android.content.Context
import android.util.Log

class TvApp : Application() {
    val engine by lazy { Engine(this) }
}

val Context.engine: Engine get() = (applicationContext as TvApp).engine

/** The last lines of what happened, for the diagnostics screen and `adb logcat -s AnyPods`. Holds no full Bluetooth addresses. */
object Trace {
    private const val KEEP = 300
    private val lines = ArrayDeque<String>()
    private val start = System.nanoTime()

    @Synchronized fun add(line: String) {
        if (lines.size == KEEP) lines.removeFirst()
        lines += "%.2f  %s".format((System.nanoTime() - start) / 1e9, line)
        Log.i("AnyPods", line)
    }

    @Synchronized fun last(count: Int) = lines.takeLast(count)
}
