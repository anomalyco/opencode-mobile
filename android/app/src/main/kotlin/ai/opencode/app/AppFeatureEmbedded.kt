package ai.opencode.app

import ai.opencode.app.embedded.EmbeddedAvailability
import ai.opencode.app.embedded.EmbeddedServerClient
import ai.opencode.app.embedded.EmbeddedServerGate
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.core.sharing.SharedKeys
import ai.opencode.core.sharing.shared
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.cancellable
import ai.opencode.core.strings.localized
import ai.opencode.feature.drawer.ServerSwitchNote
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.ShenEmbeddedServer
import ai.opencode.server.isShenEmbedded

// SHΞN embedded server: an extra way to connect, never a replacement. External servers
// (Termux/PC), their pairing and the saved list behave exactly as upstream; the embedded
// server is not saved (per-boot port/password) and only auto-connects when it was the last
// choice, or on a first run with no saved server. An upgrader with a saved external server
// keeps landing on it until they pick "This phone" themselves.

internal fun embeddedAvailability(): EmbeddedAvailability =
    EmbeddedServerGate.availability(dependency(EmbeddedServerClient))

/** Tells the drawer whether to offer "This phone" in the server menu. */
internal fun publishEmbeddedAvailability() {
    val available = embeddedAvailability() == EmbeddedAvailability.Available
    val flag = shared(SharedKeys.shenEmbeddedAvailable)
    if (flag.value != available) flag.set(available)
}

internal fun shenServerMode(): String = shared(SharedKeys.shenServerMode).value

internal fun setShenServerMode(mode: String) {
    val sharedMode = shared(SharedKeys.shenServerMode)
    if (sharedMode.value != mode) sharedMode.set(mode)
}

/**
 * Starts the embedded server, then connects to the loopback endpoint it reports
 * (`OpenCodeServer("http://127.0.0.1:<port>", "opencode", <per-boot password>)`, Basic auth,
 * no pairing). [keepingHome]/[switchesBack] mirror a drawer server switch: a failure goes
 * back to the Home it left instead of stranding the user.
 */
internal fun AppFeature.connectEmbedded(
    state: AppFeature.State,
    keepingHome: Boolean = false,
    switchesBack: Boolean = false,
): Reduced<AppFeature.State, AppFeature.Action> {
    if (state.embeddedStarting) return Reduced(state)
    val client = dependency(EmbeddedServerClient)
    var next = state.copy(embeddedStarting = true, embeddedError = null)
    // The drawer title shows the switch while the server starts (extraction can take a while).
    if (keepingHome) next = next.copy(home = next.home?.copy(switchingTo = ShenEmbeddedServer.placeholder))
    return Reduced(
        next,
        Effect.run<AppFeature.Action> { send ->
            send(
                AppFeature.Action.EmbeddedStarted(
                    result = client.start(),
                    keepingHome = keepingHome,
                    switchesBack = switchesBack,
                ),
            )
        }.cancellable(AppFeature.CancelID.EmbeddedStart, cancelInFlight = true),
    )
}

internal fun AppFeature.embeddedStarted(
    state: AppFeature.State,
    action: AppFeature.Action.EmbeddedStarted,
): Reduced<AppFeature.State, AppFeature.Action> {
    val server = action.result.getOrElse { error ->
        AppLog.app.error { "Embedded server unavailable: ${error.message}" }
        val message = localized(
            R.string.app_shen_embedded_failed,
            error.message ?: localized(R.string.app_server_fallback_name),
        )
        val next = state.copy(embeddedStarting = false, embeddedError = message)
        return if (action.switchesBack && next.home != null) {
            switchBack(next, reason = ServerSwitchNote.Reason.Unreachable)
        } else {
            Reduced(next.copy(connection = AppFeature.State.Connection.Picking))
        }
    }
    setShenServerMode("local")
    val next = state.copy(
        embeddedStarting = false,
        embeddedError = null,
        isScanningPairingCode = false,
        isEditingServer = false,
        editingSavedServer = null,
        returnServer = if (action.keepingHome) state.homeServer ?: state.returnServer else state.returnServer,
    ).load(server)
    val connecting = connect(next, keepingHome = action.keepingHome, embedded = true)
    val attempt = connecting.state.connectionAttempt ?: return connecting
    return if (action.switchesBack) {
        Reduced(
            connecting.state.copy(connectionAttempt = attempt.copy(switchesBack = true)),
            connecting.effect,
        )
    } else {
        connecting
    }
}

/** A crash restart gave the embedded server a new port/password: reconnect Home to it. */
internal fun AppFeature.embeddedRestarted(
    state: AppFeature.State,
    server: OpenCodeServer,
): Reduced<AppFeature.State, AppFeature.Action> {
    val home = state.home ?: return Reduced(state)
    if (!home.server.isShenEmbedded || home.server.url == server.url) return Reduced(state)
    AppLog.app.notice { "Embedded server restarted; reconnecting" }
    return connect(state.load(server), embedded = true)
}

/** Drops cached snapshots of previous embedded boots (their ports are gone). */
internal fun pruneStaleEmbeddedCaches(state: AppFeature.State, current: OpenCodeServer) {
    val savedIDs = state.knownServers.map { it.persistenceID }.toSet()
    val stale = state.cachedHomeSnapshots.value.keys.filter { id ->
        id != current.persistenceID && id !in savedIDs &&
            (id.contains("127.0.0.1") || id.contains("localhost"))
    }
    if (stale.isNotEmpty()) {
        state.cachedHomeSnapshots.update { snapshots -> snapshots - stale.toSet() }
    }
}
