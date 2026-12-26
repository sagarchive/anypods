package dev.anypods.tv

import android.annotation.SuppressLint
import android.app.Dialog
import android.content.Context
import android.graphics.Rect
import android.os.Bundle
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import dev.anypods.core.ControlRow
import dev.anypods.core.HeadphoneCommand

/** One line on the screen. [ok] is the remote's middle button, [step] left (-1) and right (+1). */
class Row(
    val id: String, val title: String, val value: String? = null, val detail: String? = null, val fraction: Float? = null,
    val isHeader: Boolean = false, val step: ((Int) -> Unit)? = null, val ok: (() -> Unit)? = null,
)

/** Turns the headset's control rows into lines on the screen. */
internal class ControlRowsView(private val context: Context, private val change: (HeadphoneCommand, settling: Boolean) -> Unit) {
    fun row(row: ControlRow): Row = when (row) {
        is ControlRow.Header -> Row(row.id, row.title, isHeader = true)
        is ControlRow.Info -> Row(row.id, row.title, row.value, ok = {})   // focusable, so that the remote can scroll to it
        is ControlRow.Toggle -> Row(row.id, row.title, if (row.on) "On" else "Off", step = { if ((it > 0) != row.on) change(row.command(it > 0), false) }) { change(row.command(!row.on), false) }
        is ControlRow.Choice -> {
            fun pick(i: Int, settling: Boolean) = change(row.options[i].command, settling)
            Row(row.id, row.title, row.selected?.let { row.options[it].title } ?: row.none, step = { by ->
                val next = row.selected?.plus(by) ?: 0
                if (next in row.options.indices) pick(next, true)
            }) { Panel(context, row.title, null, row.options.map { it.title }, row.selected ?: 0) { pick(it, false) }.show() }
        }
        is ControlRow.Level -> Row(row.id, row.title, row.label, fraction = (row.value - row.range.first) / (row.range.last - row.range.first).toFloat(), step = {
            (row.value + it).let { next -> if (next in row.range) change(row.command(next), true) }
        }) {}
        is ControlRow.Action -> Row(row.id, row.title) {
            val question = row.confirm
            if (question == null) change(row.command, false)
            else Panel(context, "${row.title}?", question, listOf("Cancel", row.title), 0) { if (it == 1) change(row.command, false) }.show()
        }
    }
}

/** Keeps the line the remote stands on away from the edges, so that the next ones can be seen and no TV cuts it off. */
@SuppressLint("ViewConstructor")
internal open class RoomyScroll(context: Context) : ScrollView(context) {
    init { isVerticalScrollBarEnabled = false }
    override fun computeScrollDeltaToGetChildRectOnScreen(rect: Rect): Int =
        super.computeScrollDeltaToGetChildRectOnScreen(Rect(rect).apply { inset(0, -minOf(context.dp(110), (this@RoomyScroll.height - rect.height()) / 2)) })
}

/** Lines in a column. The remote's focus stays on the same line while values change, and close by when lines come and go. */
@SuppressLint("ViewConstructor")
internal class RowList(context: Context) : RoomyScroll(context) {
    private val column = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
    private var ids = emptyList<String>()
    /** Until the remote was used, the first line is the one to stand on: the headset's controls can arrive a second late. */
    private var used = false

    init {
        isFocusable = false
        clipToPadding = false
        setPadding(0, context.dp(36), 0, context.dp(36))
        addView(column, FrameLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean { used = true; return super.dispatchKeyEvent(event) }

    /** The screen was opened again, perhaps hours later: start at the top, not where the remote was left. */
    fun startOver() { used = false; ids = emptyList() }

    fun show(rows: List<Row>) {
        val now = rows.map { it.id }
        if (now != ids) {
            val old = if (ids.isEmpty()) emptyMap() else ids.withIndex().associate { (i, id) -> id to column.getChildAt(i) as RowView }
            val focused = ids.getOrNull(column.indexOfChild(column.focusedChild))
            val position = ids.indexOf(focused)
            column.removeAllViews()
            for (row in rows) column.addView(old[row.id]?.takeIf { it.isHeader == row.isHeader } ?: RowView(context, row.isHeader), LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            ids = now
            rows.forEachIndexed { i, row -> (column.getChildAt(i) as RowView).show(row) }
            val back = if (!used) rows.indexOfFirst { !it.isHeader }
            else if (focused in now) now.indexOf(focused) else (maxOf(position, 0) until now.size).firstOrNull { !rows[it].isHeader } ?: rows.indexOfLast { !it.isHeader }
            if (back >= 0) column.getChildAt(back).requestFocus()
            if (!used) scrollTo(0, 0)
        } else rows.forEachIndexed { i, row -> (column.getChildAt(i) as RowView).show(row) }
    }
}

@SuppressLint("ViewConstructor")
internal class RowView(context: Context, val isHeader: Boolean) : LinearLayout(context) {
    private val title = if (isHeader) context.text(15f, Ui.faint, bold = true) else context.text(18f, bold = true)
    private val detail = context.text(14f, Ui.soft)
    private val value = context.text(17f, Ui.soft)
    private val meter = DotMeter(context).apply { dots = 21; marker = true }
    private var row: Row? = null

    init {
        gravity = Gravity.CENTER_VERTICAL
        if (isHeader) {
            setPadding(context.dp(20), context.dp(24), context.dp(20), context.dp(8))
            addView(title)
        } else {
            isFocusable = true
            isClickable = true
            setPadding(context.dp(20), context.dp(14), context.dp(20), context.dp(14))
            val words = LinearLayout(context).apply { orientation = VERTICAL }
            words.addView(title)
            words.addView(detail, LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { topMargin = context.dp(5) })
            addView(words, LayoutParams(0, WRAP_CONTENT, 1f))
            addView(meter, LayoutParams(context.dp(200), context.dp(16)).apply { marginStart = context.dp(16) })
            value.gravity = Gravity.END
            addView(value, LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { marginStart = context.dp(16) })
            setOnClickListener { row?.ok?.invoke() }
            paint()
        }
    }

    fun show(next: Row) {
        row = next
        title.text = next.title
        if (isHeader) return
        detail.text = next.detail
        detail.visibility = if (next.detail == null) View.GONE else View.VISIBLE
        value.minWidth = if (next.fraction != null) context.dp(40) else 0
        meter.visibility = if (next.fraction == null) View.GONE else View.VISIBLE
        next.fraction?.let(meter::set)
        contentDescription = listOfNotNull(next.title, next.value, next.detail).joinToString(", ")
        paint()
    }

    /** Focus is ink on paper turned around. Arrows appear only where left and right do something. */
    private fun paint() {
        val now = row
        val focused = isFocused
        background = if (focused) context.round(Ui.ink, 16) else null
        title.setTextColor(if (focused) Ui.onInk else Ui.ink)
        detail.setTextColor(if (focused) Ui.onInkSoft else Ui.soft)
        value.setTextColor(if (focused) Ui.onInk else Ui.soft)
        meter.lit = if (focused) Ui.onInk else Ui.ink
        meter.unlit = if (focused) 0x33121212 else 0x2EFFFFFF
        value.text = if (focused && now?.step != null && now.fraction == null) "‹  ${now.value}  ›" else now?.value
    }

    override fun onFocusChanged(gainFocus: Boolean, direction: Int, previouslyFocusedRect: Rect?) {
        super.onFocusChanged(gainFocus, direction, previouslyFocusedRect)
        if (!isHeader) paint()
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        val by = when (keyCode) { KeyEvent.KEYCODE_DPAD_LEFT -> -1; KeyEvent.KEYCODE_DPAD_RIGHT -> 1; else -> 0 }
        val step = row?.step
        if (by != 0 && step != null) { step(by); return true }
        return super.onKeyDown(keyCode, event)
    }
}

/** A list to pick from, or a question, at the right edge of the screen. */
internal class Panel(context: Context, private val heading: String, private val detail: String?, private val options: List<String>, private val selected: Int, private val picked: (Int) -> Unit) :
    Dialog(context, R.style.Panel) {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val column = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL; setPadding(context.dp(16), context.dp(40), context.dp(16), context.dp(40)) }
        column.addView(context.text(24f, bold = true).apply { text = heading; setPadding(context.dp(20), 0, context.dp(20), context.dp(if (detail == null) 16 else 10)) })
        detail?.let { column.addView(context.text(16f, Ui.soft).apply { text = it; setLineSpacing(0f, 1.25f); setPadding(context.dp(20), 0, context.dp(20), context.dp(20)) }) }
        options.forEachIndexed { i, option ->
            val row = RowView(context, isHeader = false)
            row.show(Row("$i", option, if (i == selected && detail == null) "✓" else null) { dismiss(); picked(i) })
            column.addView(row, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            if (i == selected) row.requestFocus()
        }
        val scroll = RoomyScroll(context).apply { isFillViewport = true; setBackgroundColor(Ui.tile); addView(column) }
        val frame = FrameLayout(context).apply { addView(scroll, FrameLayout.LayoutParams(context.dp(400), MATCH_PARENT, Gravity.END)) }
        setContentView(frame, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
    }
}
