package dev.anypods.tv

import android.annotation.SuppressLint
import android.bluetooth.BluetoothA2dp
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothProfile
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.provider.Settings
import android.view.KeyEvent

/** Which headphones the TV sends its sound to. */
@SuppressLint("MissingPermission")
class AudioLinks(private val context: Context, private val adapter: BluetoothAdapter?, private val events: Events) {
    interface Events {
        /** [now] is false for headphones that were connected before this app looked. */
        fun connected(device: BluetoothDevice, now: Boolean)
        fun disconnected(device: BluetoothDevice)
        fun battery(device: BluetoothDevice, level: Int)
    }

    private var profile: BluetoothA2dp? = null

    init {
        context.onBroadcast(BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED, BATTERY_CHANGED) { intent ->
            val device = intent.device ?: return@onBroadcast
            if (intent.action == BATTERY_CHANGED) {
                intent.getIntExtra(BATTERY_LEVEL, -1).let { if (it in 0..100) events.battery(device, it) }
            } else when (intent.getIntExtra(BluetoothProfile.EXTRA_STATE, -1)) {
                BluetoothProfile.STATE_CONNECTED -> events.connected(device, now = true)
                BluetoothProfile.STATE_DISCONNECTED -> events.disconnected(device)
            }
        }
    }

    /** Asks for the list of connected devices. Safe to call again, for example when Bluetooth came back on. */
    fun open() {
        if (profile != null) return
        adapter?.getProfileProxy(context, object : BluetoothProfile.ServiceListener {
            override fun onServiceConnected(which: Int, proxy: BluetoothProfile) {
                profile = proxy as BluetoothA2dp
                try { proxy.connectedDevices.forEach { events.connected(it, now = false) } } catch (_: SecurityException) { }
            }
            override fun onServiceDisconnected(which: Int) { profile = null }
        }, BluetoothProfile.A2DP)
    }

    fun isConnected(device: BluetoothDevice) = try { profile?.getConnectionState(device) == BluetoothProfile.STATE_CONNECTED } catch (_: SecurityException) { false }

    fun paired(): List<BluetoothDevice> =
        try { adapter?.bondedDevices.orEmpty().filter { it.isHeadphones() }.sortedBy { it.name.orEmpty().lowercase() } } catch (_: SecurityException) { emptyList() }

    /**
     * There is no public call for this, and newer Android versions keep the hidden one for system apps. False means the
     * person has to do it, in the TV's Bluetooth settings or by taking the headphones out of their case.
     */
    fun connect(device: BluetoothDevice) = hidden("connect", device)
    fun disconnect(device: BluetoothDevice) = hidden("disconnect", device)

    private fun hidden(call: String, device: BluetoothDevice): Boolean {
        val proxy = profile ?: return false
        return try {
            (BluetoothA2dp::class.java.getMethod(call, BluetoothDevice::class.java).invoke(proxy, device) == true).also { Trace.add("$call ${device.label}: $it") }
        } catch (e: ReflectiveOperationException) {
            Trace.add("$call is not open to apps on this TV (${(e.cause ?: e).javaClass.simpleName})")
            false
        }
    }

    /** What Android itself knows, for headphones without a protocol of ours. */
    fun systemBattery(device: BluetoothDevice): Int? =
        try { (BluetoothDevice::class.java.getMethod("getBatteryLevel").invoke(device) as? Int)?.takeIf { it in 0..100 } } catch (_: ReflectiveOperationException) { null }

    fun playback(play: Boolean) {
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (!play && !audio.isMusicActive) return
        val key = if (play) KeyEvent.KEYCODE_MEDIA_PLAY else KeyEvent.KEYCODE_MEDIA_PAUSE
        audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, key))
        audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, key))
    }

    companion object {
        private const val BATTERY_CHANGED = "android.bluetooth.device.action.BATTERY_LEVEL_CHANGED"
        private const val BATTERY_LEVEL = "android.bluetooth.device.extra.BATTERY_LEVEL"

        /** The TV's own Bluetooth screen, wherever this maker put it. */
        fun openSettings(context: Context) {
            for (action in listOf(Settings.ACTION_BLUETOOTH_SETTINGS, Settings.ACTION_SETTINGS)) {
                try { return context.startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } catch (_: RuntimeException) { }
            }
        }
    }
}
