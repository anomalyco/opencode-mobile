package ai.opencode.app

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.cancellable
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.ServerLinkClient
import ai.opencode.server.p2p.P2pClient
import kotlinx.coroutines.CancellationException
import kotlin.time.Duration.Companion.seconds

internal fun maybeUpgradeServerToP2P(server: OpenCodeServer): Effect<AppFeature.Action> {
    if (server.directHTTP || server.hasP2P || server.isP2PURL) return Effect.none()
    val p2p = dependency(P2pClient)
    val id = server.persistenceID
    if (!p2p.isAvailable() || !p2p.shouldAttemptUpgrade(id)) return Effect.none()
    p2p.recordUpgradeInFlight(id)
    val client = dependency(OpenCodeClient)
    return Effect.run<AppFeature.Action> { send ->
        try {
            val info = client.serverInfo(server, 10.seconds)
            if (!info.p2pPairing || info.relays.isEmpty()) {
                p2p.recordUpgradeFailure(id)
                return@run
            }
            val publicKeyHex = OpenCodeServer.normalizeHex64(p2p.publicKeyHex())
            if (publicKeyHex == null) {
                p2p.recordUpgradeFailure(id)
                return@run
            }
            val registered = client.registerDeviceKey(
                server,
                publicKeyHex,
                P2pClient.defaultDeviceName(),
                "android",
            )
            val deviceID = registered.id.trim()
            val serverPub = OpenCodeServer.normalizeHex64(registered.serverPeerId)
            if (deviceID.isEmpty() || serverPub == null) {
                p2p.recordUpgradeFailure(id)
                return@run
            }
            val relays = registered.relays
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .distinct()
                .ifEmpty { info.relays }
            val p2pURL = "p2p://$serverPub"
            val probeTarget = server.copy(
                p2pServerPub = serverPub,
                p2pRelays = relays,
                p2pDeviceID = deviceID,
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
                    serverPub = serverPub,
                    relays = relays,
                    deviceID = deviceID,
                ),
            )
        } catch (e: CancellationException) {
            p2p.recordUpgradeCancelled(id)
            throw e
        } catch (e: Exception) {
            p2p.recordUpgradeFailure(id)
            AppLog.network.notice { "P2P auto-upgrade skipped: ${e::class.java.simpleName}" }
        }
    }.cancellable("p2p-upgrade-$id", cancelInFlight = true)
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
