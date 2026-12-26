package dev.anypods.tv

import android.Manifest.permission.ACCESS_BACKGROUND_LOCATION
import android.Manifest.permission.ACCESS_FINE_LOCATION
import android.Manifest.permission.BLUETOOTH_CONNECT
import android.Manifest.permission.BLUETOOTH_SCAN
import android.Manifest.permission.POST_NOTIFICATIONS
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.pm.PackageManager
import android.location.LocationManager
import android.os.Build
import android.provider.Settings

val Context.bluetooth: BluetoothAdapter? get() = (getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

/** What the TV still has to allow, in the order the setup rows ask for it. */
enum class Need(val title: String, val why: String) {
    nearbyDevices("Allow Bluetooth", "To find and control headphones."),
    location("Allow location", "This Android version only lets apps look for Bluetooth headphones with it. AnyPods never reads where you are."),
    /** After [nearbyDevices]: without that permission, Android 12 refuses even to ask for this. */
    bluetooth("Turn Bluetooth on", "AnyPods needs it to find and control headphones."),
    locationSwitch("Turn location on", "While it is off, this Android version hides nearby headphones from every app."),
    overlay("Allow cards over other apps", "Without it, cards show only as plain text messages."),
    locationAlways("Allow location all the time", "Only for cards after the TV restarts, before AnyPods was opened once.");

    companion object {
        fun open(context: Context): List<Need> = entries.filter { it.isOpen(context) }

        /** Enough to watch for headphones at all. */
        fun canWatch(context: Context) = !nearbyDevices.isOpen(context) && !location.isOpen(context)

        private val scansCountAsLocation = Build.VERSION.SDK_INT < Build.VERSION_CODES.S
        fun permissions(need: Need): List<String> = when (need) {
            nearbyDevices -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) listOf(BLUETOOTH_SCAN, BLUETOOTH_CONNECT) else emptyList()
            location -> if (scansCountAsLocation) listOf(ACCESS_FINE_LOCATION) else emptyList()
            locationAlways -> if (Build.VERSION.SDK_INT == Build.VERSION_CODES.R) listOf(ACCESS_BACKGROUND_LOCATION) else emptyList()
            else -> emptyList()
        }

        /** Asked for along with [nearbyDevices]: from Android 13 on, text messages from the background need it. Fine without. */
        val alongside: List<String> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) listOf(POST_NOTIFICATIONS) else emptyList()

    }

    @SuppressLint("MissingPermission")
    private fun isOpen(context: Context): Boolean = when (this) {
        bluetooth -> context.bluetooth?.isEnabled == false
        overlay -> !Settings.canDrawOverlays(context)
        locationSwitch -> scansCountAsLocation && !locationIsOn(context)
        else -> permissions(this).any { context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
    }

    private fun locationIsOn(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) return (context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager)?.isLocationEnabled != false
        @Suppress("DEPRECATION")
        return Settings.Secure.getInt(context.contentResolver, Settings.Secure.LOCATION_MODE, 1) != 0
    }
}
