package ai.opencode.server.p2p

import android.os.SystemClock
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.io.IOException
import java.net.NetworkInterface
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.StandardProtocolFamily
import java.net.URI
import java.nio.ByteBuffer
import java.nio.channels.DatagramChannel
import java.nio.channels.SelectionKey
import java.nio.channels.Selector
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

private const val DRIVER_STACK_BYTES = 1024L * 1024L
private const val DEFAULT_RX_HIGH_WATER_BYTES = 4L * 1024L * 1024L
private const val MAX_ENGINE_CONNS = 64
private const val MAX_POLL_BUF_BYTES = 16 * 1024 * 1024
private val USE_ELAPSED_REALTIME: Boolean = try {
    SystemClock.elapsedRealtimeNanos() > 0L
} catch (_: Throwable) {
    false
}

private fun rawMonoNs(): Long =
    if (USE_ELAPSED_REALTIME) SystemClock.elapsedRealtimeNanos() else System.nanoTime()

private val MONO_START_NS = rawMonoNs()

private val DNS_EXECUTOR = Executors.newCachedThreadPool { r ->
    Thread(r, "opencode-p2p-stun-dns").apply { isDaemon = true }
}

private val WS_HTTP_CLIENT: OkHttpClient by lazy {
    OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .writeTimeout(10, TimeUnit.SECONDS)
        .pingInterval(0, TimeUnit.SECONDS)
        .build()
}

private fun nowMonoNs(): ULong {
    val elapsed = (rawMonoNs() - MONO_START_NS).coerceAtLeast(0L).toULong()
    return 1_000_000_000uL + elapsed
}

private fun nowUnixSecs(): Long = System.currentTimeMillis() / 1000L

internal fun safeWsCloseCode(code: Int): Int =
    if (code in 1000..4999 && code !in 1004..1006 && code !in 1015..2999) code else 1000

internal fun isValidWebSocketUrl(raw: String): Boolean {
    val trimmed = raw.trim()
    val uri = runCatching { URI(trimmed) }.getOrNull() ?: return false
    val scheme = uri.scheme?.lowercase() ?: return false
    if (scheme != "ws" && scheme != "wss") return false
    return !uri.host.isNullOrEmpty()
}

internal sealed interface DriverCmd {
    data class AddRelays(val relays: List<String>) : DriverCmd
    data class RefreshNetwork(val reconnectRelay: Boolean) : DriverCmd
    data class StunResolved(val target: InetSocketAddress) : DriverCmd
    data class WsOpen(val relayIdx: Int) : DriverCmd
    class WsText(val relayIdx: Int, val bytes: ByteArray) : DriverCmd
    class WsBin(val relayIdx: Int, val bytes: ByteArray) : DriverCmd
    class WsClosed(val relayIdx: Int, val code: Int, val reason: ByteArray) : DriverCmd
    class PairStart(
        val code: String,
        val role: String,
        val name: String,
        val platform: String,
        val timeoutMs: Long,
        val reply: CompletableFuture<Result<Pair<ByteArray, ByteArray>>>,
    ) : DriverCmd
    data class PairCancel(val reply: CompletableFuture<Result<Pair<ByteArray, ByteArray>>>) : DriverCmd
    class Dial(
        val peerId: ByteArray,
        val protocol: String,
        val timeoutMs: Long,
        val reply: CompletableFuture<Result<P2pConn>>,
    ) : DriverCmd
    data class CancelDial(val reply: CompletableFuture<Result<P2pConn>>) : DriverCmd
    data class OpenStream(val connId: Long, val reply: CompletableFuture<Result<P2pStream>>) : DriverCmd
    data class FlushTx(val connId: Long) : DriverCmd
    data class RxConsumed(val connId: Long, val streamId: Int, val bytes: Long) : DriverCmd
    data class CloseStream(val connId: Long, val streamId: Int, val evict: Boolean) : DriverCmd
    data class ResetStream(val connId: Long, val streamId: Int, val code: Int, val evict: Boolean) : DriverCmd
    data class EvictStream(val connId: Long, val streamId: Int) : DriverCmd
    data class CloseConn(
        val connId: Long,
        val abortReason: CloseReason?,
        val done: CompletableFuture<Unit>?,
    ) : DriverCmd
    data class Shutdown(val done: CompletableFuture<Unit>?) : DriverCmd
}

internal class P2pConn(
    val connId: Long,
    /** Hashed v2 `peer_id` (32 bytes) of the remote server. */
    val serverPub: ByteArray,
    private val closed: AtomicBoolean,
    private val closeInfo: AtomicReference<Pair<CloseReason, Boolean>?>,
    private val sendCmd: (DriverCmd) -> Boolean,
) {
    val isClosed: Boolean get() = closed.get()

    fun openStream(): P2pStream {
        if (isClosed) {
            val (reason, retryable) = closeInfo.get() ?: (CloseReason.LocalClose to false)
            throw P2pError.Closed(reason, retryable)
        }
        val reply = CompletableFuture<Result<P2pStream>>()
        if (!sendCmd(DriverCmd.OpenStream(connId, reply))) {
            throw P2pError.Closed(CloseReason.Shutdown, true)
        }
        return awaitReply(reply, 5.seconds, "open_stream")
    }

    fun abort(reason: CloseReason) {
        if (closed.compareAndSet(false, true)) {
            sendCmd(DriverCmd.CloseConn(connId, reason, done = null))
        }
    }
}

/**
 * Thin Kotlin I/O driver over `libblood_p2p`'s sans-I/O `bp_ep_*` endpoint:
 * owns one dedicated 1 MB daemon thread, UDPv4/v6 `DatagramChannel`s, OkHttp `WebSocket`s,
 * non-blocking STUN DNS, local interface discovery, and a monotonic `Selector` timer.
 */
internal class P2pEndpoint private constructor(
    private val cmdQueue: ConcurrentLinkedQueue<DriverCmd>,
    private val selector: Selector,
    private val stopped: AtomicBoolean,
    private val unusable: AtomicBoolean,
) {
    val isUsable: Boolean get() = !stopped.get() && !unusable.get()

    private fun post(cmd: DriverCmd): Boolean {
        if (stopped.get()) return false
        cmdQueue.add(cmd)
        runCatching { selector.wakeup() }
        return true
    }

    fun addRelays(relays: List<String>) {
        if (relays.isEmpty() || !isUsable) return
        post(DriverCmd.AddRelays(relays))
    }

    fun refreshNetwork(reconnectRelay: Boolean = false) {
        if (!isUsable) return
        post(DriverCmd.RefreshNetwork(reconnectRelay))
    }

    fun pairWithToken(
        code: String,
        role: String,
        name: String,
        platform: String,
        timeout: Duration = P2pPairing.DEFAULT_TIMEOUT,
    ): Pair<ByteArray, ByteArray> {
        val timeoutMs = timeout.inWholeMilliseconds.coerceAtLeast(1L)
        val reply = CompletableFuture<Result<Pair<ByteArray, ByteArray>>>()
        if (!post(DriverCmd.PairStart(code, role, name, platform, timeoutMs, reply))) {
            throw P2pError.ConnectFailed("p2p driver stopped")
        }
        return try {
            awaitReplyNs(reply, TimeUnit.MILLISECONDS.toNanos(timeoutMs + 1_000L), "pairing")
        } catch (e: P2pError) {
            post(DriverCmd.PairCancel(reply))
            throw e
        }
    }

    fun connect(peerId: ByteArray, protocol: String, timeout: Duration): P2pConn {
        if (peerId.size != 32) throw P2pError.InvalidArgument("peerId must be 32 bytes")
        val timeoutMs = timeout.inWholeMilliseconds.coerceAtLeast(1L)
        val reply = CompletableFuture<Result<P2pConn>>()
        if (!post(DriverCmd.Dial(peerId.copyOf(), protocol, timeoutMs, reply))) {
            throw P2pError.ConnectFailed("p2p driver stopped")
        }
        return try {
            awaitReplyNs(reply, TimeUnit.MILLISECONDS.toNanos(timeoutMs + 500L), "p2p connect")
        } catch (e: P2pError) {
            post(DriverCmd.CancelDial(reply))
            throw e
        }
    }

    fun shutdownWait(timeout: Duration) {
        val done = CompletableFuture<Unit>()
        if (post(DriverCmd.Shutdown(done))) {
            runCatching { done.get(timeout.inWholeMilliseconds.coerceAtLeast(1L), TimeUnit.MILLISECONDS) }
        }
    }

    companion object {
        fun bind(clientSeed: ByteArray, relays: List<String>, stunAddr: String? = null): P2pEndpoint {
            BloodP2pNative.ensureLoaded()
            if (clientSeed.size != 32) throw P2pError.InvalidArgument("invalid Ed25519 seed length")
            val selector = try {
                Selector.open()
            } catch (e: IOException) {
                throw P2pError.Io(e)
            }
            val seedCopy = clientSeed.copyOf()
            val cmdQueue = ConcurrentLinkedQueue<DriverCmd>()
            val stopped = AtomicBoolean(false)
            val unusable = AtomicBoolean(false)
            val boot = CompletableFuture<Result<Unit>>()
            val usesDefaultRelay = relays.any { it.trim() == DEFAULT_RELAY_URL }
            val resolvedStun = stunAddr ?: if (usesDefaultRelay) DEFAULT_STUN_ADDR else null
            val endpoint = P2pEndpoint(cmdQueue, selector, stopped, unusable)

            val thread = Thread(
                null,
                {
                    try {
                        runDriver(seedCopy, relays, resolvedStun, selector, cmdQueue, boot, unusable, endpoint::post)
                    } catch (t: Throwable) {
                        boot.complete(Result.failure(P2pError.ConnectFailed("p2p driver crashed: ${t::class.java.simpleName}")))
                    } finally {
                        stopped.set(true)
                        P2pCrypto.wipeBytes(seedCopy)
                        runCatching { selector.close() }
                    }
                },
                "opencode-p2p-driver",
                DRIVER_STACK_BYTES,
            ).apply { isDaemon = true }
            thread.start()

            try {
                awaitReply(boot, 10.seconds, "p2p driver startup")
            } catch (e: P2pError) {
                endpoint.post(DriverCmd.Shutdown(null))
                throw e
            }
            return endpoint
        }
    }
}

private fun <T> awaitReply(future: CompletableFuture<Result<T>>, timeout: Duration, op: String): T =
    awaitReplyNs(future, timeout.inWholeNanoseconds.coerceAtLeast(1L), op)

private fun <T> awaitReplyNs(future: CompletableFuture<Result<T>>, timeoutNs: Long, op: String): T {
    val result = try {
        future.get(timeoutNs.coerceAtLeast(1L), TimeUnit.NANOSECONDS)
    } catch (_: TimeoutException) {
        throw P2pError.Timeout(op)
    } catch (_: InterruptedException) {
        Thread.currentThread().interrupt()
        throw P2pError.ConnectFailed("$op interrupted")
    }
    return result.getOrElse { throw (it as? P2pError ?: P2pError.ConnectFailed(it.message ?: "$op failed")) }
}

private class ActiveConn(val connId: Long, val peerId: ByteArray) {
    val closed = AtomicBoolean(false)
    val closeInfo = AtomicReference<Pair<CloseReason, Boolean>?>(null)
    var connected = false
    val connectReplies = ArrayList<CompletableFuture<Result<P2pConn>>>()
    val streams = HashMap<Int, StreamShared>()
}

private class PendingPair(
    val reply: CompletableFuture<Result<Pair<ByteArray, ByteArray>>>,
    var sawRelayAuthed: Boolean,
)

private fun runDriver(
    seed: ByteArray,
    relays: List<String>,
    stunAddr: String?,
    selector: Selector,
    cmdQueue: ConcurrentLinkedQueue<DriverCmd>,
    boot: CompletableFuture<Result<Unit>>,
    unusable: AtomicBoolean,
    post: (DriverCmd) -> Boolean,
) {
    var udp4Error: IOException? = null
    val udp4 = try {
        DatagramChannel.open(StandardProtocolFamily.INET).apply {
            configureBlocking(false)
            bind(InetSocketAddress(0))
            register(selector, SelectionKey.OP_READ)
        }
    } catch (e: IOException) {
        udp4Error = e
        null
    }
    val udp6 = runCatching {
        DatagramChannel.open(StandardProtocolFamily.INET6).apply {
            configureBlocking(false)
            bind(InetSocketAddress(0))
            register(selector, SelectionKey.OP_READ)
        }
    }.getOrNull()
    if (udp4 == null && udp6 == null && relays.isEmpty()) {
        boot.complete(Result.failure(P2pError.Io(udp4Error ?: IOException("failed to bind UDP socket"))))
        return
    }

    val randSeed = P2pCrypto.randomBytes(32)
    val cfgTlv = P2pCodec.encodeEndpointConfig(EndpointConfig(maxConns = MAX_ENGINE_CONNS))
    val ep = try {
        BloodP2pNative.epNew(seed, randSeed, cfgTlv, nowUnixSecs(), nowMonoNs().toLong())
    } finally {
        P2pCrypto.wipeBytes(randSeed)
    }
    if (ep == 0L) {
        runCatching { udp4?.close() }
        runCatching { udp6?.close() }
        boot.complete(Result.failure(P2pError.ConnectFailed("bp_ep_new failed")))
        return
    }

    val driver = EndpointDriver(ep, udp4, udp6, stunAddr, selector, cmdQueue, unusable, post)
    driver.configureInitial(relays)
    boot.complete(Result.success(Unit))
    driver.run()
}

private class EndpointDriver(
    private val ep: Long,
    private val udp4: DatagramChannel?,
    private val udp6: DatagramChannel?,
    private val stunHostPort: String?,
    private val selector: Selector,
    private val cmdQueue: ConcurrentLinkedQueue<DriverCmd>,
    private val unusable: AtomicBoolean,
    private val post: (DriverCmd) -> Boolean,
) {
    private val udp4Port = (udp4?.localAddress as? InetSocketAddress)?.port ?: 0
    private val udp6Port = (udp6?.localAddress as? InetSocketAddress)?.port ?: 0
    private val sockets = HashMap<Int, WebSocket>()
    private val relays = ArrayList<String>()
    private var stunResolved: InetSocketAddress? = null
    private var relayState = RelayState.Offline
    private val conns = HashMap<Long, ActiveConn>()
    private val pairOps = HashMap<Long, PendingPair>()
    private var nextDeadlineNs: ULong = BloodP2pNative.BP_NO_DEADLINE
    private var pollBuf = ByteArray(256 * 1024)
    private val udpBuf = ByteBuffer.allocate(65_536)
    private val outIdBuf = ByteArray(8)
    private var shouldStop = false
    private val shutdownDone = ArrayList<CompletableFuture<Unit>>()

    fun configureInitial(initial: List<String>) {
        pushLocalAddrs(nowMonoNs().toLong())
        kickStunDns()
        mergeRelays(initial)
        drainPoll()
    }

    fun run() {
        try {
            while (!shouldStop) {
                while (true) {
                    val cmd = cmdQueue.poll() ?: break
                    handleCmd(cmd)
                    if (shouldStop) break
                }
                if (shouldStop) break

                if (udp4 != null) readUdp(udp4)
                if (udp6 != null) readUdp(udp6)

                val nowNs = nowMonoNs()
                if (nextDeadlineNs != BloodP2pNative.BP_NO_DEADLINE && nowNs >= nextDeadlineNs) {
                    BloodP2pNative.epTick(ep, nowNs.toLong())
                }

                var rounds = 0
                while (rounds < 8) {
                    val flushed = flushAllTx()
                    val polled = drainPoll()
                    if (!flushed && !polled) break
                    rounds += 1
                }
                if (shouldStop) break

                waitForIo()
            }
        } finally {
            teardown()
        }
    }

    private fun teardown() {
        for (ws in sockets.values) runCatching { ws.close(1000, null) }
        sockets.clear()

        for (op in pairOps.values) {
            op.reply.complete(Result.failure(P2pError.ConnectFailed("p2p endpoint closed")))
        }
        pairOps.clear()

        for (conn in conns.values) {
            conn.closed.set(true)
            conn.closeInfo.compareAndSet(null, CloseReason.Shutdown to true)
            for (r in conn.connectReplies) {
                r.complete(Result.failure(P2pError.Closed(CloseReason.Shutdown, true)))
            }
            for (s in conn.streams.values) s.markConnClosed(CloseReason.Shutdown, true)
        }
        conns.clear()

        BloodP2pNative.epFree(ep)
        runCatching { udp4?.close() }
        runCatching { udp6?.close() }
        for (d in shutdownDone) d.complete(Unit)
        shutdownDone.clear()
    }

    private fun pushLocalAddrs(nowNs: Long) {
        val addrs = ArrayList<InetSocketAddress>()
        if (udp4 != null && udp4Port > 0) {
            for (ip in discoverLocalV4()) addrs += InetSocketAddress(ip, udp4Port)
        }
        if (udp6 != null && udp6Port > 0) {
            for (ip in discoverLocalV6()) addrs += InetSocketAddress(ip, udp6Port)
        }
        val packed = P2pCodec.encodeSockAddrs(addrs)
        val stunBytes = stunResolved?.let(P2pCodec::encodeSockAddr) ?: ByteArray(0)
        BloodP2pNative.epSetLocalAddrs(ep, packed, stunBytes, nowNs)
    }

    private fun kickStunDns() {
        val addr = stunHostPort?.takeIf { it.isNotBlank() } ?: return
        DNS_EXECUTOR.execute {
            resolveStunV4(addr)?.let { post(DriverCmd.StunResolved(it)) }
        }
    }

    private fun mergeRelays(incoming: List<String>) {
        val prev = ArrayList(relays)
        for (raw in incoming) {
            val trimmed = raw.trim()
            if (!isValidWebSocketUrl(trimmed)) continue
            if (trimmed !in relays && relays.size < P2pCodec.MAX_RELAY_URLS) relays += trimmed
        }
        if (relays == prev) return
        val packed = runCatching { P2pCodec.encodeRelayUrls(relays) }.getOrNull()
        if (packed == null || BloodP2pNative.epSetRelays(ep, packed, nowMonoNs().toLong()) != BloodP2pNative.BP_OK) {
            relays.clear()
            relays.addAll(prev)
        }
    }

    private fun handleCmd(cmd: DriverCmd) {
        val nowNs = nowMonoNs().toLong()
        when (cmd) {
            is DriverCmd.AddRelays -> mergeRelays(cmd.relays)
            is DriverCmd.RefreshNetwork -> {
                pushLocalAddrs(nowNs)
                kickStunDns()
                BloodP2pNative.epRefreshNetwork(ep, cmd.reconnectRelay, nowNs)
            }
            is DriverCmd.StunResolved -> {
                stunResolved = cmd.target
                pushLocalAddrs(nowNs)
            }
            is DriverCmd.WsOpen -> BloodP2pNative.epOnWsOpen(ep, cmd.relayIdx, nowNs)
            is DriverCmd.WsText -> BloodP2pNative.epOnWsText(ep, cmd.relayIdx, cmd.bytes, nowNs)
            is DriverCmd.WsBin -> BloodP2pNative.epOnWsBin(ep, cmd.relayIdx, cmd.bytes, nowNs)
            is DriverCmd.WsClosed -> {
                sockets.remove(cmd.relayIdx)
                BloodP2pNative.epOnWsClosed(ep, cmd.relayIdx, cmd.code, cmd.reason, nowNs)
            }
            is DriverCmd.PairStart -> {
                val rc = BloodP2pNative.epPairStart(
                    ep = ep,
                    token = cmd.code.toByteArray(Charsets.UTF_8),
                    role = cmd.role.toByteArray(Charsets.UTF_8),
                    name = cmd.name.toByteArray(Charsets.UTF_8),
                    platform = cmd.platform.toByteArray(Charsets.UTF_8),
                    timeoutMs = cmd.timeoutMs,
                    nowSecs = nowUnixSecs(),
                    nowNs = nowNs,
                    outOpId = outIdBuf,
                )
                when (rc) {
                    BloodP2pNative.BP_OK -> {
                        val opId = P2pCodec.readU64Le(outIdBuf, 0)
                        pairOps[opId] = PendingPair(cmd.reply, sawRelayAuthed = relayState == RelayState.Authed)
                    }
                    BloodP2pNative.BP_ERR_INVALID_FORMAT ->
                        cmd.reply.complete(Result.failure(P2pError.InvalidCode("not a canonical 22-character pairing token")))
                    BloodP2pNative.BP_ERR_BAD_STATE ->
                        cmd.reply.complete(Result.failure(P2pError.RelayUnavailable("relay unavailable")))
                    else ->
                        cmd.reply.complete(Result.failure(P2pError.PairFailed("bp_ep_pair_start failed ($rc)")))
                }
            }
            is DriverCmd.PairCancel -> {
                val opId = pairOps.entries.firstOrNull { it.value.reply === cmd.reply }?.key ?: return
                pairOps.remove(opId)
                BloodP2pNative.epPairCancel(ep, opId, nowNs)
            }
            is DriverCmd.Dial -> {
                val cfg = P2pCodec.encodeConnConfig(
                    ConnConfig(maxStreamRxBytes = DEFAULT_RX_HIGH_WATER_BYTES, manualRxCredit = true),
                )
                val rc = BloodP2pNative.epConnect(
                    ep = ep,
                    peerId = cmd.peerId,
                    protocol = cmd.protocol.toByteArray(Charsets.UTF_8),
                    expectedPeerId = ByteArray(0),
                    cfgTlv = cfg,
                    timeoutMs = cmd.timeoutMs,
                    nowSecs = nowUnixSecs(),
                    nowNs = nowNs,
                    outConnId = outIdBuf,
                )
                when (rc) {
                    BloodP2pNative.BP_EP_ALREADY_CONNECTED -> {
                        val connId = P2pCodec.readU64Le(outIdBuf, 0)
                        val entry = conns.getOrPut(connId) { ActiveConn(connId, cmd.peerId) }
                        entry.connected = true
                        cmd.reply.complete(Result.success(P2pConn(connId, cmd.peerId, entry.closed, entry.closeInfo, post)))
                    }
                    BloodP2pNative.BP_OK -> {
                        val connId = P2pCodec.readU64Le(outIdBuf, 0)
                        val entry = conns.getOrPut(connId) { ActiveConn(connId, cmd.peerId) }
                        entry.connectReplies += cmd.reply
                    }
                    BloodP2pNative.BP_ERR_BAD_STATE ->
                        cmd.reply.complete(Result.failure(P2pError.RelayUnavailable("relay unavailable")))
                    else ->
                        cmd.reply.complete(Result.failure(P2pError.ConnectFailed("bp_ep_connect failed ($rc)")))
                }
            }
            is DriverCmd.CancelDial -> {
                val match = conns.entries.firstOrNull { e -> e.value.connectReplies.any { it === cmd.reply } } ?: return
                val entry = match.value
                entry.connectReplies.removeAll { it === cmd.reply }
                if (!entry.connected && entry.connectReplies.isEmpty()) {
                    entry.closed.set(true)
                    conns.remove(match.key)
                    BloodP2pNative.epDisconnect(ep, match.key, CloseReason.LocalClose.code, true, nowNs)
                }
            }
            is DriverCmd.OpenStream -> {
                val entry = conns[cmd.connId]
                if (entry == null || !entry.connected || entry.closed.get()) {
                    cmd.reply.complete(Result.failure(P2pError.Closed(CloseReason.LocalClose, true)))
                    return
                }
                val rc = BloodP2pNative.epStreamOpen(ep, cmd.connId)
                if (rc in 0..65535) {
                    val shared = StreamShared()
                    entry.streams[rc] = shared
                    cmd.reply.complete(Result.success(P2pStream(cmd.connId, rc, shared) { post(it) }))
                } else if (rc == BloodP2pNative.BP_ERR_CLOSED || rc == BloodP2pNative.BP_ERR_NOT_FOUND) {
                    cmd.reply.complete(Result.failure(P2pError.Closed(CloseReason.RemoteClose, true)))
                } else {
                    cmd.reply.complete(Result.failure(P2pError.ConnectFailed("bp_ep_stream_open failed ($rc)")))
                }
            }
            is DriverCmd.FlushTx -> flushConnTx(cmd.connId, nowNs)
            is DriverCmd.RxConsumed -> BloodP2pNative.epStreamCredit(ep, cmd.connId, cmd.streamId, cmd.bytes, nowNs)
            is DriverCmd.CloseStream -> {
                BloodP2pNative.epStreamClose(ep, cmd.connId, cmd.streamId, nowNs)
                if (cmd.evict) conns[cmd.connId]?.streams?.remove(cmd.streamId)
            }
            is DriverCmd.ResetStream -> {
                BloodP2pNative.epStreamReset(ep, cmd.connId, cmd.streamId, cmd.code, nowNs)
                if (cmd.evict) conns[cmd.connId]?.streams?.remove(cmd.streamId)
            }
            is DriverCmd.EvictStream -> conns[cmd.connId]?.streams?.remove(cmd.streamId)
            is DriverCmd.CloseConn -> {
                val reason = cmd.abortReason ?: CloseReason.LocalClose
                BloodP2pNative.epDisconnect(ep, cmd.connId, reason.code, cmd.abortReason != null, nowNs)
                conns.remove(cmd.connId)?.let { entry ->
                    entry.closed.set(true)
                    entry.closeInfo.compareAndSet(null, reason to reason.isRetryable)
                    for (r in entry.connectReplies) {
                        r.complete(Result.failure(P2pError.Closed(reason, reason.isRetryable)))
                    }
                    for (s in entry.streams.values) s.markConnClosed(reason, reason.isRetryable)
                }
                cmd.done?.complete(Unit)
            }
            is DriverCmd.Shutdown -> {
                cmd.done?.let(shutdownDone::add)
                shouldStop = true
            }
        }
    }

    private fun flushAllTx(): Boolean {
        val nowNs = nowMonoNs().toLong()
        var sentAny = false
        for (connId in conns.keys.toList()) {
            if (flushConnTx(connId, nowNs)) sentAny = true
        }
        return sentAny
    }

    private fun flushConnTx(connId: Long, nowNs: Long): Boolean {
        val conn = conns[connId] ?: return false
        val entries = conn.streams.entries.filter { it.value.hasTxWork() }
        if (entries.isEmpty()) return false
        var sentAny = false
        for ((sid, shared) in entries) {
            while (true) {
                val frame = shared.peekTxFront() ?: break
                val rc = BloodP2pNative.epStreamSend(ep, connId, sid, frame, nowNs)
                if (rc == BloodP2pNative.BP_OK) {
                    sentAny = true
                    if (shared.popTxFront()) BloodP2pNative.epStreamClose(ep, connId, sid, nowNs)
                    continue
                }
                if (rc == BloodP2pNative.BP_ERR_FULL || rc == BloodP2pNative.BP_ERR_WOULD_BLOCK) break
                if (rc == BloodP2pNative.BP_ERR_CLOSED || rc == BloodP2pNative.BP_ERR_NOT_FOUND) {
                    shared.markConnClosed(CloseReason.RemoteClose, true)
                } else {
                    shared.markReset(sid, 0)
                    BloodP2pNative.epStreamReset(ep, connId, sid, 0, nowNs)
                    sentAny = true
                }
                break
            }
            if (shared.takePendingFinIfEmpty()) {
                sentAny = true
                BloodP2pNative.epStreamClose(ep, connId, sid, nowNs)
            }
            if (shared.isEvictable()) conn.streams.remove(sid)
        }
        return sentAny
    }

    private fun drainPoll(): Boolean {
        var any = false
        while (true) {
            val n = BloodP2pNative.epPoll(ep, pollBuf)
            if (n == 0) break
            if (n == BloodP2pNative.BP_ERR_BUF_TOO_SMALL) {
                if (pollBuf.size >= MAX_POLL_BUF_BYTES) break
                pollBuf = ByteArray((pollBuf.size * 2).coerceAtMost(MAX_POLL_BUF_BYTES))
                continue
            }
            if (n < 0) break
            any = true
            runCatching { P2pCodec.decodeEpPoll(pollBuf, n, ::dispatch) }
        }
        nextDeadlineNs = BloodP2pNative.epNextDeadlineNs(ep).toULong()
        return any
    }

    private fun dispatch(action: EpAction) {
        when (action) {
            is EpAction.WsConnect -> openWebSocket(action.relayIdx, action.url)
            is EpAction.WsSendText -> sockets[action.relayIdx]?.send(action.json)
            is EpAction.WsSendBin -> sockets[action.relayIdx]?.send(action.bytes.toByteString())
            is EpAction.WsClose -> {
                val ws = sockets.remove(action.relayIdx) ?: return
                runCatching { ws.close(safeWsCloseCode(action.code), null) }
            }
            is EpAction.UdpSend -> {
                val ch = if (action.to.address is Inet6Address) udp6 else udp4
                if (ch != null && action.bytes.isNotEmpty()) {
                    runCatching { ch.send(ByteBuffer.wrap(action.bytes), action.to) }
                }
            }
            is EpAction.NextWake -> nextDeadlineNs = action.deadlineNs
            is EpAction.Connected -> {
                val entry = conns[action.connId] ?: return
                entry.connected = true
                val replies = ArrayList(entry.connectReplies)
                entry.connectReplies.clear()
                for (r in replies) {
                    r.complete(Result.success(P2pConn(action.connId, action.peerId, entry.closed, entry.closeInfo, post)))
                }
            }
            is EpAction.Disconnected -> {
                val entry = conns.remove(action.connId) ?: return
                entry.closed.set(true)
                entry.closeInfo.compareAndSet(null, action.reason to action.retryable)
                val err: P2pError = if (action.timedOut) {
                    P2pError.Timeout("p2p connect")
                } else {
                    P2pError.Closed(action.reason, action.retryable)
                }
                for (r in entry.connectReplies) r.complete(Result.failure(err))
                for (s in entry.streams.values) s.markConnClosed(action.reason, action.retryable)
            }
            is EpAction.StreamData -> conns[action.connId]?.streams?.get(action.streamId)?.pushRx(action.bytes)
            is EpAction.StreamEof -> {
                val s = conns[action.connId]?.streams?.get(action.streamId) ?: return
                s.markRemoteEof()
                if (s.isEvictable()) conns[action.connId]?.streams?.remove(action.streamId)
            }
            is EpAction.StreamReset -> {
                val s = conns[action.connId]?.streams?.get(action.streamId) ?: return
                s.markReset(action.streamId, action.code)
                if (s.isEvictable()) conns[action.connId]?.streams?.remove(action.streamId)
            }
            is EpAction.PairDone ->
                pairOps.remove(action.opId)?.reply?.complete(Result.success(action.hostPeerId to action.enrollRespBody))
            is EpAction.PairFailed -> {
                val op = pairOps.remove(action.opId) ?: return
                op.reply.complete(Result.failure(P2pPairing.mapFailure(action.errCode, action.closeReason, op.sawRelayAuthed)))
            }
            is EpAction.RelayStatus -> {
                relayState = action.state
                if (action.state == RelayState.Authed) {
                    for (op in pairOps.values) op.sawRelayAuthed = true
                } else if (action.state == RelayState.Fatal) {
                    unusable.set(true)
                }
            }
            is EpAction.PathChanged, is EpAction.StreamOpened, is EpAction.PairFound, is EpAction.SrflxChanged -> Unit
        }
    }

    private fun openWebSocket(relayIdx: Int, url: String) {
        val request = if (isValidWebSocketUrl(url)) {
            runCatching { Request.Builder().url(url).build() }.getOrNull()
        } else {
            null
        }
        if (request == null) {
            BloodP2pNative.epOnWsClosed(
                ep, relayIdx, 1002, "invalid websocket url".toByteArray(Charsets.UTF_8), nowMonoNs().toLong(),
            )
            return
        }
        val ws = WS_HTTP_CLIENT.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                post(DriverCmd.WsOpen(relayIdx))
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                post(DriverCmd.WsText(relayIdx, text.toByteArray(Charsets.UTF_8)))
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                post(DriverCmd.WsBin(relayIdx, bytes.toByteArray()))
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                runCatching { webSocket.close(safeWsCloseCode(code), null) }
                post(DriverCmd.WsClosed(relayIdx, code and 0xffff, reason.toByteArray(Charsets.UTF_8)))
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                post(DriverCmd.WsClosed(relayIdx, code and 0xffff, reason.toByteArray(Charsets.UTF_8)))
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                post(DriverCmd.WsClosed(relayIdx, 1006, t::class.java.simpleName.toByteArray(Charsets.UTF_8)))
            }
        })
        sockets[relayIdx] = ws
    }

    private fun readUdp(ch: DatagramChannel) {
        while (true) {
            udpBuf.clear()
            val src = try {
                ch.receive(udpBuf) as? InetSocketAddress
            } catch (_: IOException) {
                null
            } ?: break
            val len = udpBuf.position()
            if (len <= 0) continue
            val from = P2pCodec.encodeSockAddr(src)
            if (from.isEmpty()) continue
            BloodP2pNative.epOnUdp(ep, from, udpBuf.array(), len, nowMonoNs().toLong())
        }
    }

    private fun waitForIo() {
        var timeoutMs: Long? = null
        if (nextDeadlineNs != BloodP2pNative.BP_NO_DEADLINE) {
            val nowNs = nowMonoNs()
            timeoutMs = if (nextDeadlineNs <= nowNs) {
                0L
            } else {
                ((nextDeadlineNs - nowNs + 999_999uL) / 1_000_000uL).coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
            }
        }
        val hasPendingTx = conns.values.any { c -> c.streams.values.any { it.hasTxWork() } }
        if (hasPendingTx) {
            timeoutMs = if (timeoutMs == null) 50L else minOf(timeoutMs, 50L)
        }
        try {
            when {
                timeoutMs == null -> selector.select()
                timeoutMs <= 0L -> selector.selectNow()
                else -> selector.select(timeoutMs)
            }
            selector.selectedKeys().clear()
        } catch (_: IOException) {
        }
    }
}

private val LOCALHOST_V4: Inet4Address = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)) as Inet4Address
private val LOCALHOST_V6: Inet6Address = InetAddress.getByAddress(ByteArray(16).also { it[15] = 1 }) as Inet6Address

private fun resolveStunV4(addr: String): InetSocketAddress? {
    val trimmed = addr.trim()
    val colon = trimmed.lastIndexOf(':')
    if (colon <= 0 || colon == trimmed.lastIndex) return null
    val host = trimmed.substring(0, colon)
    val port = trimmed.substring(colon + 1).toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
    return try {
        val v4 = InetAddress.getAllByName(host).firstOrNull { it is Inet4Address } ?: return null
        InetSocketAddress(v4, port)
    } catch (_: Exception) {
        null
    }
}

private fun discoverLocalV4(): List<Inet4Address> {
    val out = ArrayList<Inet4Address>(4)
    try {
        val ifaces = NetworkInterface.getNetworkInterfaces()
        if (ifaces != null) {
            for (iface in ifaces) {
                val up = try { iface.isUp } catch (_: Exception) { false }
                if (!up) continue
                for (addr in iface.inetAddresses) {
                    if (addr is Inet4Address && !addr.isAnyLocalAddress && !addr.isLoopbackAddress && addr !in out) {
                        out += addr
                    }
                }
            }
        }
    } catch (_: Exception) {
    }
    if (LOCALHOST_V4 !in out) out += LOCALHOST_V4
    return out
}

private fun discoverLocalV6(): List<Inet6Address> {
    val out = ArrayList<Inet6Address>(2)
    try {
        val ifaces = NetworkInterface.getNetworkInterfaces()
        if (ifaces != null) {
            for (iface in ifaces) {
                val up = try { iface.isUp } catch (_: Exception) { false }
                if (!up) continue
                for (addr in iface.inetAddresses) {
                    if (addr is Inet6Address && !addr.isAnyLocalAddress && !addr.isLinkLocalAddress && !addr.isLoopbackAddress && addr !in out) {
                        out += addr
                    }
                }
            }
        }
    } catch (_: Exception) {
    }
    if (LOCALHOST_V6 !in out) out += LOCALHOST_V6
    return out
}
