package ai.opencode.server.p2p

import java.io.IOException
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetSocketAddress
import java.net.StandardProtocolFamily
import java.nio.ByteBuffer
import java.nio.channels.DatagramChannel
import java.nio.channels.SelectionKey
import java.nio.channels.Selector
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

private const val DRIVER_STACK_BYTES = 1024L * 1024L
private const val DEFAULT_RX_HIGH_WATER_BYTES = 4L * 1024L * 1024L
private const val MAX_ENGINE_CONNS = 64
private val MONO_START_NS = System.nanoTime()

private fun nowMonoNs(): ULong {
    val elapsed = (System.nanoTime() - MONO_START_NS).coerceAtLeast(0L).toULong()
    return 1_000_000_000uL + elapsed
}

private fun nowUnixSecs(): Long = System.currentTimeMillis() / 1000L

internal sealed interface DriverCmd {
    data class AddRelays(val relays: List<String>) : DriverCmd
    data class WaitSignalReady(val reply: CompletableFuture<Result<Unit>>) : DriverCmd
    data class PairLookup(val lookupPub: ByteArray, val reply: CompletableFuture<Result<PairFound?>>) : DriverCmd
    data class Dial(
        val serverPub: ByteArray,
        val protocol: String,
        val reply: CompletableFuture<Result<P2pConn>>,
    ) : DriverCmd
    data class CancelDial(val reply: CompletableFuture<Result<P2pConn>>) : DriverCmd
    data class StunResolved(val target: InetSocketAddress) : DriverCmd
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

    fun abortAndWait(reason: CloseReason, timeout: Duration) {
        if (closed.compareAndSet(false, true)) {
            val done = CompletableFuture<Unit>()
            if (sendCmd(DriverCmd.CloseConn(connId, reason, done))) {
                runCatching { done.get(timeout.inWholeMilliseconds.coerceAtLeast(1L), TimeUnit.MILLISECONDS) }
            }
        }
    }
}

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

    fun waitSignalReady(timeout: Duration) {
        val reply = CompletableFuture<Result<Unit>>()
        if (!post(DriverCmd.WaitSignalReady(reply))) {
            throw P2pError.ConnectFailed("p2p driver stopped")
        }
        awaitReply(reply, timeout, "relay signal auth")
    }

    fun pairLookup(lookupPub: ByteArray, timeout: Duration): PairFound? {
        val reply = CompletableFuture<Result<PairFound?>>()
        if (!post(DriverCmd.PairLookup(lookupPub, reply))) {
            throw P2pError.ConnectFailed("p2p driver stopped")
        }
        return awaitReply(reply, timeout, "pair_lookup")
    }

    fun connect(serverPub: ByteArray, protocol: String, timeout: Duration): P2pConn {
        val deadlineNs = System.nanoTime() + timeout.inWholeNanoseconds
        waitSignalReady(timeout)
        val remNs = deadlineNs - System.nanoTime()
        if (remNs <= 0L) throw P2pError.Timeout("p2p connect")
        val reply = CompletableFuture<Result<P2pConn>>()
        if (!post(DriverCmd.Dial(serverPub.copyOf(), protocol, reply))) {
            throw P2pError.ConnectFailed("p2p driver stopped")
        }
        return try {
            awaitReplyNs(reply, remNs, "p2p connect")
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
            val identity = P2pIdentity.fromSeed(clientSeed)
            val selector = try {
                Selector.open()
            } catch (e: IOException) {
                identity.wipe()
                throw P2pError.Io(e)
            }
            val cmdQueue = ConcurrentLinkedQueue<DriverCmd>()
            val stopped = AtomicBoolean(false)
            val unusable = AtomicBoolean(false)
            val boot = CompletableFuture<Result<Unit>>()
            val resolvedStun = stunAddr ?: if (relays.isNotEmpty()) DEFAULT_STUN_ADDR else null
            val endpoint = P2pEndpoint(cmdQueue, selector, stopped, unusable)

            val thread = Thread(
                null,
                {
                    try {
                        runDriver(identity, relays, resolvedStun, selector, cmdQueue, boot, unusable)
                    } catch (t: Throwable) {
                        boot.complete(Result.failure(P2pError.ConnectFailed("p2p driver crashed: ${t::class.java.simpleName}")))
                    } finally {
                        stopped.set(true)
                        identity.wipe()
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
        future.get(timeoutNs, TimeUnit.NANOSECONDS)
    } catch (_: TimeoutException) {
        throw P2pError.Timeout(op)
    } catch (_: InterruptedException) {
        Thread.currentThread().interrupt()
        throw P2pError.ConnectFailed("interrupted during $op")
    } catch (e: Exception) {
        throw P2pError.ConnectFailed("p2p driver stopped")
    }
    return result.getOrElse { err ->
        if (err is P2pError) throw err
        throw P2pError.ConnectFailed(err.message ?: op)
    }
}

private class ActiveConn(
    val connId: Long,
    val handle: Long,
    val serverPub: ByteArray,
    val peerHex: String,
    val protocol: String,
    var connected: Boolean,
    val closed: AtomicBoolean,
    val closeInfo: AtomicReference<Pair<CloseReason, Boolean>?>,
    var connectReply: CompletableFuture<Result<P2pConn>>?,
    val streams: HashMap<Int, StreamShared> = HashMap(),
)

private fun runDriver(
    identity: P2pIdentity,
    relays: List<String>,
    stunAddr: String?,
    selector: Selector,
    cmdQueue: ConcurrentLinkedQueue<DriverCmd>,
    boot: CompletableFuture<Result<Unit>>,
    unusable: AtomicBoolean,
) {
    val engine = BloodP2pNative.engineNew(MAX_ENGINE_CONNS)
    if (engine == 0L) {
        boot.complete(Result.failure(P2pError.ConnectFailed("bp_engine_new failed")))
        return
    }

    val udp4: DatagramChannel
    val udp4Port: Int
    try {
        udp4 = DatagramChannel.open(StandardProtocolFamily.INET)
        udp4.configureBlocking(false)
        udp4.bind(InetSocketAddress(0))
        udp4Port = (udp4.localAddress as InetSocketAddress).port
        udp4.register(selector, SelectionKey.OP_READ)
    } catch (e: IOException) {
        BloodP2pNative.engineFree(engine)
        boot.complete(Result.failure(P2pError.Io(e)))
        return
    }

    var udp6: DatagramChannel? = null
    var udp6Port = 0
    try {
        val ch = DatagramChannel.open(StandardProtocolFamily.INET6)
        ch.configureBlocking(false)
        ch.bind(InetSocketAddress(0))
        udp6Port = (ch.localAddress as InetSocketAddress).port
        ch.register(selector, SelectionKey.OP_READ)
        udp6 = ch
    } catch (_: Exception) {
        runCatching { udp6?.close() }
        udp6 = null
        udp6Port = 0
    }

    val ifacesV4 = P2pStun.discoverLocalV4()
    val ifacesV6 = P2pStun.discoverLocalV6()

    val wake = { runCatching { selector.wakeup() }; Unit }
    val signal = P2pSignal(relays, identity, wake)
    val driver = Driver(
        engine = engine,
        seed = identity.seedCopy(),
        selector = selector,
        cmdQueue = cmdQueue,
        udp4 = udp4,
        udp4Port = udp4Port,
        udp6 = udp6,
        udp6Port = udp6Port,
        ifacesV4 = ifacesV4,
        ifacesV6 = ifacesV6,
        stunTxId = null,
        signal = signal,
        unusable = unusable,
    )
    boot.complete(Result.success(Unit))
    if (stunAddr != null) {
        Thread(
            {
                val target = P2pStun.resolveStunV4(stunAddr) ?: return@Thread
                cmdQueue.add(DriverCmd.StunResolved(target))
                wake()
            },
            "opencode-p2p-stun-dns",
        ).apply {
            isDaemon = true
            start()
        }
    }
    val done = driver.runLoop()
    driver.shutdownAll()
    done?.complete(Unit)
}

private class Driver(
    private val engine: Long,
    private val seed: ByteArray,
    private val selector: Selector,
    private val cmdQueue: ConcurrentLinkedQueue<DriverCmd>,
    private val udp4: DatagramChannel,
    private val udp4Port: Int,
    private val udp6: DatagramChannel?,
    private val udp6Port: Int,
    private val ifacesV4: List<Inet4Address>,
    private val ifacesV6: List<Inet6Address>,
    private var stunTxId: ByteArray?,
    private val signal: P2pSignal,
    private val unusable: AtomicBoolean,
) {
    private var srflxV4: StunMappedV4? = null
    private var nextConnId = 1L
    private val conns = HashMap<Long, ActiveConn>()
    private val byPeerHex = HashMap<String, Long>()
    private val udpRoutes = HashMap<InetSocketAddress, Long>()
    private var pollBuf = ByteArray(256 * 1024)
    private var sdpBuf = ByteArray(8 * 1024)
    private val rxUdpArray = ByteArray(65_536)
    private val rxUdpBuf = ByteBuffer.wrap(rxUdpArray)
    private val postCmd: (DriverCmd) -> Boolean = { cmd ->
        cmdQueue.add(cmd)
        runCatching { selector.wakeup() }
        true
    }

    fun runLoop(): CompletableFuture<Unit>? {
        while (true) {
            while (true) {
                val cmd = cmdQueue.poll() ?: break
                if (cmd is DriverCmd.Shutdown) return cmd.done
                handleCmd(cmd)
            }

            drainUdp4()
            drainUdp6()
            pollSignal()
            fireTimers()
            pollSignal()

            val waitNs = computeWaitTimeoutNs()
            try {
                when {
                    waitNs == null -> selector.select()
                    waitNs <= 0L -> selector.selectNow()
                    else -> selector.select(((waitNs + 999_999L) / 1_000_000L).coerceAtLeast(1L))
                }
                selector.selectedKeys().clear()
            } catch (_: IOException) {
                return null
            }
        }
    }

    fun shutdownAll() {
        val ids = conns.keys.toList()
        for (id in ids) closeConn(id, CloseReason.Shutdown)
        flushSignalBriefly()
        signal.close()
        runCatching { udp4.close() }
        runCatching { udp6?.close() }
        BloodP2pNative.engineFree(engine)
        P2pCrypto.wipeBytes(seed)
    }

    private fun handleCmd(cmd: DriverCmd) {
        when (cmd) {
            is DriverCmd.AddRelays -> signal.addRelays(cmd.relays)
            is DriverCmd.WaitSignalReady -> signal.waitReady(cmd.reply)
            is DriverCmd.PairLookup -> signal.sendPairLookup(cmd.lookupPub, cmd.reply)
            is DriverCmd.Dial -> dialConn(cmd.serverPub, cmd.protocol, cmd.reply)
            is DriverCmd.CancelDial -> {
                val pending = conns.values.firstOrNull { it.connectReply === cmd.reply }
                if (pending != null) {
                    closeConn(pending.connId, CloseReason.Aborted)
                } else if (cmd.reply.isDone) {
                    cmd.reply.getNow(null)?.getOrNull()?.let { closeConn(it.connId, CloseReason.Aborted) }
                }
            }
            is DriverCmd.StunResolved -> {
                if (srflxV4 == null && stunTxId == null) {
                    val tx = P2pCrypto.randomBytes(12)
                    val req = P2pStun.buildBindingRequest(tx)
                    val sent = runCatching { udp4.send(ByteBuffer.wrap(req), cmd.target) }.getOrDefault(0)
                    if (sent > 0) stunTxId = tx
                }
            }
            is DriverCmd.OpenStream -> openStream(cmd.connId, cmd.reply)
            is DriverCmd.FlushTx -> if (flushConnTx(cmd.connId)) drainConn(cmd.connId)
            is DriverCmd.RxConsumed -> {
                val handle = conns[cmd.connId]?.handle ?: return
                BloodP2pNative.connStreamRxConsumed(engine, handle, cmd.streamId, cmd.bytes, nowMonoNs().toLong())
                drainConn(cmd.connId)
            }
            is DriverCmd.CloseStream -> {
                conns[cmd.connId]?.handle?.let { handle ->
                    BloodP2pNative.connCloseStream(engine, handle, cmd.streamId, nowMonoNs().toLong())
                    drainConn(cmd.connId)
                }
                if (cmd.evict) conns[cmd.connId]?.streams?.remove(cmd.streamId)
            }
            is DriverCmd.ResetStream -> {
                conns[cmd.connId]?.handle?.let { handle ->
                    BloodP2pNative.connResetStream(engine, handle, cmd.streamId, cmd.code, nowMonoNs().toLong())
                    drainConn(cmd.connId)
                }
                if (cmd.evict) conns[cmd.connId]?.streams?.remove(cmd.streamId)
            }
            is DriverCmd.EvictStream -> {
                val conn = conns[cmd.connId] ?: return
                if (conn.streams[cmd.streamId]?.isEvictable() == true) {
                    conn.streams.remove(cmd.streamId)
                }
            }
            is DriverCmd.CloseConn -> {
                closeConn(cmd.connId, cmd.abortReason)
                if (cmd.done != null) {
                    flushSignalBriefly()
                    cmd.done.complete(Unit)
                }
            }
            is DriverCmd.Shutdown -> Unit
        }
    }

    private fun dialConn(serverPub: ByteArray, protocol: String, reply: CompletableFuture<Result<P2pConn>>) {
        if (!signal.hasUrls) {
            reply.complete(Result.failure(P2pError.ConnectFailed("no relay configured")))
            return
        }
        val tlv = try {
            P2pCodec.encodeConnConfig(
                ConnConfig(
                    protocol = protocol,
                    maxStreamRxBytes = DEFAULT_RX_HIGH_WATER_BYTES,
                    manualRxCredit = true,
                ),
            )
        } catch (e: P2pError) {
            reply.complete(Result.failure(e))
            return
        }
        val rng32 = P2pCrypto.randomBytes(32)
        val seed64 = ByteArray(64)
        System.arraycopy(seed, 0, seed64, 0, 32)
        System.arraycopy(rng32, 0, seed64, 32, 32)
        P2pCrypto.wipeBytes(rng32)

        val nowNs = nowMonoNs().toLong()
        val handle = try {
            BloodP2pNative.connNewEx(engine, true, false, seed64, serverPub, tlv, nowUnixSecs(), nowNs)
        } finally {
            P2pCrypto.wipeBytes(seed64)
        }
        if (handle == 0L) {
            reply.complete(Result.failure(P2pError.ConnectFailed("bp_conn_new_ex failed")))
            return
        }

        addLocalCandidates(handle, nowNs)
        try {
            createOffer(handle, nowNs)
        } catch (e: P2pError) {
            BloodP2pNative.connFree(engine, handle)
            reply.complete(Result.failure(e))
            return
        }
        if (signal.isAuthed) {
            BloodP2pNative.connSetRelayReady(engine, handle, true, nowNs)
        }

        val connId = nextConnId++
        val peerHex = P2pCrypto.hexEncode(serverPub)
        val active = ActiveConn(
            connId = connId,
            handle = handle,
            serverPub = serverPub,
            peerHex = peerHex,
            protocol = protocol,
            connected = false,
            closed = AtomicBoolean(false),
            closeInfo = AtomicReference(null),
            connectReply = reply,
        )
        val prev = byPeerHex[peerHex]
        if (prev != null && prev != connId) {
            closeConn(prev, CloseReason.Aborted)
        }
        conns[connId] = active
        byPeerHex[peerHex] = connId
        drainConn(connId)
    }

    private fun addLocalCandidates(handle: Long, nowNs: Long) {
        if (udp4Port > 0) {
            for (ip in ifacesV4) {
                BloodP2pNative.connAddCandidateEx(
                    engine, handle, ip.address, udp4Port, BloodP2pNative.BP_CAND_HOST, null, 0, nowNs,
                )
            }
            srflxV4?.let { srflx ->
                val primary = ifacesV4.firstOrNull { !it.isLoopbackAddress } ?: P2pStun.LOCALHOST_V4
                BloodP2pNative.connAddCandidateEx(
                    engine, handle, srflx.ip.address, srflx.port,
                    BloodP2pNative.BP_CAND_SRFLX, primary.address, udp4Port, nowNs,
                )
            }
        }
        if (udp6 != null && udp6Port > 0) {
            for (ip in ifacesV6) {
                BloodP2pNative.connAddCandidateEx(
                    engine, handle, ip.address, udp6Port, BloodP2pNative.BP_CAND_HOST, null, 0, nowNs,
                )
            }
        }
    }

    private fun createOffer(handle: Long, nowNs: Long) {
        while (true) {
            val rc = BloodP2pNative.connCreateOffer(engine, handle, nowNs, sdpBuf)
            if (rc == BloodP2pNative.BP_ERR_BUF_TOO_SMALL) {
                sdpBuf = ByteArray(sdpBuf.size * 2)
                continue
            }
            if (rc < 0) throw P2pError.ConnectFailed("bp_conn_create_offer failed ($rc)")
            return
        }
    }

    private fun openStream(connId: Long, reply: CompletableFuture<Result<P2pStream>>) {
        val conn = conns[connId]
        if (conn == null) {
            reply.complete(Result.failure(P2pError.Closed(CloseReason.LocalClose, false)))
            return
        }
        val rc = BloodP2pNative.connOpenStream(engine, conn.handle)
        if (rc < 0) {
            reply.complete(Result.failure(P2pError.Closed(CloseReason.Aborted, true)))
            return
        }
        val streamId = rc and 0xffff
        val shared = StreamShared()
        conn.streams[streamId] = shared
        reply.complete(Result.success(P2pStream(connId, streamId, shared) { postCmd(it) }))
    }

    private fun closeConn(connId: Long, abortReason: CloseReason?) {
        val handle = conns[connId]?.handle ?: return
        val reason = abortReason ?: CloseReason.LocalClose
        if (abortReason != null) {
            BloodP2pNative.connAbort(engine, handle, abortReason.code)
        } else {
            BloodP2pNative.connClose(engine, handle, nowMonoNs().toLong())
        }
        drainConn(connId)
        finalizeConnRemoved(connId, reason, retryable = false)
    }

    private fun finalizeConnRemoved(connId: Long, reason: CloseReason, retryable: Boolean) {
        val conn = conns.remove(connId) ?: return
        conn.closed.set(true)
        conn.closeInfo.set(reason to retryable)
        conn.connectReply?.complete(Result.failure(P2pError.Closed(reason, retryable)))
        conn.connectReply = null
        for (s in conn.streams.values) s.markConnClosed(reason, retryable)
        conn.streams.clear()
        if (byPeerHex[conn.peerHex] == connId) byPeerHex.remove(conn.peerHex)
        udpRoutes.entries.removeAll { it.value == connId }
        BloodP2pNative.connFree(engine, conn.handle)
    }

    private fun flushConnTx(connId: Long): Boolean {
        val conn = conns[connId] ?: return false
        val entries = conn.streams.entries.filter { it.value.hasTxWork() }.map { it.key to it.value }
        if (entries.isEmpty()) return false
        val nowNs = nowMonoNs().toLong()
        var sentAny = false
        for ((sid, shared) in entries) {
            while (true) {
                val frame = shared.peekTxFront() ?: break
                val rc = BloodP2pNative.connSend(engine, conn.handle, sid, frame, nowNs)
                if (rc == BloodP2pNative.BP_OK) {
                    sentAny = true
                    if (shared.popTxFront()) {
                        BloodP2pNative.connCloseStream(engine, conn.handle, sid, nowNs)
                    }
                    continue
                }
                if (rc == BloodP2pNative.BP_ERR_FULL || rc == BloodP2pNative.BP_ERR_WOULD_BLOCK) {
                    break
                }
                if (rc == BloodP2pNative.BP_ERR_CLOSED) {
                    shared.markConnClosed(CloseReason.RemoteClose, true)
                } else {
                    shared.markReset(sid, 0)
                    BloodP2pNative.connResetStream(engine, conn.handle, sid, 0, nowNs)
                    sentAny = true
                }
                break
            }
            if (shared.isEvictable()) conn.streams.remove(sid)
        }
        return sentAny
    }

    private fun drainConn(connId: Long) {
        var needIceRestart = false
        var closedEvent: Pair<CloseReason, Boolean>? = null
        while (true) {
            val handle = conns[connId]?.handle ?: return
            val n = BloodP2pNative.connPollBatch(engine, handle, pollBuf)
            if (n == 0) break
            if (n == BloodP2pNative.BP_ERR_BUF_TOO_SMALL) {
                pollBuf = ByteArray(pollBuf.size * 2)
                continue
            }
            if (n < 0) break

            var mismatch = false
            runCatching {
                P2pCodec.decodePollBatch(pollBuf, n) { action ->
                    when (action) {
                        is PollAction.SendUdp -> {
                            udpRoutes[action.to] = connId
                            val buf = ByteBuffer.wrap(action.data)
                            if (action.to.address is Inet4Address) {
                                runCatching { udp4.send(buf, action.to) }
                            } else if (action.to.address is Inet6Address) {
                                runCatching { udp6?.send(buf, action.to) }
                            }
                        }
                        is PollAction.SendRelay -> {
                            conns[connId]?.let { signal.sendRelay(it.serverPub, action.data) }
                        }
                        is PollAction.SendSignal -> {
                            val conn = conns[connId] ?: return@decodePollBatch
                            val msg = when (action.kind) {
                                "offer" -> OutboundSignal.Offer(conn.peerHex, action.value, conn.protocol)
                                "answer" -> OutboundSignal.Answer(conn.peerHex, action.value)
                                "ice_restart" -> OutboundSignal.IceRestart(conn.peerHex, action.value)
                                "candidate" -> OutboundSignal.Candidate(conn.peerHex, action.value)
                                else -> null
                            }
                            if (msg != null) signal.sendSignal(msg)
                        }
                        is PollAction.Connected -> {
                            val conn = conns[connId] ?: return@decodePollBatch
                            if (action.peerKey != null && !P2pCrypto.ctEq(action.peerKey, conn.serverPub)) {
                                mismatch = true
                                return@decodePollBatch
                            }
                            conn.connected = true
                            val reply = conn.connectReply
                            conn.connectReply = null
                            reply?.complete(
                                Result.success(
                                    P2pConn(conn.connId, conn.serverPub, conn.closed, conn.closeInfo, postCmd),
                                ),
                            )
                        }
                        PollAction.PathChanged, PollAction.StreamOpened -> Unit
                        is PollAction.Frame -> {
                            conns[connId]?.streams?.get(action.streamId)?.pushRx(action.data)
                        }
                        is PollAction.StreamHalfClosed -> {
                            val conn = conns[connId] ?: return@decodePollBatch
                            val s = conn.streams[action.streamId] ?: return@decodePollBatch
                            s.markRemoteEof()
                            if (s.isEvictable()) conn.streams.remove(action.streamId)
                        }
                        is PollAction.StreamReset -> {
                            val conn = conns[connId] ?: return@decodePollBatch
                            val s = conn.streams[action.streamId] ?: return@decodePollBatch
                            s.markReset(action.streamId, action.code)
                            if (s.isEvictable()) conn.streams.remove(action.streamId)
                        }
                        PollAction.HalfClosed -> {
                            conns[connId]?.streams?.values?.forEach(StreamShared::markRemoteEof)
                        }
                        is PollAction.Closed -> closedEvent = action.reason to action.retryable
                        PollAction.NeedIceRestart -> needIceRestart = true
                    }
                }
            }
            if (mismatch) {
                BloodP2pNative.connAbort(engine, handle, CloseReason.IdentityMismatch.code)
            }
            closedEvent?.let { (reason, retryable) ->
                finalizeConnRemoved(connId, reason, retryable)
                return
            }
        }
        if (needIceRestart) triggerIceRestart(connId)
    }

    private fun triggerIceRestart(connId: Long) {
        val handle = conns[connId]?.handle ?: return
        val ufrag = P2pCrypto.hexEncode(P2pCrypto.randomBytes(4)).toByteArray(Charsets.US_ASCII)
        val pwd = P2pCrypto.hexEncode(P2pCrypto.randomBytes(12)).toByteArray(Charsets.US_ASCII)
        val tieRaw = P2pCrypto.randomBytes(8)
        var tie = 0L
        for (i in 0 until 8) tie = tie or ((tieRaw[i].toLong() and 0xffL) shl (i * 8))
        val nowNs = nowMonoNs().toLong()
        while (true) {
            val rc = BloodP2pNative.connOnNetworkChange(engine, handle, ufrag, pwd, tie, nowNs, sdpBuf)
            if (rc == BloodP2pNative.BP_ERR_BUF_TOO_SMALL) {
                sdpBuf = ByteArray(sdpBuf.size * 2)
                continue
            }
            break
        }
        drainConn(connId)
    }

    private fun drainUdp4() {
        while (true) {
            rxUdpBuf.clear()
            val remote = try {
                udp4.receive(rxUdpBuf) as? InetSocketAddress
            } catch (_: IOException) {
                return
            } ?: return
            val n = rxUdpBuf.position()
            if (n <= 0) continue
            val firstByte = rxUdpArray[0].toInt() and 0xff
            val txId = stunTxId
            if (txId != null && firstByte <= 3) {
                val mapped = P2pStun.parseBindingResponse(rxUdpArray, n, txId)
                if (mapped != null) {
                    srflxV4 = mapped
                    stunTxId = null
                    continue
                }
            }
            val remoteIp = remote.address as? Inet4Address ?: continue
            val localIp = P2pStun.matchLocalV4(ifacesV4, remoteIp)
            val localBe = P2pStun.ipv4ToBeInt(localIp)
            val remoteBe = P2pStun.ipv4ToBeInt(remoteIp)
            val nowNs = nowMonoNs().toLong()
            for (cid in resolveUdpTargets(remote, firstByte <= 3)) {
                val handle = conns[cid]?.handle ?: continue
                BloodP2pNative.connOnUdpV4(engine, handle, localBe, udp4Port, remoteBe, remote.port, rxUdpArray, n, nowNs)
                drainConn(cid)
                if (flushConnTx(cid)) drainConn(cid)
            }
        }
    }

    private fun drainUdp6() {
        val ch = udp6 ?: return
        while (true) {
            rxUdpBuf.clear()
            val remote = try {
                ch.receive(rxUdpBuf) as? InetSocketAddress
            } catch (_: IOException) {
                return
            } ?: return
            val n = rxUdpBuf.position()
            if (n <= 0) continue
            val remoteIp = remote.address as? Inet6Address ?: continue
            val localIp = P2pStun.matchLocalV6(ifacesV6, remoteIp)
            val firstByte = rxUdpArray[0].toInt() and 0xff
            val nowNs = nowMonoNs().toLong()
            for (cid in resolveUdpTargets(remote, firstByte <= 3)) {
                val handle = conns[cid]?.handle ?: continue
                BloodP2pNative.connOnUdpV6(
                    engine, handle, localIp.address, udp6Port, remoteIp.address, remote.port, rxUdpArray, n, nowNs,
                )
                drainConn(cid)
                if (flushConnTx(cid)) drainConn(cid)
            }
        }
    }

    private fun resolveUdpTargets(remote: InetSocketAddress, isStun: Boolean): List<Long> {
        if (conns.size == 1) return conns.keys.toList()
        udpRoutes[remote]?.let { return listOf(it) }
        if (isStun) return conns.keys.toList()
        return emptyList()
    }

    private fun pollSignal() {
        val events = signal.poll(System.nanoTime())
        if (signal.isFatal) unusable.set(true)
        for (ev in events) handleSignalEvent(ev)
    }

    private fun handleSignalEvent(ev: SignalEvent) {
        val nowNs = nowMonoNs().toLong()
        when (ev) {
            is SignalEvent.StateChanged -> {
                for (cid in conns.keys.toList()) {
                    val handle = conns[cid]?.handle ?: continue
                    BloodP2pNative.connSetRelayReady(engine, handle, ev.authed, nowNs)
                    drainConn(cid)
                    if (ev.authed && flushConnTx(cid)) drainConn(cid)
                }
            }
            is SignalEvent.Answer -> {
                val cid = byPeerHex[ev.fromHex] ?: return
                val handle = conns[cid]?.handle ?: return
                BloodP2pNative.connOnAnswer(engine, handle, ev.sdp.toByteArray(Charsets.UTF_8), nowNs)
                drainConn(cid)
            }
            is SignalEvent.Offer -> onOfferSdp(ev.fromHex, ev.sdp, nowNs)
            is SignalEvent.IceRestart -> onOfferSdp(ev.fromHex, ev.sdp, nowNs)
            is SignalEvent.Candidate -> {
                val cid = byPeerHex[ev.fromHex] ?: return
                val handle = conns[cid]?.handle ?: return
                BloodP2pNative.connOnRemoteCandidate(engine, handle, ev.candidate.toByteArray(Charsets.UTF_8), nowNs)
                drainConn(cid)
            }
            is SignalEvent.Reject -> {
                val cid = byPeerHex[ev.fromHex] ?: return
                val conn = conns[cid] ?: return
                if (!conn.connected && (ev.protocol == null || ev.protocol == conn.protocol)) {
                    closeConn(cid, ev.reason)
                }
            }
            is SignalEvent.RelayData -> {
                val cid = byPeerHex[P2pCrypto.hexEncode(ev.fromKey)] ?: return
                val handle = conns[cid]?.handle ?: return
                BloodP2pNative.connOnRelay(engine, handle, ev.payload, nowNs)
                drainConn(cid)
                if (flushConnTx(cid)) drainConn(cid)
            }
        }
    }

    private fun onOfferSdp(fromHex: String, sdp: String, nowNs: Long) {
        val cid = byPeerHex[fromHex] ?: return
        val handle = conns[cid]?.handle ?: return
        val bytes = sdp.toByteArray(Charsets.UTF_8)
        while (true) {
            val rc = BloodP2pNative.connOnOffer(engine, handle, bytes, nowNs, sdpBuf)
            if (rc == BloodP2pNative.BP_ERR_BUF_TOO_SMALL) {
                sdpBuf = ByteArray(sdpBuf.size * 2)
                continue
            }
            break
        }
        drainConn(cid)
    }

    private fun fireTimers() {
        val nowNs = nowMonoNs()
        for (cid in conns.keys.toList()) {
            val handle = conns[cid]?.handle ?: continue
            val dl = BloodP2pNative.connNextDeadlineNs(engine, handle).toULong()
            if (dl <= nowNs) {
                BloodP2pNative.connOnTimer(engine, handle, nowNs.toLong())
                drainConn(cid)
            }
            if (flushConnTx(cid)) drainConn(cid)
        }
    }

    private fun computeWaitTimeoutNs(): Long? {
        var waitNs: Long? = signal.nextDeadlineNs()?.let { (it - System.nanoTime()).coerceAtLeast(0L) }
        var minNs = BloodP2pNative.BP_NO_DEADLINE
        for (conn in conns.values) {
            val dl = BloodP2pNative.connNextDeadlineNs(engine, conn.handle).toULong()
            if (dl < minNs) minNs = dl
        }
        if (minNs != BloodP2pNative.BP_NO_DEADLINE) {
            val nowNs = nowMonoNs()
            val connWait = if (minNs <= nowNs) 0L else (minNs - nowNs).coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
            waitNs = if (waitNs == null) connWait else minOf(waitNs, connWait)
        }
        return waitNs
    }

    private fun flushSignalBriefly() {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(100)
        while (signal.hasPendingWrites && System.nanoTime() < deadline) {
            try {
                Thread.sleep(5)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return
            }
        }
    }
}
