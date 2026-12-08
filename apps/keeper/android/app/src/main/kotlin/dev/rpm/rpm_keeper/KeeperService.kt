package dev.rpm.rpm_keeper

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat

/**
 * Foreground service: keeps the process (and the Dart relay subscription in the
 * Application-owned engine) alive, and holds a Wi-Fi lock so the relay stream
 * answers promptly. UNVERIFIED: behaviour under Doze and OEM battery savers.
 */
class KeeperService : Service() {
    private var wifiLock: WifiManager.WifiLock? = null

    companion object {
        // Minimum importance: no status-bar icon, no sound, folded at the
        // bottom of the shade. A new id because a channel's importance
        // cannot be lowered once created; the old one is deleted.
        const val CH_STATUS = "listening"
        private const val CH_STATUS_OLD = "status"
        private const val CH_REQUEST = "requests"
        private const val ID_STATUS = 1
        private const val ID_REQUEST = 2

        private fun channels(ctx: Context) {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            nm.deleteNotificationChannel(CH_STATUS_OLD)
            nm.createNotificationChannel(
                NotificationChannel(CH_STATUS, "Running in the background", NotificationManager.IMPORTANCE_MIN).apply {
                    description = "Android requires this while RPM listens for your computer. You can turn it off; requests still arrive."
                    setShowBadge(false)
                },
            )
            nm.createNotificationChannel(
                NotificationChannel(CH_REQUEST, "Approval requests", NotificationManager.IMPORTANCE_HIGH),
            )
        }

        private fun openApp(ctx: Context, request: Boolean = false): PendingIntent = PendingIntent.getActivity(
            ctx, if (request) 1 else 0,
            Intent(ctx, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(MainActivity.EXTRA_REQUEST, request),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        /** Request notification. Text comes from the keeper's own registry. */
        fun postRequest(ctx: Context, title: String, subtitle: String) {
            channels(ctx)
            val n = NotificationCompat.Builder(ctx, CH_REQUEST)
                .setSmallIcon(android.R.drawable.ic_lock_lock)
                .setContentTitle(title)
                .setContentText(subtitle)
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setCategory(NotificationCompat.CATEGORY_CALL)
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setContentIntent(openApp(ctx, true))
                .setFullScreenIntent(openApp(ctx, true), true)
                .setAutoCancel(true)
                .setTimeoutAfter(60_000)
                .build()
            ctx.getSystemService(NotificationManager::class.java).notify(ID_REQUEST, n)
        }

        fun clearRequest(ctx: Context) =
            ctx.getSystemService(NotificationManager::class.java).cancel(ID_REQUEST)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        channels(this)
        val status = intent?.getStringExtra("status") ?: "Running"
        val n: Notification = NotificationCompat.Builder(this, CH_STATUS)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentTitle("RPM")
            .setContentText(status)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setSilent(true)
            .setShowWhen(false)
            .setOngoing(true)
            .setContentIntent(openApp(this))
            .build()
        // specialUse only exists from API 34; passing it earlier can throw.
        val type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0
        ServiceCompat.startForeground(this, ID_STATUS, n, type)
        if (wifiLock == null) {
            val wm = applicationContext.getSystemService(WifiManager::class.java)
            @Suppress("DEPRECATION")
            wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "rpm:keeper").apply {
                setReferenceCounted(false)
                acquire()
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        wifiLock?.release()
        wifiLock = null
        super.onDestroy()
    }
}
