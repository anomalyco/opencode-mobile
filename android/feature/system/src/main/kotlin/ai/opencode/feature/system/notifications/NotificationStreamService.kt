package ai.opencode.feature.system.notifications

import ai.opencode.core.log.AppLog
import ai.opencode.feature.system.R
import android.annotation.SuppressLint
import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.util.concurrent.TimeUnit

/** Keeps the relay's WebSocket open while the app is not in use. */
class NotificationStreamService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var client: OkHttpClient? = null
    private var socket: WebSocket? = null
    private var reconnect: Job? = null
    private var backoffMs = FIRST_BACKOFF_MS
    private var destroyed = false
    private var inForeground = false

    override fun onCreate() {
        super.onCreate()
        SystemNotificationChannels.ensure(this)
        client = OkHttpClient.Builder()
            .pingInterval(20, TimeUnit.SECONDS)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.MILLISECONDS)
            .build()
        showForeground(connected = false)
        connect()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        connect()
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        destroyed = true
        reconnect?.cancel()
        reconnect = null
        socket?.close(1000, "service stopped")
        socket = null
        client?.dispatcher?.executorService?.shutdown()
        client?.connectionPool?.evictAll()
        client = null
        scope.cancel()
        super.onDestroy()
    }

    @Synchronized
    private fun connect() {
        if (destroyed || socket != null) return
        val url = SessionNotifications.shared.streamUrl()
        val token = SessionNotifications.shared.streamToken()
        val http = client
        if (url == null || token.isEmpty() || http == null) {
            scheduleReconnect()
            return
        }
        val request = Request.Builder().url(url).build()
        val created = http.newWebSocket(
            request,
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    webSocket.send(buildJsonObject {
                        put("type", "auth")
                        put("token", token)
                    }.toString())
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (text.length > MAX_MESSAGE_CHARS) return
                    val message = runCatching { Json.parseToJsonElement(text) as? JsonObject }.getOrNull() ?: return
                    when ((message["type"] as? JsonPrimitive)?.contentOrNull) {
                        "ready" -> onReady(webSocket)
                        "push" -> handlePush(webSocket, message)
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    onSocketFinished(webSocket)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    onSocketFinished(webSocket)
                }
            },
        )
        socket = created
    }

    @Synchronized
    private fun onReady(webSocket: WebSocket) {
        if (socket !== webSocket) return
        backoffMs = FIRST_BACKOFF_MS
        showForeground(connected = true)
        AppLog.app.info { "Notification stream ready" }
    }

    @Synchronized
    private fun onSocketFinished(webSocket: WebSocket) {
        if (socket !== webSocket) return
        socket = null
        if (!destroyed) {
            AppLog.app.info { "Notification stream disconnected" }
            showForeground(connected = false)
            scheduleReconnect()
        }
    }

    @Synchronized
    private fun scheduleReconnect() {
        if (destroyed || reconnect?.isActive == true) return
        val wait = backoffMs
        backoffMs = (backoffMs * 2).coerceAtMost(MAX_BACKOFF_MS)
        reconnect = scope.launch {
            delay(wait)
            connect()
        }
    }

    private fun handlePush(webSocket: WebSocket, message: JsonObject) {
        val mid = (message["mid"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        try {
            val ref = (message["ref"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull ?: return
            val box = (message["box"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull ?: return
            val envelope = buildJsonObject {
                put("v", 2)
                put("ref", ref)
                put("box", box)
            }.toString()
            SessionPushNotifications.handle(applicationContext, mapOf(NotificationContent.ENVELOPE_KEY to envelope))
        } finally {
            if (mid != null) {
                webSocket.send(buildJsonObject {
                    put("type", "ack")
                    put("mid", mid)
                }.toString())
            }
        }
    }

    private fun showForeground(connected: Boolean) {
        val notification = buildNotification(connected)
        if (!inForeground) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                ServiceCompat.startForeground(
                    this, NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            inForeground = true
        } else {
            getSystemService(android.app.NotificationManager::class.java)?.notify(NOTIFICATION_ID, notification)
        }
    }

    @SuppressLint("MissingPermission")
    private fun buildNotification(connected: Boolean): Notification {
        val launch = packageManager.getLaunchIntentForPackage(packageName)?.let { intent ->
            PendingIntent.getActivity(
                this, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        }
        return NotificationCompat.Builder(this, SystemNotificationChannels.NOTIFICATION_STREAM)
            .setSmallIcon(R.drawable.ic_opencode_mark)
            .setContentTitle(getString(R.string.system_notification_stream_title))
            .setContentText(
                getString(
                    if (connected) R.string.system_notification_stream_connected else R.string.system_notification_stream_connecting,
                ),
            )
            .apply { if (launch != null) setContentIntent(launch) }
            .setOngoing(true)
            .setSilent(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .build()
    }

    companion object {
        private const val NOTIFICATION_ID = 4210
        private const val MAX_MESSAGE_CHARS = 32 * 1024
        private const val FIRST_BACKOFF_MS = 1_000L
        private const val MAX_BACKOFF_MS = 30_000L

        fun start(context: Context) {
            if (!SessionNotifications.isStreamTransport) return
            val app = context.applicationContext
            runCatching {
                ContextCompat.startForegroundService(app, Intent(app, NotificationStreamService::class.java))
            }.onFailure { AppLog.app.info { "Notification stream not started: ${it::class.java.simpleName}" } }
        }

        fun stop(context: Context) {
            val app = context.applicationContext
            runCatching { app.stopService(Intent(app, NotificationStreamService::class.java)) }
        }
    }
}
