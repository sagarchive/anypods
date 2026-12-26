package dev.anypods.tv

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.Toast
import dev.anypods.core.BatterySnapshot
import dev.anypods.core.FormFactor
import dev.anypods.core.PopupAdmission
import dev.anypods.core.PopupKind
import dev.anypods.core.PopupPolicy

data class CardAction(val title: String, val run: () -> Unit)

data class Card(
    val kind: PopupKind, val device: String, val form: FormFactor, val title: String, val detail: String?,
    val battery: BatterySnapshot? = null, val actions: List<CardAction> = emptyList(), val seconds: Double,
)

/**
 * The card over whatever the TV is showing. It takes the remote only while it has a button to press; Back closes it.
 * Without the permission to draw over other apps it becomes a plain text message.
 */
class CardWindow(private val context: Context, private val settings: TvSettings) {
    private val main = Handler(Looper.getMainLooper())
    private val windows = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val end = Runnable(::dismiss)
    private var view: CardView? = null
    private var card: Card? = null
    val kind get() = card?.kind
    val device get() = card?.device

    fun show(next: Card) {
        if (PopupPolicy.admit(kind, device, next.kind, next.device, userInitiated = false) == PopupAdmission.drop) return
        Trace.add("card ${next.kind}: ${next.title}")
        if (!Settings.canDrawOverlays(context)) {
            val parts = listOfNotNull(next.title, next.detail, next.battery?.primaryLevel?.let { "$it%" })
            Toast.makeText(context, parts.joinToString(" · "), Toast.LENGTH_LONG).show()
            return
        }
        if (view == null) open(next) else update(next)
        restart(next)
    }

    /** New content for the card that is up. Its time starts again when a button appears or goes. */
    fun update(next: Card) {
        val shown = view ?: return
        val focus = next.actions.isNotEmpty()
        val changed = focus != card?.actions?.isNotEmpty()
        card = next
        shown.show(next)
        if (changed) windows.updateViewLayout(shown, place(focus))
        if (focus) shown.focusAction()
        if (changed) restart(next)
    }

    private fun restart(next: Card) { main.removeCallbacks(end); main.postDelayed(end, (next.seconds * 1000).toLong()) }

    private fun open(next: Card) {
        val fresh = CardView(context, ::dismiss)
        fresh.show(next)
        try {
            windows.addView(fresh, place(next.actions.isNotEmpty()))
        } catch (e: RuntimeException) {   // some TVs report the permission but refuse the window
            return Trace.add("card refused: $e")
        }
        view = fresh
        card = next
        fresh.enter()
        if (next.actions.isNotEmpty()) fresh.focusAction()
    }

    fun dismiss() {
        main.removeCallbacks(end)
        val old = view ?: return
        view = null
        card = null
        // It must not hold the remote while it fades.
        try { windows.updateViewLayout(old, place(focus = false)) } catch (_: IllegalArgumentException) { }
        old.leave { try { windows.removeViewImmediate(old) } catch (_: IllegalArgumentException) { } }
    }

    private fun place(focus: Boolean): WindowManager.LayoutParams {
        @Suppress("DEPRECATION")
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY else WindowManager.LayoutParams.TYPE_SYSTEM_ALERT
        val flags = WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            if (focus) 0 else WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
        return WindowManager.LayoutParams(WRAP_CONTENT, WRAP_CONTENT, type, flags, PixelFormat.TRANSLUCENT).apply {
            gravity = settings.place.gravity
            x = context.dp(32)   // inside the edge some TVs cut off
            y = context.dp(20)
            title = "AnyPods card"
        }
    }
}

@SuppressLint("ViewConstructor")
private class CardView(context: Context, private val onBack: () -> Unit) : FrameLayout(context) {
    private val icon = ImageView(context)
    private val title = context.text(20f, bold = true)
    private val detail = context.text(15f, Ui.soft)
    private val battery = BatteryView(context, stacked = false)
    private val actions = LinearLayout(context)

    init {
        val body = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = context.round(Ui.card, 24, Ui.hairline)
            elevation = context.dp(12).toFloat()
            setPadding(context.dp(22), context.dp(20), context.dp(22), context.dp(20))
        }
        val head = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL }
        head.addView(icon, LinearLayout.LayoutParams(context.dp(38), context.dp(38)))
        val words = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        title.maxLines = 1
        title.ellipsize = android.text.TextUtils.TruncateAt.END
        detail.maxLines = 3
        words.addView(title)
        words.addView(detail, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { topMargin = context.dp(5) })
        head.addView(words, LinearLayout.LayoutParams(0, WRAP_CONTENT, 1f).apply { marginStart = context.dp(16) })
        body.addView(head)
        body.addView(battery, below(16))
        body.addView(actions, below(16))
        // Room for the shadow and the small overshoot when it appears.
        setPadding(context.dp(16), context.dp(16), context.dp(16), context.dp(16))
        clipToPadding = false
        addView(body, LayoutParams(context.dp(380), WRAP_CONTENT))
    }

    private fun below(gap: Int) = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, WRAP_CONTENT).apply { topMargin = context.dp(gap) }

    fun show(card: Card) {
        icon.setImageResource(Ui.icon(card.form))
        title.text = card.title
        detail.text = card.detail
        detail.visibility = if (card.detail == null) View.GONE else View.VISIBLE
        battery.show(card.battery)
        if (actions.childCount != card.actions.size) {
            actions.removeAllViews()
            for (i in card.actions.indices) actions.addView(button(), LinearLayout.LayoutParams(0, context.dp(44), 1f).apply { marginStart = if (i > 0) context.dp(10) else 0 })
        }
        card.actions.forEachIndexed { i, action ->
            (actions.getChildAt(i) as android.widget.TextView).apply { text = action.title; setOnClickListener { action.run() } }
        }
        actions.visibility = if (card.actions.isEmpty()) View.GONE else View.VISIBLE
        contentDescription = listOfNotNull(card.title, card.detail).joinToString(", ")
    }

    private fun button() = context.text(16f, bold = true).apply {
        gravity = Gravity.CENTER
        isFocusable = true
        isClickable = true
        val paint = { focused: Boolean ->
            background = context.round(if (focused) Ui.ink else 0x1FFFFFFF, 22)
            setTextColor(if (focused) Ui.onInk else Ui.ink)
        }
        paint(false)
        setOnFocusChangeListener { _, focused -> paint(focused) }
    }

    fun focusAction() { actions.getChildAt(0)?.let { if (!it.isFocused) it.requestFocus() } }

    fun enter() {
        alpha = 0f
        translationY = -context.dp(18).toFloat()
        scaleX = 0.94f
        scaleY = 0.94f
        animate().alpha(1f).translationY(0f).scaleX(1f).scaleY(1f).setDuration(280).setInterpolator(OvershootInterpolator(1.1f)).start()
    }

    fun leave(done: () -> Unit) {
        animate().alpha(0f).translationY(-context.dp(12).toFloat()).setDuration(180).setInterpolator(DecelerateInterpolator()).withEndAction(done).start()
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (event.keyCode == KeyEvent.KEYCODE_BACK || event.keyCode == KeyEvent.KEYCODE_ESCAPE) {
            if (event.action == KeyEvent.ACTION_UP) onBack()
            return true
        }
        return super.dispatchKeyEvent(event)
    }
}
