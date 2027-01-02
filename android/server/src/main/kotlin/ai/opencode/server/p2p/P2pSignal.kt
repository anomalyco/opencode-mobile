package ai.opencode.server.p2p

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.util.ArrayDeque
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.TimeUnit

internal data class PairFound(
    val hostPub: ByteArray,
    val status: PairStatus,
)

internal sealed interface SignalEvent {
    data class StateChanged(val authed: Boolean) : SignalEvent
    data class Offer(val fromHex: String, val sdp: String) : SignalEvent
    data class Answer(val fromHex: String, val sdp: String) : SignalEvent
    data class IceRestart(val fromHex: String, val sdp: String) : SignalEvent
    data class Candidate(val fromHex: String, val candidate: String) : SignalEvent
    data class Reject(val fromHex: String, val reason: CloseReason, val protocol: String?) : SignalEvent
    data class RelayData(val fromKey: ByteArray, val payload: ByteArray) : SignalEvent
}

internal sealed interface OutboundSignal {
    data class Offer(val to: String, val sdp: String, val protocol: String?) : OutboundSignal
    data class Answer(val to: String, val sdp: String) : OutboundSignal
    data class IceRestart(val to: String, val sdp: String) : OutboundSignal
    data class Candidate(val to: String, val candidate: String) : OutboundSignal
}

internal class P2pSignal(
    initialUrls: List<String>,
    private val identity: P2pIdentity,
    private val onWake: () -> Unit,
) {
    private class PendingLookup(
        val lookupPubHex: String,
        val lookupPub: ByteArray,
        val reply: CompletableFuture<Result<PairFound?>>,
    )

    private sealed interface WsInbound {
        val gen: Long
        data class Opened(override val gen: Long) : WsInbound
        data class Text(override val gen: Long, val text: String) : WsInbound
        data class Binary(override val gen: Long, val bytes: ByteArray) : WsInbound
        data class Closed(override val gen: Long, val reason: String) : WsInbound
        data class Failed(override val gen: Long, val reason: String) : WsInbound
    }

    private sealed interface State {
        data class Disconnected(val retryAtNs: Long, val attempt: Int) : State
        data class Dialing(val deadlineNs: Long, val attempt: Int) : State
        data class AwaitingChallenge(val deadlineNs: Long) : State
        data class AwaitingAuthed(val deadlineNs: Long) : State
        data class Authed(val nextPingAtNs: Long) : State
        data class Fatal(val message: String) : State
        data object Closed : State
    }

    private val urls = ArrayList<String>().apply {
        for (raw in initialUrls) {
            val trimmed = raw.trim()
            if (trimmed.isNotEmpty() && trimmed !in this) add(trimmed)
        }
    }
    private var urlIndex = 0
    private var dialGen = 0L
    private var state: State = State.Disconnected(retryAtNs = System.nanoTime(), attempt = 0)
    private var ws: WebSocket? = null
    private val inbound = ConcurrentLinkedQueue<WsInbound>()
    private val readyWaiters = ArrayList<CompletableFuture<Result<Unit>>>()
    private val pendingLookups = ArrayDeque<PendingLookup>()

    val isAuthed: Boolean get() = state is State.Authed
    val hasUrls: Boolean get() = urls.isNotEmpty()
    val isFatal: Boolean get() = state is State.Fatal || state is State.Closed
    val hasPendingWrites: Boolean get() = (ws?.queueSize() ?: 0L) > 0L

    fun addRelays(relays: List<String>) {
        var added = false
        for (raw in relays) {
            val trimmed = raw.trim()
            if (trimmed.isNotEmpty() && trimmed !in urls) {
                urls += trimmed
                added = true
            }
        }
        if (added && state is State.Disconnected) {
            state = State.Disconnected(retryAtNs = System.nanoTime(), attempt = 0)
        }
    }

    fun waitReady(reply: CompletableFuture<Result<Unit>>) {
        when (val s = state) {
            is State.Authed -> reply.complete(Result.success(Unit))
            is State.Fatal -> reply.complete(Result.failure(P2pError.Signal("fatal", s.message)))
            State.Closed -> reply.complete(Result.failure(P2pError.ConnectFailed("signal client closed")))
            else -> if (urls.isEmpty()) {
                reply.complete(Result.failure(P2pError.ConnectFailed("no relay URLs configured")))
            } else {
                readyWaiters += reply
            }
        }
    }

    fun sendSignal(msg: OutboundSignal): Boolean {
        val socket = ws ?: return false
        if (!isAuthed) return false
        val json = buildJsonObject {
            when (msg) {
                is OutboundSignal.Offer -> {
                    put("type", "offer")
                    put("to", msg.to)
                    put("sdp", msg.sdp)
                    if (msg.protocol != null) put("protocol", msg.protocol)
                }
                is OutboundSignal.Answer -> {
                    put("type", "answer")
                    put("to", msg.to)
                    put("sdp", msg.sdp)
                }
                is OutboundSignal.IceRestart -> {
                    put("type", "ice_restart")
                    put("to", msg.to)
                    put("sdp", msg.sdp)
                }
                is OutboundSignal.Candidate -> {
                    put("type", "candidate")
                    put("to", msg.to)
                    put("candidate", msg.candidate)
                }
            }
        }
        return socket.send(json.toString())
    }

    fun sendRelay(dstKey: ByteArray, payload: ByteArray): Boolean {
        val socket = ws ?: return false
        if (!isAuthed || dstKey.size != 32 || payload.size > MAX_RELAY_DATA_BYTES) return false
        val frame = ByteArray(RELAY_BIN_HDR_BYTES + payload.size)
        frame[0] = RELAY_BIN_TAG
        System.arraycopy(dstKey, 0, frame, 1, 32)
        System.arraycopy(payload, 0, frame, RELAY_BIN_HDR_BYTES, payload.size)
        return socket.send(frame.toByteString())
    }

    fun sendPairLookup(lookupPub: ByteArray, reply: CompletableFuture<Result<PairFound?>>) {
        val socket = ws
        if (!isAuthed || socket == null) {
            reply.complete(Result.failure(P2pError.Signal("not_authed", "relay signaling not authenticated")))
            return
        }
        val hex = P2pCrypto.hexEncode(lookupPub)
        val msg = buildJsonObject {
            put("type", "pair_lookup")
            put("lookup_pub_hex", hex)
        }.toString()
        val pending = PendingLookup(hex, lookupPub.copyOf(), reply)
        pendingLookups.addLast(pending)
        if (!socket.send(msg)) {
            pendingLookups.remove(pending)
            reply.complete(Result.failure(P2pError.Signal("disconnected", "relay send failed")))
        }
    }

    fun nextDeadlineNs(): Long? = when (val s = state) {
        is State.Disconnected -> if (urls.isNotEmpty()) s.retryAtNs else null
        is State.Dialing -> s.deadlineNs
        is State.AwaitingChallenge -> s.deadlineNs
        is State.AwaitingAuthed -> s.deadlineNs
        is State.Authed -> s.nextPingAtNs
        is State.Fatal, State.Closed -> null
    }

    fun poll(nowNs: Long): List<SignalEvent> {
        val events = ArrayList<SignalEvent>()
        if (state is State.Closed || state is State.Fatal) {
            inbound.clear()
            return events
        }

        while (true) {
            val item = inbound.poll() ?: break
            if (item.gen != dialGen) continue
            when (item) {
                is WsInbound.Opened -> {
                    if (state is State.Dialing) {
                        state = State.AwaitingChallenge(nowNs + CONNECT_TIMEOUT_NS)
                    }
                }
                is WsInbound.Text -> handleText(item.text, nowNs, events)
                is WsInbound.Binary -> {
                    val bytes = item.bytes
                    if (bytes.size in RELAY_BIN_HDR_BYTES..(RELAY_BIN_HDR_BYTES + MAX_RELAY_DATA_BYTES) &&
                        bytes[0] == RELAY_BIN_TAG
                    ) {
                        events += SignalEvent.RelayData(
                            fromKey = bytes.copyOfRange(1, RELAY_BIN_HDR_BYTES),
                            payload = bytes.copyOfRange(RELAY_BIN_HDR_BYTES, bytes.size),
                        )
                    }
                }
                is WsInbound.Closed -> {
                    if (item.reason == "duplicate_login" || item.reason == "auth_failed") {
                        failFatal(item.reason, "relay rejected authentication", events)
                        return events
                    }
                    dropWsAndBackoff(nowNs, item.reason, events)
                }
                is WsInbound.Failed -> dropWsAndBackoff(nowNs, item.reason, events)
            }
            if (state is State.Closed || state is State.Fatal) return events
        }

        when (val s = state) {
            is State.Disconnected -> if (urls.isNotEmpty() && nowNs - s.retryAtNs >= 0L) {
                startDial(s.attempt, nowNs)
            }
            is State.Dialing -> if (nowNs - s.deadlineNs >= 0L) {
                dropWsAndBackoff(nowNs, "relay dial timed out", events)
            }
            is State.AwaitingChallenge -> if (nowNs - s.deadlineNs >= 0L) {
                dropWsAndBackoff(nowNs, "signal auth timed out", events)
            }
            is State.AwaitingAuthed -> if (nowNs - s.deadlineNs >= 0L) {
                dropWsAndBackoff(nowNs, "signal auth timed out", events)
            }
            is State.Authed -> if (nowNs - s.nextPingAtNs >= 0L) {
                ws?.send("""{"type":"ping"}""")
                state = State.Authed(nowNs + KEEPALIVE_INTERVAL_NS)
            }
            is State.Fatal, State.Closed -> Unit
        }
        return events
    }

    fun close() {
        if (state is State.Closed) return
        dialGen += 1
        state = State.Closed
        inbound.clear()
        val socket = ws
        ws = null
        socket?.close(1000, null)
        for (w in readyWaiters) {
            w.complete(Result.failure(P2pError.ConnectFailed("signal client closed")))
        }
        readyWaiters.clear()
        while (pendingLookups.isNotEmpty()) {
            pendingLookups.removeFirst().reply.complete(
                Result.failure(P2pError.Signal("closed", "signal client closed")),
            )
        }
    }

    private fun startDial(attempt: Int, nowNs: Long) {
        if (urls.isEmpty()) return
        val target = urls[urlIndex % urls.size]
        val request = try {
            Request.Builder().url(target).build()
        } catch (_: IllegalArgumentException) {
            scheduleReconnect(attempt, nowNs)
            return
        }
        dialGen += 1
        val gen = dialGen
        state = State.Dialing(deadlineNs = nowNs + CONNECT_TIMEOUT_NS, attempt = attempt)
        ws = httpClient.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                inbound.add(WsInbound.Opened(gen))
                onWake()
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                inbound.add(WsInbound.Text(gen, text))
                onWake()
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                inbound.add(WsInbound.Binary(gen, bytes.toByteArray()))
                onWake()
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                val replyCode = if (code in 1000..4999 && code !in 1004..1006 && code !in 1015..2999) code else 1000
                webSocket.close(replyCode, null)
                inbound.add(WsInbound.Closed(gen, reason))
                onWake()
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                inbound.add(WsInbound.Closed(gen, reason))
                onWake()
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                inbound.add(WsInbound.Failed(gen, t::class.java.simpleName))
                onWake()
            }
        })
    }

    private fun scheduleReconnect(attempt: Int, nowNs: Long) {
        val (nextAttempt, delayMs) = if (urls.size > 1) {
            urlIndex = (urlIndex + 1) % urls.size
            if (urlIndex == 0) (attempt + 1) to backoffDelayMs(attempt) else attempt to 0L
        } else {
            (attempt + 1) to backoffDelayMs(attempt)
        }
        state = State.Disconnected(
            retryAtNs = nowNs + TimeUnit.MILLISECONDS.toNanos(delayMs),
            attempt = nextAttempt,
        )
    }

    private fun dropWsAndBackoff(nowNs: Long, reason: String, events: MutableList<SignalEvent>) {
        val wasAuthed = isAuthed
        val attempt = when (val s = state) {
            is State.Disconnected -> s.attempt
            is State.Dialing -> s.attempt
            else -> 0
        }
        dialGen += 1
        val socket = ws
        ws = null
        socket?.cancel()
        while (pendingLookups.isNotEmpty()) {
            pendingLookups.removeFirst().reply.complete(
                Result.failure(P2pError.Signal("disconnected", reason)),
            )
        }
        if (wasAuthed) events += SignalEvent.StateChanged(false)
        scheduleReconnect(attempt, nowNs)
    }

    private fun failFatal(code: String, message: String, events: MutableList<SignalEvent>) {
        val wasAuthed = isAuthed
        dialGen += 1
        val socket = ws
        ws = null
        socket?.cancel()
        state = State.Fatal("$code: $message")
        if (wasAuthed) events += SignalEvent.StateChanged(false)
        for (w in readyWaiters) {
            w.complete(Result.failure(P2pError.Signal(code, message)))
        }
        readyWaiters.clear()
        while (pendingLookups.isNotEmpty()) {
            pendingLookups.removeFirst().reply.complete(Result.failure(P2pError.Signal(code, message)))
        }
    }

    private fun handleText(raw: String, nowNs: Long, events: MutableList<SignalEvent>) {
        val obj = try {
            jsonParser.parseToJsonElement(raw) as? JsonObject
        } catch (_: Exception) {
            null
        } ?: return
        val kind = obj.str("type") ?: return
        when (kind) {
            "challenge" -> {
                val nonceHex = obj.str("nonce_hex") ?: return
                val nonce = try {
                    P2pCrypto.hexDecodeExact(nonceHex, 32)
                } catch (_: P2pError) {
                    return
                }
                val preimage = P2pCrypto.buildAuthMessage(nonce)
                val sig = identity.sign(preimage)
                val auth = buildJsonObject {
                    put("type", "auth")
                    put("peer_key_hex", identity.idHex)
                    put("sig_hex", P2pCrypto.hexEncode(sig))
                }.toString()
                ws?.send(auth)
                state = State.AwaitingAuthed(nowNs + CONNECT_TIMEOUT_NS)
            }
            "authed" -> {
                state = State.Authed(nowNs + KEEPALIVE_INTERVAL_NS)
                for (w in readyWaiters) w.complete(Result.success(Unit))
                readyWaiters.clear()
                events += SignalEvent.StateChanged(true)
            }
            "offer" -> {
                val from = obj.str("from") ?: return
                val sdp = obj.str("sdp") ?: return
                events += SignalEvent.Offer(from.lowercase(), sdp)
            }
            "answer" -> {
                val from = obj.str("from") ?: return
                val sdp = obj.str("sdp") ?: return
                events += SignalEvent.Answer(from.lowercase(), sdp)
            }
            "ice_restart" -> {
                val from = obj.str("from") ?: return
                val sdp = obj.str("sdp") ?: return
                events += SignalEvent.IceRestart(from.lowercase(), sdp)
            }
            "candidate" -> {
                val from = obj.str("from") ?: return
                val cand = obj.str("candidate") ?: return
                events += SignalEvent.Candidate(from.lowercase(), cand)
            }
            "reject" -> {
                val from = obj.str("from") ?: return
                val reasonCode = obj.uLong("reason")?.takeIf { it <= 255uL }?.toInt() ?: return
                val protocol = obj.str("protocol")
                events += SignalEvent.Reject(from.lowercase(), CloseReason.fromCode(reasonCode), protocol)
            }
            "pair_found" -> handlePairFound(obj)
            "error" -> {
                val code = obj.str("code") ?: "unknown"
                val message = obj.str("message").orEmpty()
                if (code == "auth_failed" || code == "duplicate_login") {
                    failFatal(code, message, events)
                    return
                }
                if (code == "not_found") {
                    pendingLookups.pollFirst()?.reply?.complete(Result.success(null))
                    return
                }
                if (code == "invalid_message" || code == "rate_limited") {
                    pendingLookups.pollFirst()?.reply?.complete(Result.failure(P2pError.Signal(code, message)))
                }
            }
        }
    }

    private fun handlePairFound(obj: JsonObject) {
        val lpHex = obj.str("lookup_pub_hex") ?: return
        val pkHex = obj.str("peer_key_hex") ?: return
        val sigHex = obj.str("sig_hex") ?: return
        val seq = obj.uLong("seq") ?: return
        val status = obj.str("status")?.let(PairStatus::parse) ?: return
        val lpLower = lpHex.lowercase()
        val iter = pendingLookups.iterator()
        var pending: PendingLookup? = null
        while (iter.hasNext()) {
            val candidate = iter.next()
            if (candidate.lookupPubHex == lpLower) {
                iter.remove()
                pending = candidate
                break
            }
        }
        if (pending == null) return
        val hostPub: ByteArray
        val sig: ByteArray
        try {
            hostPub = P2pCrypto.hexDecodeExact(pkHex, 32)
            sig = P2pCrypto.hexDecodeExact(sigHex, 64)
        } catch (_: P2pError) {
            pending.reply.complete(Result.failure(P2pError.Signal("invalid_format", "malformed pair_found hex")))
            return
        }
        val preimage = P2pCrypto.buildPairPublishMessage(seq, status, hostPub)
        if (!P2pCrypto.verifyEd25519Strict(pending.lookupPub, preimage, sig)) {
            pending.reply.complete(
                Result.failure(P2pError.Signal("invalid_signature", "pair_found signature verification failed")),
            )
            return
        }
        pending.reply.complete(Result.success(PairFound(hostPub, status)))
    }

    private fun JsonObject.str(key: String): String? =
        runCatching { get(key)?.jsonPrimitive?.takeIf { it.isString }?.contentOrNull }.getOrNull()

    private fun JsonObject.uLong(key: String): ULong? =
        runCatching { get(key)?.jsonPrimitive?.takeIf { !it.isString }?.content?.toULongOrNull() }.getOrNull()

    private companion object {
        const val RELAY_BIN_TAG: Byte = 0x01
        const val RELAY_BIN_HDR_BYTES = 33
        const val MAX_RELAY_DATA_BYTES = 65_536
        val CONNECT_TIMEOUT_NS = TimeUnit.SECONDS.toNanos(10)
        val KEEPALIVE_INTERVAL_NS = TimeUnit.SECONDS.toNanos(30)
        const val MIN_BACKOFF_MS = 250L
        const val MAX_BACKOFF_MS = 30_000L

        val jsonParser = Json { ignoreUnknownKeys = true }

        // Plain OkHttpClient without P2pSocketFactory so relay signaling never recurses.
        val httpClient: OkHttpClient by lazy {
            OkHttpClient.Builder()
                .connectTimeout(10, TimeUnit.SECONDS)
                .readTimeout(0, TimeUnit.MILLISECONDS)
                .writeTimeout(10, TimeUnit.SECONDS)
                .build()
        }

        fun backoffDelayMs(attempt: Int): Long {
            val shift = attempt.coerceIn(0, 10)
            val cap = (MIN_BACKOFF_MS * (1L shl shift)).coerceAtMost(MAX_BACKOFF_MS)
            val jitter = P2pCrypto.randomBytes(1)[0].toInt() and 0xff
            val ms = cap / 2 + (cap / 2) * jitter / 255
            return ms.coerceAtLeast(MIN_BACKOFF_MS / 2)
        }
    }
}
