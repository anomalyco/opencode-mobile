package ai.opencode.app.embedded

import ai.opencode.app.MainActivity
import ai.opencode.app.R
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Foreground-service shell for the embedded server: the ongoing notification (with Stop) that
 * keeps the child process alive while the app is in the background. The process itself is owned
 * by [EmbeddedServerManager]. Type `specialUse` on Android 14+, where a type is mandatory; on
 * Android 11–13 the service starts without a type, as those versions allow.
 */
class EmbeddedServerService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            EmbeddedServerManager.stop()
            stopSelf()
            return START_NOT_STICKY
        }
        startForeground(NOTIFICATION_ID, notification(running = EmbeddedServerManager.current() != null), foregroundType())
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        // The system took the service down: don't leave a server running without its notification.
        if (EmbeddedServerManager.current() != null) EmbeddedServerManager.stop()
        super.onDestroy()
    }

    private fun foregroundType(): Int =
        if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0

    private fun notification(running: Boolean): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    getString(R.string.app_shen_embedded_channel),
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
        }
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stop = PendingIntent.getService(
            this, 1,
            Intent(this, EmbeddedServerService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(getString(R.string.app_shen_embedded_title))
            .setContentText(
                getString(
                    if (running) R.string.app_shen_embedded_running
                    else R.string.app_shen_embedded_starting,
                ),
            )
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .addAction(
                Notification.Action.Builder(
                    null,
                    getString(R.string.app_shen_embedded_stop),
                    stop,
                ).build(),
            )
            .build()
    }

    companion object {
        const val ACTION_START = "ai.opencode.app.embedded.START"
        const val ACTION_STOP = "ai.opencode.app.embedded.STOP"
        private const val CHANNEL_ID = "shen-embedded-server"
        private const val NOTIFICATION_ID = 0x5348 // "SH"

        /** Refreshes the ongoing notification once /api/info answers. */
        fun notifyRunning(context: Context) {
            // Re-starting the service re-posts the notification, now as running.
            runCatching {
                context.startService(
                    Intent(context, EmbeddedServerService::class.java).setAction(ACTION_START),
                )
            }
        }
    }
}
