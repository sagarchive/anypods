package dev.anypods.tv

import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.ImageView
import android.widget.LinearLayout
import dev.anypods.core.ControlRow
import dev.anypods.core.ControlRows
import dev.anypods.core.PairingFlow

/** The app's screen: the headphones on the left, everything that can be changed on the right. */
@SuppressLint("MissingPermission")
class MainActivity : Activity() {
    private lateinit var icon: ImageView
    private lateinit var name: android.widget.TextView
    private lateinit var status: android.widget.TextView
    private lateinit var battery: BatteryView
    private lateinit var list: RowList
    private val refresh = { render() }
    private val controls by lazy { ControlRowsView(this) { command, settling -> engine.change(command, settling) } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val side = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER_VERTICAL; setPadding(dp(56), 0, dp(24), 0) }
        icon = ImageView(this)
        name = text(28f, bold = true)
        status = text(16f, Ui.soft).apply { setLineSpacing(0f, 1.2f) }
        battery = BatteryView(this, stacked = true)
        side.addView(icon, LinearLayout.LayoutParams(dp(72), dp(72)))
        side.addView(name, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT).apply { topMargin = dp(24) })
        side.addView(status, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT).apply { topMargin = dp(8) })
        side.addView(battery, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT).apply { topMargin = dp(28) })
        list = RowList(this)
        val screen = LinearLayout(this).apply { setBackgroundColor(Ui.canvas) }
        screen.addView(side, LinearLayout.LayoutParams(0, MATCH_PARENT, 4f))
        screen.addView(list, LinearLayout.LayoutParams(0, MATCH_PARENT, 6f).apply { marginEnd = dp(40) })
        setContentView(screen)
    }

    override fun onStart() {
        super.onStart()
        list.startOver()
        engine.observe(refresh)
        engine.start()
        engine.wake()
        WatchService.start(this)
        render()
    }

    override fun onStop() {
        super.onStop()
        engine.forget(refresh)
    }

    /** Back from a system question or settings screen. */
    override fun onResume() {
        super.onResume()
        engine.start()
        render()
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        // Android stops asking after two refusals and answers "no" by itself.
        val refused = permissions.filter { it !in Need.alongside && checkSelfPermission(it) != android.content.pm.PackageManager.PERMISSION_GRANTED }
        if (refused.isNotEmpty() && refused.none(::shouldShowRequestPermissionRationale)) openAppSettings()
        WatchService.start(this)
        engine.start()
    }

    private fun render() {
        val headset = engine.headset
        icon.setImageResource(if (headset == null) R.drawable.ic_headphones else Ui.icon(headset.formFactor))
        icon.imageAlpha = if (headset == null) 90 else 255
        name.text = headset?.name ?: "No headphones connected"
        val adapter = bluetooth
        status.text = when {
            adapter == null -> "This TV has no Bluetooth."
            headset == null -> if (engine.settings.cards) "Open the case next to the TV, or put headphones in pairing mode." else "Cards are switched off."
            headset.problem != null -> headset.problem
            !headset.hasControls -> "Connected. AnyPods does not know how to control this model yet."
            headset.isSilent -> "Connected, but its controls do not answer. The maker's app on a phone may be using them: close it, then open AnyPods again."
            headset.capabilities == null -> "Connected. Reading its settings…"
            else -> "Connected"
        }
        battery.show(headset?.battery)
        list.show(setupRows() + controlRows(headset) + pairingRows() + cardRows() + aboutRows())
    }

    private fun header(id: String, title: String) = Row("header.$id", title, isHeader = true)

    // Setup

    private fun setupRows(): List<Row> {
        val needs = Need.open(this).filter { it != Need.locationAlways || Need.location !in Need.open(this) }
        if (needs.isEmpty()) return emptyList()
        return listOf(header("setup", "Finish setting up")) + needs.map { need -> Row("need.$need", need.title, detail = need.why) { settle(need) } }
    }

    @Suppress("DEPRECATION")
    private fun settle(need: Need) {
        val permissions = Need.permissions(need)
        when {
            permissions.isNotEmpty() -> requestPermissions((permissions + if (need == Need.nearbyDevices) Need.alongside else emptyList()).toTypedArray(), 1)
            need == Need.bluetooth -> open(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE)) || open(Intent(Settings.ACTION_SETTINGS))
            need == Need.locationSwitch -> open(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)) || open(Intent(Settings.ACTION_SETTINGS))
            need == Need.overlay -> if (!open(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))) explainOverlay()
        }
    }

    /** Some TVs left this settings screen out. The permission can then only be given from a computer. */
    private fun explainOverlay() {
        Panel(this, "This TV has no screen for it", "Turn on USB or network debugging and run this once on a computer:\n\nadb shell \"appops set $packageName SYSTEM_ALERT_WINDOW allow; appops write-settings\"\n\nUntil then cards show as plain text messages.", listOf("OK"), 0) {}.show()
    }

    private fun open(intent: Intent): Boolean = try { startActivityForResult(intent, 2); true } catch (_: RuntimeException) { false }
    private fun openAppSettings() { open(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))) }

    // Headphones

    private fun controlRows(headset: ConnectedHeadset?): List<Row> {
        val caps = headset?.capabilities ?: return emptyList()
        val state = headset.state ?: return emptyList()
        return ControlRows.build(caps, state).map(controls::row)
    }

    private fun pairingRows(): List<Row> {
        if (!Need.canWatch(this) || bluetooth?.isEnabled != true) return emptyList()
        val rows = arrayListOf(header("paired", "Headphones"))
        for (device in engine.paired) {
            val connected = engine.isConnected(device)
            val title = device.name ?: "Headphones"
            rows += Row("paired.${device.address}", title, if (connected) "Connected" else if (engine.isConnecting(device)) "Connecting…" else "Not connected") {
                if (!connected) engine.connect(device)
                else Panel(this, "Disconnect $title?", "The sound comes back to the TV's own speakers.", listOf("Cancel", "Disconnect"), 0) { if (it == 1) engine.disconnect(device) }.show()
            }
        }
        val status = engine.pairingStatus
        val detail = when (status) {
            PairingFlow.Status.Searching -> "Searching. Keep the headphones in pairing mode."
            PairingFlow.Status.Pairing -> "Pairing…"
            is PairingFlow.Status.Failed -> status.why
            else -> "Put them in pairing mode first."
        }
        rows += Row("pair", "Pair new headphones", detail = detail) { engine.search() }
        for (found in engine.found) rows += Row("found.${found.id}", found.name, "Pair") { engine.pair(found) }
        return rows
    }

    // This app

    private fun toggle(id: String, title: String, on: Boolean, detail: String? = null, set: (Boolean) -> Unit): Row {
        fun apply(value: Boolean) { set(value); engine.settingsChanged() }
        return Row("setting.$id", title, if (on) "On" else "Off", detail, step = { if ((it > 0) != on) apply(it > 0) }) { apply(!on) }
    }

    private fun cardRows(): List<Row> {
        val settings = engine.settings
        val rows = arrayListOf(header("cards", "Cards over other apps"), toggle("cards", "Show cards", settings.cards) { settings.cards = it })
        if (settings.cards) {
            rows += toggle("pairing", "Offer to pair headphones nearby", settings.pairingCard) { settings.pairingCard = it }
            rows += toggle("changes", "Show changes made on the headphones", settings.changeCards) { settings.changeCards = it }
            rows += toggle("battery", "Warn when the battery is low", settings.lowBattery) { settings.lowBattery = it }
            val places = CardPlace.entries
            fun place(i: Int) { settings.place = places[i]; engine.settingsChanged() }
            rows += Row("setting.place", "Position", settings.place.title, step = { by -> (settings.place.ordinal + by).let { if (it in places.indices) place(it) } }) {
                Panel(this, "Position", null, places.map { it.title }, settings.place.ordinal, ::place).show()
            }
        }
        return rows
    }

    private fun aboutRows(): List<Row> {
        val settings = engine.settings
        return listOf(
            header("app", "AnyPods"),
            toggle("pause", "Pause when I take them off", settings.autoPause) { settings.autoPause = it },
            Row("diagnostics", "Diagnostics", detail = "What AnyPods heard and did, for a bug report.") {
                Panel(this, "Diagnostics", "AnyPods ${BuildConfig.VERSION_NAME} · Android ${Build.VERSION.RELEASE} · ${Build.MANUFACTURER} ${Build.MODEL}\n\n" + Trace.last(24).joinToString("\n"), listOf("Close"), 0) {}.show()
            },
        )
    }
}
