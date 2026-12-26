package dev.anypods.tv

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothClass
import android.bluetooth.BluetoothDevice
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.ParcelUuid
import android.os.SystemClock
import dev.anypods.core.AdvertTracker
import dev.anypods.core.FastPairAdvert
import dev.anypods.core.FormFactor
import dev.anypods.core.HeadphoneBrand
import dev.anypods.core.ScanBudget
import dev.anypods.core.unsigned

/** Headphones, not the soundbars and speakers a TV is often connected to. */
@SuppressLint("MissingPermission")
fun BluetoothDevice.isHeadphones(): Boolean {
    val shown = name.orEmpty()
    if (shown.isNotEmpty() && FormFactor.infer(shown) == FormFactor.speaker) return false
    val kind = bluetoothClass ?: return shown.isNotEmpty() && HeadphoneBrand.infer(shown) != HeadphoneBrand.unknown
    if (kind.majorDeviceClass != BluetoothClass.Device.Major.AUDIO_VIDEO) return false
    return when (kind.deviceClass) {
        BluetoothClass.Device.AUDIO_VIDEO_HEADPHONES, BluetoothClass.Device.AUDIO_VIDEO_WEARABLE_HEADSET, BluetoothClass.Device.AUDIO_VIDEO_HANDSFREE,
        BluetoothClass.Device.AUDIO_VIDEO_UNCATEGORIZED -> true
        else -> false
    }
}

/** Bluetooth's own broadcasts come from the Bluetooth app, not from the system itself, so the receiver has to be exported. All are protected. */
internal fun Context.onBroadcast(vararg actions: String, handle: (Intent) -> Unit): BroadcastReceiver {
    val receiver = object : BroadcastReceiver() { override fun onReceive(context: Context, intent: Intent) = handle(intent) }
    val filter = IntentFilter().apply { actions.forEach(::addAction) }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
    else @SuppressLint("UnspecifiedRegisterReceiverFlag") registerReceiver(receiver, filter)
    return receiver
}

internal val Intent.device: BluetoothDevice? get() =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
    else @Suppress("DEPRECATION") getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)

/** Listens for Fast Pair adverts, and listens harder for a few seconds when a headset is deciding whether it is close. */
@SuppressLint("MissingPermission")
class AdvertRadio(private val adapter: BluetoothAdapter?, private val main: Handler, private val onCard: (AdvertTracker.Card, name: String?) -> Unit) {
    private val tracker = AdvertTracker()
    private val budget = ScanBudget()
    private var wanted = false
    private var running: Int? = null
    private val review = Runnable(::adjust)
    /** When each headset was last written to the diagnostics. */
    private val mentioned = HashMap<String, Double>()

    private val callback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val record = result.scanRecord ?: return
            val data = record.getServiceData(FAST_PAIR) ?: return
            heard(data, result.device.address, result.rssi, record.txPowerLevel.takeIf { it != Int.MIN_VALUE }, record.deviceName)
        }

        override fun onScanFailed(errorCode: Int) {
            Trace.add("scan failed: $errorCode")
            running = null
            main.removeCallbacks(review)
            main.postDelayed(review, RETRY_MS)
        }
    }

    fun listen(on: Boolean) {
        if (on == wanted) return
        wanted = on
        Trace.add(if (on) "listening for headphones" else "not listening")
        adjust()
    }

    /** One advert. Separate from the callback so that tests can speak for the radio. */
    fun heard(data: ByteArray, id: String, rssi: Int, txPower: Int?, name: String?) {
        if (now() - (mentioned[id] ?: -1e9) > 30) {
            mentioned.values.removeIf { now() - it > 30 }
            mentioned[id] = now()
            Trace.add("headset …${id.takeLast(5)} at $rssi dBm, sent at ${txPower ?: "?"} dBm, ${data.size} bytes")
        }
        val advert = FastPairAdvert.parse(data.unsigned()) ?: return
        val card = tracker.receive(advert, id, rssi, txPower, now())
        if (card != null) {
            Trace.add("advert at $rssi dBm: $card")
            onCard(card, name)
        }
        if (wanted && wantedMode() != running) adjust()
    }

    private fun now() = SystemClock.elapsedRealtime() / 1000.0
    private fun wantedMode() = if (tracker.closeLookLeft(now()) > 0) ScanSettings.SCAN_MODE_LOW_LATENCY else ScanSettings.SCAN_MODE_BALANCED

    /** Starts, stops or changes the scan. Android ignores an app that restarts too often, so [ScanBudget] has the last word. */
    private fun adjust() {
        main.removeCallbacks(review)
        val scanner = adapter?.takeIf { it.isEnabled }?.bluetoothLeScanner
        if (scanner == null) { running = null; return }   // listen() is called again when Bluetooth comes on
        try {
            if (!wanted) {
                if (running != null) scanner.stopScan(callback)
                running = null
                return
            }
            val mode = wantedMode()
            if (mode != running || budget.isStale(now())) {
                if (budget.tryStart(now())) {
                    if (running != null) scanner.stopScan(callback)
                    val filter = ScanFilter.Builder().setServiceData(FAST_PAIR, byteArrayOf(0), byteArrayOf(0)).build()   // any payload
                    scanner.startScan(listOf(filter), ScanSettings.Builder().setScanMode(mode).build(), callback)
                    running = mode
                } else main.postDelayed(review, RETRY_MS)
            }
        } catch (e: RuntimeException) {   // permission taken away, or Bluetooth going down at this moment
            Trace.add("scan: $e")
            running = null
        }
        val left = tracker.closeLookLeft(now())
        main.postDelayed(review, if (left > 0) (left * 1000).toLong() + 50 else REVIEW_MS)
    }

    /** Bluetooth went off: Android ended the scan without telling the callback. */
    fun reset() { running = null; wanted = false; main.removeCallbacks(review) }

    private companion object {
        val FAST_PAIR: ParcelUuid = ParcelUuid.fromString("0000FE2C-0000-1000-8000-00805F9B34FB")
        const val RETRY_MS = 5_000L
        const val REVIEW_MS = 60_000L
    }
}

/** Finds headphones in pairing mode by a classic search, and pairs with one. */
@SuppressLint("MissingPermission")
class PairingRadio(private val context: Context, private val adapter: BluetoothAdapter?, private val main: Handler, private val events: Events) {
    interface Events {
        fun found(device: BluetoothDevice)
        fun searchEnded()
        fun bonded(device: BluetoothDevice)
        fun bondFailed(why: String)
    }

    private var searching = false
    private var bonding: BluetoothDevice? = null
    private val searchDeadline = Runnable { endSearch() }
    private val bondDeadline = Runnable { failBond("The headphones did not answer. Keep them in pairing mode and try again") }

    init {
        context.onBroadcast(BluetoothDevice.ACTION_FOUND, BluetoothDevice.ACTION_NAME_CHANGED, BluetoothAdapter.ACTION_DISCOVERY_FINISHED, BluetoothDevice.ACTION_BOND_STATE_CHANGED) { intent ->
            when (intent.action) {
                BluetoothDevice.ACTION_FOUND, BluetoothDevice.ACTION_NAME_CHANGED -> intent.device?.let { if (searching && it.isHeadphones()) events.found(it) }
                BluetoothAdapter.ACTION_DISCOVERY_FINISHED -> endSearch()
                BluetoothDevice.ACTION_BOND_STATE_CHANGED -> intent.device?.let { bondChanged(it, intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, 0)) }
            }
        }
    }

    fun search() {
        searching = true
        main.postDelayed(searchDeadline, SEARCH_MS)
        val started = try { adapter?.isEnabled == true && adapter.startDiscovery() } catch (e: SecurityException) { false }
        Trace.add(if (started) "searching" else "the search could not start")
        if (!started) main.post(searchDeadline)
    }

    private fun endSearch() {
        if (!searching) return
        stopSearch()
        events.searchEnded()
    }

    fun stopSearch() {
        searching = false
        main.removeCallbacks(searchDeadline)
        try { adapter?.cancelDiscovery() } catch (_: SecurityException) { }
    }

    fun bond(address: String) {
        val device = adapter?.getRemoteDevice(address) ?: return events.bondFailed("Bluetooth is off")
        bonding = device
        main.postDelayed(bondDeadline, BOND_MS)
        if (device.bondState == BluetoothDevice.BOND_BONDED) return bondChanged(device, BluetoothDevice.BOND_BONDED)
        val started = try { device.createBond() } catch (e: SecurityException) { false }
        Trace.add("pairing with ${device.label}: ${if (started) "started" else "refused"}")
        if (!started) failBond("The TV refused to start pairing. Try again")
    }

    private fun bondChanged(device: BluetoothDevice, state: Int) {
        if (device != bonding) return
        when (state) {
            BluetoothDevice.BOND_BONDED -> { endBond(); Trace.add("paired with ${device.label}"); events.bonded(device) }
            BluetoothDevice.BOND_NONE -> failBond("Pairing did not work. Keep the headphones in pairing mode and try again")
        }
    }

    private fun failBond(why: String) {
        if (bonding == null) return
        endBond()
        Trace.add("pairing failed: $why")
        events.bondFailed(why)
    }

    private fun endBond() { bonding = null; main.removeCallbacks(bondDeadline) }

    private companion object {
        const val SEARCH_MS = 20_000L
        const val BOND_MS = 35_000L
    }
}

@get:SuppressLint("MissingPermission")
internal val BluetoothDevice.label: String get() = "${name ?: "unnamed"} (…${address.takeLast(5)})"
