package ai.opencode.server.p2p

import java.security.MessageDigest
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.nanoseconds

internal class P2pPool {
    private data class ConnKey(val clientPubHex: String, val serverPubHex: String)

    private sealed interface EndpointSlot {
        class Binding(val future: CompletableFuture<Result<P2pEndpoint>>) : EndpointSlot
        class Ready(val endpoint: P2pEndpoint) : EndpointSlot
    }

    private class EndpointEntry(val relays: MutableList<String>, var slot: EndpointSlot)

    private sealed interface ConnSlot {
        class Connecting(val future: CompletableFuture<Result<P2pConn>>) : ConnSlot
        class Connected(val conn: P2pConn, val endpoint: P2pEndpoint) : ConnSlot
    }

    private val lock = Any()
    private val endpoints = HashMap<String, MutableList<EndpointEntry>>()
    private val conns = HashMap<ConnKey, ConnSlot>()
    private val relayRegistry = ConcurrentHashMap<String, List<String>>()
    private var cachedClientKey: Pair<ByteArray, String>? = null

    fun registerRelays(serverPubHex: String, relays: List<String>) {
        val key = serverPubHex.trim().lowercase()
        if (!P2pCrypto.isHex64(key)) return
        val normalized = normalizeRelays(relays)
        relayRegistry[key] = normalized
    }

    fun relaysFor(serverPubHex: String): List<String>? =
        relayRegistry[serverPubHex.trim().lowercase()]

    fun refreshNetwork(reconnectRelay: Boolean = false) {
        val active = synchronized(lock) {
            endpoints.values.flatten().mapNotNull { (it.slot as? EndpointSlot.Ready)?.endpoint }
        }
        for (ep in active) ep.refreshNetwork(reconnectRelay)
    }

    private fun clientKey(clientSeed: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(clientSeed)
        synchronized(lock) {
            val cached = cachedClientKey
            if (cached != null && cached.first.contentEquals(digest)) return cached.second
        }
        val pubHex = P2pCrypto.hexEncode(P2pCrypto.ed25519PublicKey(clientSeed))
        synchronized(lock) {
            cachedClientKey = digest to pubHex
        }
        return pubHex
    }

    fun pairWithToken(
        code: String,
        relays: List<String>,
        clientSeed: ByteArray,
        role: String,
        name: String,
        platform: String,
    ): EnrolledServer {
        val normalized = normalizeRelays(relays)
        val clientPubHex = clientKey(clientSeed)
        val (ep, existed) = getOrBindEndpoint(clientSeed, clientPubHex, normalized)
        val result = runCatching {
            P2pPairing.pairOnEndpoint(ep, code, normalized, role, name, platform)
        }
        if (!ep.isUsable) {
            evictEndpoint(clientPubHex, ep)
        } else if (result.isFailure && !existed) {
            dropEndpointIfUnused(clientPubHex, ep)
        }
        val enrolled = result.getOrThrow()
        registerRelays(enrolled.serverPeerIdHex, enrolled.relayURLs)
        return enrolled
    }

    fun openHttpStream(
        serverPub: ByteArray,
        relays: List<String>,
        clientSeed: ByteArray,
        timeout: Duration,
    ): P2pStream {
        val deadlineNs = System.nanoTime() + timeout.inWholeNanoseconds
        val conn = getOrConnect(serverPub, relays, clientSeed, timeout)
        return try {
            conn.openStream()
        } catch (e: P2pError.Closed) {
            val key = ConnKey(clientKey(clientSeed), P2pCrypto.hexEncode(serverPub))
            invalidateIfSame(key, conn)
            when (e.reason) {
                CloseReason.Revoked, CloseReason.PolicyDenied, CloseReason.IdentityMismatch -> throw e
                else -> Unit
            }
            val remNs = deadlineNs - System.nanoTime()
            if (remNs <= 0L) throw P2pError.Timeout("p2p open_stream")
            getOrConnect(serverPub, relays, clientSeed, remNs.nanoseconds).openStream()
        }
    }

    private fun getOrConnect(
        serverPub: ByteArray,
        relays: List<String>,
        clientSeed: ByteArray,
        timeout: Duration,
    ): P2pConn {
        val serverPubHex = P2pCrypto.hexEncode(serverPub)
        if (relaysFor(serverPubHex) == null) {
            throw P2pError.ConnectFailed("unregistered p2p peer")
        }
        val clientPubHex = clientKey(clientSeed)
        val key = ConnKey(clientPubHex, serverPubHex)
        val deadlineNs = System.nanoTime() + timeout.inWholeNanoseconds
        while (true) {
            var waiter: CompletableFuture<Result<P2pConn>>? = null
            var ownGate: CompletableFuture<Result<P2pConn>>? = null
            synchronized(lock) {
                when (val slot = conns[key]) {
                    is ConnSlot.Connected -> if (!slot.conn.isClosed) return slot.conn
                    is ConnSlot.Connecting -> waiter = slot.future
                    null -> Unit
                }
                if (waiter == null) {
                    val gate = CompletableFuture<Result<P2pConn>>()
                    conns[key] = ConnSlot.Connecting(gate)
                    ownGate = gate
                }
            }
            if (ownGate != null) {
                return dialAndStore(key, serverPub, relays, clientSeed, clientPubHex, ownGate, deadlineNs)
            }
            val remNs = deadlineNs - System.nanoTime()
            if (remNs <= 0L) throw P2pError.Timeout("p2p connect")
            val outcome = try {
                waiter!!.get(remNs, TimeUnit.NANOSECONDS)
            } catch (_: TimeoutException) {
                throw P2pError.Timeout("p2p connect")
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                throw P2pError.ConnectFailed("p2p connect interrupted")
            }
            val conn = outcome.getOrElse { throw (it as? P2pError ?: P2pError.ConnectFailed(it.message ?: "connect failed")) }
            if (!conn.isClosed) return conn
        }
    }

    private fun dialAndStore(
        key: ConnKey,
        serverPub: ByteArray,
        relays: List<String>,
        clientSeed: ByteArray,
        clientPubHex: String,
        gate: CompletableFuture<Result<P2pConn>>,
        deadlineNs: Long,
    ): P2pConn {
        val remNs = deadlineNs - System.nanoTime()
        if (remNs <= 0L) {
            val err = P2pError.Timeout("p2p connect")
            finishDialError(key, gate, err)
            throw err
        }
        val normalized = normalizeRelays(relays)
        val ep = try {
            getOrBindEndpoint(clientSeed, clientPubHex, normalized).first
        } catch (e: P2pError) {
            finishDialError(key, gate, e)
            throw e
        }
        val conn = try {
            ep.connect(serverPub, HTTP_ALPN, remNs.nanoseconds)
        } catch (e: P2pError) {
            if (!ep.isUsable) evictEndpoint(clientPubHex, ep)
            finishDialError(key, gate, e)
            throw e
        }
        if (!ep.isUsable) {
            evictEndpoint(clientPubHex, ep)
            val err = P2pError.ConnectFailed("p2p endpoint became unusable")
            finishDialError(key, gate, err)
            throw err
        }
        synchronized(lock) {
            conns[key] = ConnSlot.Connected(conn, ep)
        }
        gate.complete(Result.success(conn))
        return conn
    }

    private fun finishDialError(key: ConnKey, gate: CompletableFuture<Result<P2pConn>>, err: P2pError) {
        synchronized(lock) {
            val current = conns[key]
            if (current is ConnSlot.Connecting && current.future === gate) conns.remove(key)
        }
        gate.complete(Result.failure(err))
    }

    private fun invalidateIfSame(key: ConnKey, stale: P2pConn) {
        synchronized(lock) {
            val current = conns[key]
            if (current is ConnSlot.Connected && (current.conn === stale || current.conn.isClosed)) {
                conns.remove(key)
            }
        }
    }

    private fun getOrBindEndpoint(
        clientSeed: ByteArray,
        clientPubHex: String,
        relays: List<String>,
    ): Pair<P2pEndpoint, Boolean> {
        while (true) {
            val dead = ArrayList<P2pEndpoint>()
            var ready: Pair<P2pEndpoint, List<String>>? = null
            var waiter: Pair<CompletableFuture<Result<P2pEndpoint>>, List<String>>? = null
            var ownGate: CompletableFuture<Result<P2pEndpoint>>? = null

            synchronized(lock) {
                val entries = endpoints.getOrPut(clientPubHex) { ArrayList() }
                val iter = entries.iterator()
                while (iter.hasNext()) {
                    val slot = iter.next().slot
                    if (slot is EndpointSlot.Ready && !slot.endpoint.isUsable) {
                        dead += slot.endpoint
                        iter.remove()
                    }
                }
                val idx = entries.indexOfFirst { entry -> entry.relays.any { it in relays } }
                if (idx >= 0) {
                    val safe = relays.filter { url ->
                        entries.indices.none { j -> j != idx && url in entries[j].relays }
                    }
                    for (url in safe) if (url !in entries[idx].relays) entries[idx].relays += url
                    when (val slot = entries[idx].slot) {
                        is EndpointSlot.Ready -> ready = slot.endpoint to safe
                        is EndpointSlot.Binding -> waiter = slot.future to safe
                    }
                } else {
                    val gate = CompletableFuture<Result<P2pEndpoint>>()
                    entries += EndpointEntry(relays.toMutableList(), EndpointSlot.Binding(gate))
                    ownGate = gate
                }
            }

            for (ep in dead) ep.shutdownWait(200.milliseconds)

            ready?.let { (ep, safe) ->
                ep.addRelays(safe)
                return ep to true
            }
            ownGate?.let { gate ->
                return bindAndStore(clientSeed, clientPubHex, relays, gate) to false
            }
            val (future, safe) = waiter!!
            val outcome = try {
                future.get()
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                throw P2pError.ConnectFailed("p2p bind interrupted")
            }
            val ep = outcome.getOrElse { throw (it as? P2pError ?: P2pError.ConnectFailed(it.message ?: "bind failed")) }
            if (ep.isUsable) {
                ep.addRelays(safe)
                return ep to true
            }
        }
    }

    private fun bindAndStore(
        clientSeed: ByteArray,
        clientPubHex: String,
        relays: List<String>,
        gate: CompletableFuture<Result<P2pEndpoint>>,
    ): P2pEndpoint {
        val ep = try {
            P2pEndpoint.bind(clientSeed, relays)
        } catch (e: P2pError) {
            synchronized(lock) {
                val entries = endpoints[clientPubHex]
                entries?.removeAll { (it.slot as? EndpointSlot.Binding)?.future === gate }
                if (entries != null && entries.isEmpty()) endpoints.remove(clientPubHex)
            }
            gate.complete(Result.failure(e))
            throw e
        }
        val merged = synchronized(lock) {
            val entry = endpoints[clientPubHex]?.firstOrNull { (it.slot as? EndpointSlot.Binding)?.future === gate }
            entry?.slot = EndpointSlot.Ready(ep)
            entry?.relays?.toList()
        }
        if (merged != null) ep.addRelays(merged)
        gate.complete(Result.success(ep))
        return ep
    }

    private fun evictEndpoint(clientPubHex: String, target: P2pEndpoint) {
        val removed = synchronized(lock) {
            val entries = endpoints[clientPubHex] ?: return@synchronized false
            val did = entries.removeAll { (it.slot as? EndpointSlot.Ready)?.endpoint === target }
            if (entries.isEmpty()) endpoints.remove(clientPubHex)
            did
        }
        if (removed) target.shutdownWait(200.milliseconds)
    }

    private fun dropEndpointIfUnused(clientPubHex: String, target: P2pEndpoint) {
        val removed = synchronized(lock) {
            val inUse = conns.entries.any { (key, slot) ->
                when (slot) {
                    is ConnSlot.Connected -> slot.endpoint === target
                    is ConnSlot.Connecting -> key.clientPubHex == clientPubHex
                }
            }
            if (inUse) return@synchronized false
            val entries = endpoints[clientPubHex] ?: return@synchronized false
            val did = entries.removeAll { (it.slot as? EndpointSlot.Ready)?.endpoint === target }
            if (entries.isEmpty()) endpoints.remove(clientPubHex)
            did
        }
        if (removed) target.shutdownWait(200.milliseconds)
    }

    companion object {
        fun normalizeRelays(relays: List<String>): List<String> {
            val out = ArrayList<String>()
            for (raw in relays) {
                val trimmed = raw.trim()
                if (trimmed.isNotEmpty() && trimmed !in out) out += trimmed
            }
            if (out.isEmpty()) out += DEFAULT_RELAY_URL
            return out
        }
    }
}
