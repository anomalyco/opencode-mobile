package ai.opencode.server.p2p

import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.server.OpenCodeServer
import android.os.Build
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit

internal object P2pRuntime {
    val pool: P2pPool by lazy { P2pPool() }
    val identityStore: P2pIdentityStore by lazy { P2pIdentityStore.live() }
}

data class P2pClient(
    val isAvailable: () -> Boolean,
    val publicKeyHex: suspend () -> String = { throw P2pError.LibraryUnavailable() },
    val pair: suspend (code: String, relays: List<String>, deviceName: String) -> EnrolledServer,
    val register: (server: OpenCodeServer) -> Unit = {},
    val shouldAttemptUpgrade: (serverID: String) -> Boolean = { false },
    val recordUpgradeInFlight: (serverID: String) -> Unit = {},
    val recordUpgradeFailure: (serverID: String) -> Unit = {},
    val recordUpgradeSuccess: (serverID: String) -> Unit = {},
    val recordUpgradeCancelled: (serverID: String) -> Unit = {},
    val refreshNetwork: (reconnectRelay: Boolean) -> Unit = {},
) {
    companion object Key : DependencyKey<P2pClient> {
        fun defaultDeviceName(): String {
            val model = runCatching { Build.MODEL?.trim() }.getOrNull().orEmpty()
            return model.ifEmpty { "Android" }
        }

        private fun truncateUtf8(value: String, maxBytes: Int): String {
            val trimmed = value.trim()
            if (trimmed.toByteArray(Charsets.UTF_8).size <= maxBytes) return trimmed
            var end = trimmed.length
            while (end > 0 && trimmed.substring(0, end).toByteArray(Charsets.UTF_8).size > maxBytes) {
                end -= 1
            }
            return trimmed.substring(0, end)
        }

        override val liveValue: P2pClient by lazy {
            val backoff = UpgradeBackoff()
            P2pClient(
                isAvailable = { BloodP2pNative.isAvailable },
                publicKeyHex = {
                    withContext(Dispatchers.IO) {
                        val seed = P2pRuntime.identityStore.getOrCreateSeed()
                        try {
                            P2pCrypto.hexEncode(P2pCrypto.ed25519PublicKey(seed))
                        } finally {
                            P2pCrypto.wipeBytes(seed)
                        }
                    }
                },
                pair = { code, relays, deviceName ->
                    withContext(Dispatchers.IO) {
                        val seed = P2pRuntime.identityStore.getOrCreateSeed()
                        try {
                            P2pRuntime.pool.pairWithToken(
                                code = code,
                                relays = relays,
                                clientSeed = seed,
                                role = "client",
                                name = truncateUtf8(deviceName, 128),
                                platform = "android",
                            )
                        } finally {
                            P2pCrypto.wipeBytes(seed)
                        }
                    }
                },
                register = { server ->
                    val pub = server.p2pServerPub ?: OpenCodeServer.parseP2PURL(server.url)
                    if (pub != null) {
                        P2pRuntime.pool.registerRelays(pub, server.p2pRelays)
                    }
                },
                shouldAttemptUpgrade = backoff::shouldAttempt,
                recordUpgradeInFlight = backoff::recordInFlight,
                recordUpgradeFailure = backoff::recordFailure,
                recordUpgradeSuccess = backoff::recordSuccess,
                recordUpgradeCancelled = backoff::recordCancelled,
                refreshNetwork = { P2pRuntime.pool.refreshNetwork(it) },
            )
        }

        override val testValue: P2pClient = P2pClient(
            isAvailable = { false },
            pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
        )
    }
}

internal class UpgradeBackoff(private val nowMs: () -> Long = { System.currentTimeMillis() }) {
    private data class Entry(val failures: Int, val nextAttemptMs: Long, val inFlight: Boolean)

    private val lock = Any()
    private val entries = HashMap<String, Entry>()

    fun shouldAttempt(serverID: String): Boolean = synchronized(lock) {
        val entry = entries[serverID] ?: return true
        !entry.inFlight && nowMs() >= entry.nextAttemptMs
    }

    fun recordInFlight(serverID: String) = synchronized(lock) {
        val prev = entries[serverID]
        entries[serverID] = Entry(prev?.failures ?: 0, prev?.nextAttemptMs ?: 0L, inFlight = true)
    }

    fun recordFailure(serverID: String) = synchronized(lock) {
        val failures = (entries[serverID]?.failures ?: 0) + 1
        val delayMinutes = when (failures) {
            1 -> 5L
            2 -> 15L
            3 -> 60L
            else -> 360L
        }
        entries[serverID] = Entry(
            failures = failures,
            nextAttemptMs = nowMs() + TimeUnit.MINUTES.toMillis(delayMinutes),
            inFlight = false,
        )
    }

    fun recordSuccess(serverID: String) = synchronized(lock) {
        entries.remove(serverID)
        Unit
    }

    fun recordCancelled(serverID: String) = synchronized(lock) {
        val prev = entries[serverID] ?: return@synchronized
        entries[serverID] = prev.copy(inFlight = false)
    }
}
