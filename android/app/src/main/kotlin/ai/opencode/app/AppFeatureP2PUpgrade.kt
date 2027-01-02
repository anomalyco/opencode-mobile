package ai.opencode.app

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.cancellable
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.ServerLinkClient
import ai.opencode.server.p2p.EnrolledServer
import ai.opencode.server.p2p.P2pClient
import ai.opencode.server.p2p.P2pError
import ai.opencode.server.p2p.P2pPairing
import kotlinx.coroutines.CancellationException
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

private val NOT_FOUND_RETRY_DELAYS = listOf(
    250.milliseconds,
    500.milliseconds,
    1000.milliseconds,
    1500.milliseconds,
)

internal fun maybeUpgradeServerToP2P(server: OpenCodeServer): Effect<AppFeature.Action> {
    if (server.directHTTP || server.hasP2P || server.isP2PURL) return Effect.none()
    val p2p = dependency(P2pClient)
    val id = server.persistenceID
    if (!p2p.isAvailable() || !p2p.shouldAttemptUpgrade(id)) return Effect.none()
    p2p.recordUpgradeInFlight(id)
    val client = dependency(OpenCodeClient)
    val clock = dependency(Clock)
    return Effect.run<AppFeature.Action> { send ->
        try {
            val info = client.serverInfo(server, 10.seconds)
            if (!info.p2pPairing || info.relays.isEmpty()) {
                p2p.recordUpgradeFailure(id)
                return@run
            }
            val issued = client.issuePairing(server)
            if (issued.id.isBlank() || !P2pPairing.isCanonicalPairToken(issued.code)) {
                if (issued.id.isNotBlank()) {
                    runCatching { client.cancelPairing(server, issued.id) }
                }
                p2p.recordUpgradeFailure(id)
                return@run
            }
            val enrolled = try {
                pairWithNotFoundRetries(p2p, clock, issued.code, info.relays)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                runCatching { client.cancelPairing(server, issued.id) }
                p2p.recordUpgradeFailure(id)
                AppLog.network.notice { "P2P auto-upgrade pair failed: ${e::class.java.simpleName}" }
                return@run
            }
            val p2pURL = "p2p://${enrolled.serverPubHex}"
            val probeTarget = server.copy(
                p2pServerPub = enrolled.serverPubHex,
                p2pRelays = enrolled.relayURLs,
                p2pDeviceID = enrolled.deviceID,
            ).at(p2pURL)
            p2p.register(probeTarget)
            try {
                client.serverInfo(probeTarget, 15.seconds)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                p2p.recordUpgradeFailure(id)
                AppLog.network.notice { "P2P auto-upgrade probe failed: ${e::class.java.simpleName}" }
                return@run
            }
            p2p.recordUpgradeSuccess(id)
            send(
                AppFeature.Action.P2pUpgradeSucceeded(
                    persistenceID = id,
                    serverPub = enrolled.serverPubHex,
                    relays = enrolled.relayURLs,
                    deviceID = enrolled.deviceID,
                ),
            )
        } catch (e: CancellationException) {
            p2p.recordUpgradeSuccess(id)
            throw e
        } catch (e: Exception) {
            p2p.recordUpgradeFailure(id)
            AppLog.network.notice { "P2P auto-upgrade skipped: ${e::class.java.simpleName}" }
        }
    }.cancellable("p2p-upgrade-$id", cancelInFlight = true)
}

private suspend fun pairWithNotFoundRetries(
    p2p: P2pClient,
    clock: Clock,
    code: String,
    relays: List<String>,
): EnrolledServer {
    val deviceName = P2pClient.defaultDeviceName()
    var attempt = 0
    while (true) {
        try {
            return p2p.pair(code, relays, deviceName)
        } catch (e: P2pError.NotFound) {
            val delay = NOT_FOUND_RETRY_DELAYS.getOrNull(attempt) ?: throw e
            attempt += 1
            clock.sleep(delay)
        }
    }
}

internal fun applyP2pUpgrade(
    state: AppFeature.State,
    action: AppFeature.Action.P2pUpgradeSucceeded,
): Reduced<AppFeature.State, AppFeature.Action> {
    val existing = state.savedServers.value.firstOrNull { it.persistenceID == action.persistenceID }
        ?: state.savedServer.value?.takeIf { it.persistenceID == action.persistenceID }
        ?: return Reduced(state)
    if (existing.directHTTP) return Reduced(state)

    fun OpenCodeServer.upgraded() = copy(
        p2pServerPub = action.serverPub,
        p2pRelays = action.relays,
        p2pDeviceID = action.deviceID,
    )

    val upgraded = existing.upgraded()
    if (state.savedServers.value.any { it.persistenceID == action.persistenceID }) {
        state.savedServers.update { list ->
            list.map { if (it.persistenceID == action.persistenceID) it.upgraded() else it }
        }
    }
    if (state.savedServer.value?.persistenceID == action.persistenceID) {
        state.savedServer.set(state.savedServer.value!!.upgraded())
    }
    val home = state.home
    val next = if (home != null && home.server.persistenceID == action.persistenceID) {
        state.copy(home = home.copy(connection = home.connection.copy(server = home.server.upgraded())))
    } else {
        state
    }
    dependency(P2pClient).register(upgraded)
    dependency(ServerLinkClient).adopt(upgraded.at("p2p://${action.serverPub}"))
    AppLog.network.info { "P2P auto-upgrade adopted" }
    return Reduced(next)
}
