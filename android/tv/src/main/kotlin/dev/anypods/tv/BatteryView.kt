package dev.anypods.tv

import android.annotation.SuppressLint
import android.content.Context
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import dev.anypods.core.BatterySnapshot

/** The parts a headset reports: left, right and case for earbuds, one number for headphones. */
@SuppressLint("ViewConstructor")
internal class BatteryView(context: Context, private val stacked: Boolean) : LinearLayout(context) {
    init { orientation = if (stacked) VERTICAL else HORIZONTAL }

    fun show(battery: BatterySnapshot?) {
        removeAllViews()
        visibility = if (battery == null || battery.isEmpty) View.GONE else View.VISIBLE
        if (battery == null) return
        val parts = listOf(
            Triple("Left", battery.left, battery.isLeftCharging), Triple("Right", battery.right, battery.isRightCharging),
            Triple("Case", battery.caseLevel, battery.isCaseCharging), Triple("Battery", battery.device, battery.isCharging),
        ).filter { it.second != null }
        parts.forEachIndexed { i, (name, level, charging) -> addView(part(name, level!!, charging == true), place(i)) }
    }

    private fun place(i: Int) =
        if (stacked) LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = if (i > 0) context.dp(14) else 0 }
        else LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply { marginStart = if (i > 0) context.dp(16) else 0 }

    private fun part(name: String, level: Int, charging: Boolean) = LinearLayout(context).apply {
        orientation = VERTICAL
        contentDescription = "$name $level%" + if (charging) ", charging" else ""
        val line = LinearLayout(context)
        line.addView(context.text(14f, Ui.soft).apply { text = name }, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
        line.addView(context.text(14f, bold = true).apply { text = context.getString(R.string.percent, level); gravity = Gravity.END })
        addView(line)
        addView(DotMeter(context).apply { dots = if (stacked) 24 else 12; lit = Ui.battery(level, charging); set(level / 100f) },
            LayoutParams(LayoutParams.MATCH_PARENT, context.dp(8)).apply { topMargin = context.dp(7) })
    }
}
