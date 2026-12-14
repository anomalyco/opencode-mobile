package ai.opencode.server.live

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.OpenCodeTransport
import ai.opencode.server.ServerLinkClient
import ai.opencode.server.SessionTerminal
import ai.opencode.server.TerminalConnection
import ai.opencode.server.TerminalEvent
import ai.opencode.server.TerminalFailure
import ai.opencode.server.retry.RequestIdempotency
import kotlinx.coroutines.channels.trySendBlocking
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.flow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.util.Base64
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

@Serializable
internal data class TerminalSizePayload(val cols: Int, val rows: Int)

@Serializable
internal data class TerminalOutputPayload(val tail: Long)

@Serializable
internal data class TerminalInfoPayload(
    val id: String,
    val title: String,
    val cwd: String,
    val foregroundProcess: String? = null,
    val size: TerminalSizePayload,
    val output: TerminalOutputPayload,
) {
    fun terminal(): SessionTerminal = SessionTerminal(id = id, title = title, process = foregroundProcess, cwd = cwd)
}

@Serializable
internal data class TerminalSnapshotPayload(val info: TerminalInfoPayload, val checkpoint: String)

@Serializable
internal data class CreateTerminalBody(
    val args: List<String> = emptyList(),
    val cwd: String,
    val title: String,
    val env: Map<String, String> = emptyMap(),
)

private fun sessionTerminalsPath(sessionID: String) = "/api/experimental/session/${pathComponent(sessionID)}/terminal"

private fun terminalPath(ptyID: String) = "/api/experimental/persistent-pty/${pathComponent(ptyID)}"

internal suspend fun requestPersistentPty(server: OpenCodeServer): Boolean {
    val info = request<ServerInfoPayload>("/api/info", server = server)
    val supported = info.capabilities?.persistentPty == true
    OpenCodeReadCache.shared.storeTerminalSupport(supported, server.persistenceID)
    return supported
}

internal suspend fun requestListTerminals(server: OpenCodeServer, sessionID: String): List<SessionTerminal> {
    val payload = request<DataPayload<List<TerminalInfoPayload>>>(sessionTerminalsPath(sessionID), server = server)
    val terminals = ArrayList<SessionTerminal>()
    for (info in payload.data) {
        terminals.add(info.terminal())
    }
    return terminals
}

internal suspend fun requestCreateTerminal(server: OpenCodeServer, sessionID: String, directory: String, existing: List<SessionTerminal>): SessionTerminal {
    val titles = HashSet<String>()
    for (terminal in existing) {
        titles.add(terminal.title)
    }
    val title = defaultTerminalTitle(titles)
    val body = encodedBody(CreateTerminalBody(cwd = directory, title = title))
    val payload = request<DataPayload<TerminalInfoPayload>>(
        sessionTerminalsPath(sessionID), method = "POST", body = body,
        idempotency = RequestIdempotency.Unsafe, server = server,
    )
    return payload.data.terminal()
}

internal fun defaultTerminalTitle(used: Set<String>): String {
    var number = 1
    while ("Terminal $number" in used) {
        number += 1
    }
    return "Terminal $number"
}

internal suspend fun requestRemoveTerminal(server: OpenCodeServer, ptyID: String) {
    try {
        perform(terminalPath(ptyID), method = "DELETE", server = server)
    } catch (error: OpenCodeClientError) {
        if (error.statusCode != 404) throw error
    }
}

// Attach at the snapshot tail so replay neither repeats nor skips output.
internal fun subscribeTerminal(server: OpenCodeServer, ptyID: String): Flow<TerminalEvent> = flow {
    val snapshot = try {
        request<DataPayload<TerminalSnapshotPayload>>("${terminalPath(ptyID)}/snapshot", server = server).data
    } catch (error: OpenCodeClientError) {
        AppLog.network.info { "terminal: snapshot failed (${error.statusCode ?: "no answer"})" }
        emit(TerminalEvent.Failed(terminalFailure(error.statusCode)))
        return@flow
    }
    val checkpoint = Base64.getDecoder().decode(snapshot.checkpoint)
    emit(TerminalEvent.Checkpoint(snapshot.info.size.cols, snapshot.info.size.rows, checkpoint))

    val routed = dependency(ServerLinkClient).route(server)
    val client = dependency(OpenCodeTransport).eventStream.newBuilder()
        .pingInterval(25, TimeUnit.SECONDS)
        .build()
    emitAll(terminalSocket(routed, ptyID, snapshot.info.output.tail, client))
}

internal fun terminalSocketRequest(server: OpenCodeServer, ptyID: String, cursor: Long, attachmentID: String): Request? {
    val query = listOf(
        "cursor" to cursor.toString(),
        "role" to "observer",
        "input_protocol" to "1",
        "attachment_id" to attachmentID,
    )
    val url = server.endpoint("${terminalPath(ptyID)}/connect", query) ?: return null
    return server.authorize(Request.Builder().url(url)).build()
}

private fun terminalSocket(server: OpenCodeServer, ptyID: String, cursor: Long, client: OkHttpClient): Flow<TerminalEvent> =
    callbackFlow {
        val attachmentID = UUID.randomUUID().toString()
        val request = terminalSocketRequest(server, ptyID, cursor, attachmentID)
        if (request == null) {
            trySend(TerminalEvent.Failed(TerminalFailure.Disconnected))
            channel.close()
            awaitClose {}
            return@callbackFlow
        }
        val connection = SocketConnection()
        val finished = AtomicBoolean(false)

        fun finish(event: TerminalEvent, reason: String) {
            if (!finished.compareAndSet(false, true)) return
            AppLog.network.info { "terminal: socket ended ($reason)" }
            trySendBlocking(event)
            channel.close()
        }

        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                connection.socket = webSocket
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                val event = decodeTerminalMessage(text, attachmentID, connection) ?: return
                if (event is TerminalEvent.Ended || event is TerminalEvent.Failed) {
                    finish(event, "message")
                    webSocket.close(NORMAL_CLOSURE, null)
                    return
                }
                trySendBlocking(event)
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                trySendBlocking(TerminalEvent.Output(bytes.toByteArray()))
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(NORMAL_CLOSURE, null)
                finish(terminalClosed(code), "close code $code")
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                val status = response?.code
                if (status != null && status != 101) {
                    finish(TerminalEvent.Failed(terminalFailure(status)), "HTTP $status")
                } else {
                    finish(TerminalEvent.Failed(TerminalFailure.Disconnected), logDescription(t))
                }
            }
        }
        val socket = client.newWebSocket(request, listener)
        awaitClose {
            connection.socket = null
            socket.close(NORMAL_CLOSURE, null)
        }
    }

private const val NORMAL_CLOSURE = 1000

private class SocketConnection : TerminalConnection {
    @Volatile var socket: WebSocket? = null

    override fun send(cols: Int, rows: Int, input: String?): Boolean {
        val open = socket ?: return false
        val frame = terminalFrame(cols, rows, input) ?: return false
        return open.send(frame.toByteString())
    }
}

// input_protocol=1: type (0 control, 1 input), big-endian u16 columns and rows, UTF-8 input.
internal fun terminalFrame(cols: Int, rows: Int, input: String?): ByteArray? {
    if (cols !in 1..65535 || rows !in 1..65535) return null
    val data = input?.toByteArray(Charsets.UTF_8) ?: ByteArray(0)
    val frame = ByteArray(5 + data.size)
    frame[0] = if (input == null) 0 else 1
    frame[1] = (cols shr 8).toByte()
    frame[2] = cols.toByte()
    frame[3] = (rows shr 8).toByte()
    frame[4] = rows.toByte()
    data.copyInto(frame, destinationOffset = 5)
    return frame
}

internal fun terminalFailure(status: Int?): TerminalFailure = when (status) {
    404 -> TerminalFailure.Unavailable
    else -> TerminalFailure.Disconnected
}

// A normal close can be a server restart. Only an explicit exit or 4404 means the shell is gone.
internal fun terminalClosed(code: Int): TerminalEvent = when (code) {
    4404 -> TerminalEvent.Failed(TerminalFailure.Unavailable)
    else -> TerminalEvent.Failed(TerminalFailure.Disconnected)
}

internal fun decodeTerminalMessage(text: String, attachmentID: String, connection: TerminalConnection): TerminalEvent? {
    val message = try { Json.parseToJsonElement(text).jsonObject } catch (_: Exception) { return null }
    return try {
        when (message.terminalString("type")) {
            "attached" -> {
                if (message.terminalInt("inputProtocol") != 1) return TerminalEvent.Failed(TerminalFailure.Disconnected)
                val size = (message["info"] as? JsonObject)?.get("size") as? JsonObject ?: return null
                val cols = size.terminalInt("cols") ?: return null
                val rows = size.terminalInt("rows") ?: return null
                TerminalEvent.Attached(connection, cols, rows)
            }
            "replay_complete" -> TerminalEvent.Ready
            "resized" -> {
                val cols = message.terminalInt("cols") ?: return null
                val rows = message.terminalInt("rows") ?: return null
                val data = Base64.getDecoder().decode(message.terminalString("checkpoint") ?: "")
                TerminalEvent.Checkpoint(cols, rows, data)
            }
            "controller_changed" -> TerminalEvent.ControlChanged(controller = message.terminalString("attachmentID") == attachmentID)
            "exited" -> TerminalEvent.Ended
            else -> null
        }
    } catch (_: IllegalArgumentException) {
        null
    }
}

private fun JsonObject.terminalString(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull

private fun JsonObject.terminalInt(key: String): Int? = (this[key] as? JsonPrimitive)?.intOrNull
