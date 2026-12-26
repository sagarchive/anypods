package dev.anypods.tv

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build

/** Keeps the app alive while other apps are on screen. The work itself is in [Engine]. */
class WatchService : Service() {
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> startForeground(1, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
                // Android 10 and 11 hide scan results from a service that does not say it uses location.
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ->
                    startForeground(1, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE or ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
                else -> startForeground(1, notification())
            }
        } catch (e: RuntimeException) {   // SecurityException, or not allowed to start from here
            Trace.add("cannot stay in the background: $e")
            stopSelf()
            return START_NOT_STICKY
        }
        engine.start()
        return START_STICKY
    }

    private fun notification(): Notification {
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        @Suppress("DEPRECATION")
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel(CHANNEL, "Watching for headphones", NotificationManager.IMPORTANCE_MIN))
            Notification.Builder(this, CHANNEL)
        } else Notification.Builder(this).setPriority(Notification.PRIORITY_MIN)
        return builder.setSmallIcon(R.drawable.ic_headphones).setContentTitle("AnyPods is watching for headphones").setContentIntent(open).build()
    }

    companion object {
        private const val CHANNEL = "watch"

        fun start(context: Context) {
            if (!Need.canWatch(context)) return
            val intent = Intent(context, WatchService::class.java)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent) else context.startService(intent)
            } catch (e: RuntimeException) {
                Trace.add("cannot start in the background: $e")
            }
        }
    }
}

/** After the TV starts, and after an update of this app. */
class StartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) WatchService.start(context)
    }
}
