package ai.opencode.feature.system.notifications

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Restarts the notification stream after a reboot or an app update. */
class NotificationStreamBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!SessionNotifications.isStreamTransport) return
        if (intent.action != Intent.ACTION_BOOT_COMPLETED && intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        if (!SessionNotifications.isAvailable) return
        NotificationStreamService.start(context)
    }
}
