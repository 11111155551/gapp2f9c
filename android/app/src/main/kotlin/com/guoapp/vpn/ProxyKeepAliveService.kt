package com.guoapp.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * Keeps the app-local proxy core alive after the user turns it on, until
 * the user turns it off manually in the app. Only this app's checked
 * modules are proxied (core listens on 127.0.0.1 in-process, no TUN /
 * system VPN), so no visible notification is wanted: the foreground
 * notification uses IMPORTANCE_MIN and POST_NOTIFICATIONS is never
 * requested for it, so on Android 13+ it is not shown in the shade
 * (the system may still list the app under running foreground services
 * in task manager / settings, which cannot be removed for an FGS).
 */
class ProxyKeepAliveService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        LocalProxyController.init(this)
        startForegroundCompat()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundCompat()
        // Process was killed / device rebooted / task swiped: if the user
        // left the proxy on, bring the core back from the saved profile.
        LocalProxyController.restoreIfDesired(this)
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Swiping the task away must not stop the proxy; only the manual
        // switch in the app does.
        super.onTaskRemoved(rootIntent)
    }

    private fun startForegroundCompat() {
        val notification = buildNotification(this)
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (error: Exception) {
            Log.w(TAG, "startForeground failed: ${error.message}")
        }
    }

    companion object {
        private const val TAG = "GuoConcord"
        private const val CHANNEL_ID = "guo_proxy_keepalive"
        private const val NOTIFICATION_ID = 0x4750

        fun start(context: Context) {
            runCatching {
                ContextCompat.startForegroundService(
                    context,
                    Intent(context, ProxyKeepAliveService::class.java),
                )
            }.onFailure { Log.w(TAG, "keep-alive service start failed: ${it.message}") }
        }

        fun stop(context: Context) {
            runCatching {
                context.stopService(Intent(context, ProxyKeepAliveService::class.java))
            }
        }

        private fun buildNotification(context: Context): Notification {
            val manager =
                context.getSystemService(NotificationManager::class.java)
            if (Build.VERSION.SDK_INT >= 26 &&
                manager.getNotificationChannel(CHANNEL_ID) == null
            ) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_ID,
                        "节点代理",
                        NotificationManager.IMPORTANCE_MIN,
                    ).apply {
                        setShowBadge(false)
                        enableLights(false)
                        enableVibration(false)
                        setSound(null, null)
                    },
                )
            }
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                .setContentTitle("节点代理运行中")
                .setOngoing(true)
                .setSilent(true)
                .setShowWhen(false)
                .setPriority(NotificationCompat.PRIORITY_MIN)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .build()
        }
    }
}

/** Reboot: restore the proxy if the user left it on. Force-stop is a
 * system restriction — Android will not deliver this or restart anything
 * until the user opens the app again. */
class ProxyBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Intent.ACTION_BOOT_COMPLETED) return
        if (LocalProxyController.isDesired(context)) {
            ProxyKeepAliveService.start(context)
        }
    }
}
