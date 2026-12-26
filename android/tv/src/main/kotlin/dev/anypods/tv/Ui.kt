package dev.anypods.tv

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.util.TypedValue
import android.view.View
import android.widget.TextView
import dev.anypods.core.FormFactor
import kotlin.math.min
import kotlin.math.roundToInt

/** The look, like the Mac app's Theme.swift: near-black, one ink, and focus shown by inversion. */
internal object Ui {
    val canvas = 0xFF0E0E0E.toInt()
    val card = 0xFF1B1B1B.toInt()
    val tile = 0xFF191919.toInt()
    val hairline = 0x24FFFFFF
    val ink = 0xFFFFFFFF.toInt()
    val soft = 0xB3FFFFFF.toInt()
    val faint = 0x80FFFFFF.toInt()
    val onInk = 0xFF121212.toInt()
    val onInkSoft = 0xA6121212.toInt()
    val green = 0xFF34C759.toInt()
    val orange = 0xFFFF9F0A.toInt()
    val red = 0xFFFF453A.toInt()

    /** One rule everywhere: green charging, red up to 15, orange up to 30, otherwise ink. */
    fun battery(level: Int, charging: Boolean) = if (charging) green else if (level <= 15) red else if (level <= 30) orange else ink

    fun icon(form: FormFactor) = if (form == FormFactor.earbuds) R.drawable.ic_buds else R.drawable.ic_headphones
}

internal fun Context.dp(value: Number) = (value.toFloat() * resources.displayMetrics.density).roundToInt()

internal fun Context.text(size: Float, color: Int = Ui.ink, bold: Boolean = false) = TextView(this).apply {
    setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
    setTextColor(color)
    typeface = if (bold) Typeface.create("sans-serif-medium", Typeface.NORMAL) else Typeface.SANS_SERIF
    includeFontPadding = false
}

internal fun Context.round(color: Int, radius: Number, border: Int = 0) = GradientDrawable().apply {
    setColor(color)
    cornerRadius = dp(radius).toFloat()
    if (border != 0) setStroke(maxOf(1, dp(1)), border)
}

/** A row of dots lit from the left: how the app draws every amount, on the Mac and here. */
internal class DotMeter(context: Context) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private var shown = 0f
    private var target = -1f
    private var animator: ValueAnimator? = null
    var lit = Ui.ink; set(value) { field = value; invalidate() }
    var unlit = 0x2EFFFFFF; set(value) { field = value; invalidate() }
    var dots = 20
    /** Marks the current position, for amounts the remote can change. */
    var marker = false

    fun set(fraction: Float) {
        if (fraction == target) return
        animator?.cancel()
        val from = if (target < 0) fraction else shown
        target = fraction
        animator = ValueAnimator.ofFloat(from, fraction).apply {
            duration = 180
            addUpdateListener { shown = it.animatedValue as Float; invalidate() }
            start()
        }
        shown = from
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val pitch = width / dots.toFloat()
        val radius = min(pitch * 0.3f, height / 2f)
        val on = (shown * dots).roundToInt()
        for (i in 0 until dots) {
            paint.color = if (i < on) lit else unlit
            canvas.drawCircle(pitch * (i + 0.5f), height / 2f, radius, paint)
        }
        if (marker) {
            paint.color = lit
            val x = (width * shown).coerceIn(radius, width - radius)
            canvas.drawRoundRect(x - radius * 0.8f, 0f, x + radius * 0.8f, height.toFloat(), radius, radius, paint)
        }
    }
}
