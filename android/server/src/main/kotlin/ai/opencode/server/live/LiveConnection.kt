package ai.opencode.server.live

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.strings.localized
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeDeviceSelfKey
import ai.opencode.server.OpenCodePairingLink
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.OpenCodeServerInfo
import ai.opencode.server.R
import ai.opencode.server.ServerLinkStore
import ai.opencode.server.p2p.P2pClient
import ai.opencode.server.p2p.P2pError
import ai.opencode.server.p2p.PairStatus
import ai.opencode.server.retry.RequestIdempotency
import ai.opencode.server.retry.RetryPolicy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/**
 * Whether this address answers as this server. Probes race every address and the first verified
 * one wins; retrying a dead address would hold that choice up, so a probe is sent once. A
 * redirect (a captive portal), a page that isn't the V2 info, or a 401 (another server, or a
 * password that no longer works) doesn't count. With a password, the answer itself proves the
 * server holds it; without one, an address on someone else's network could be any OpenCode
 * server, so its own address list must include one of ours.
 */
internal suspend fun requestHealth(server: OpenCodeServer) {
    val timeout = when {
        server.isP2POnly -> ServerLinkStore.p2pOnlyProbeTimeout
        server.isP2PURL -> ServerLinkStore.p2pProbeTimeout
        else -> ServerLinkStore.probeTimeout
    }
    val info = request<ServerInfoPayload>(
        "/api/info", timeout = timeout, retry = RetryPolicy.once,
        followsRedirects = false, isConnectionProbe = true, server = server,
    )
    if (!info.identifies(server)) throw OpenCodeClientError("A different OpenCode server answered at this address.")
    OpenCodeReadCache.shared.storeServerVersion(info.version, server.persistenceID)
    OpenCodeReadCache.shared.storeTerminalSupport(info.capabilities?.persistentPty == true, server.persistenceID)
}

internal suspend fun requestServerInfo(server: OpenCodeServer, timeout: Duration = 10.seconds): OpenCodeServerInfo {
    val info = request<ServerInfoPayload>(
        "/api/info", timeout = timeout, retry = RetryPolicy.once,
        followsRedirects = false, isConnectionProbe = true, server = server,
    )
    val devices = info.experimental?.devices
    val relays = devices?.relays.orEmpty()
        .map { it.trim() }
        .filter { it.isNotEmpty() }
        .distinct()
    return OpenCodeServerInfo(
        version = info.version,
        hostname = info.hostname,
        p2pPairing = devices?.p2pPairing == true,
        relays = relays,
    )
}

internal suspend fun requestRegisterDeviceKey(
    server: OpenCodeServer,
    key: String,
    name: String?,
    platform: String,
): OpenCodeDeviceSelfKey {
    val payload = request<DataPayload<DeviceSelfKeyPayload>>(
        "/api/experimental/device/self/key",
        method = "PUT",
        body = encodedBody(
            DeviceSelfKeyBody(
                key = key,
                name = name?.trim()?.ifEmpty { null },
                platform = platform,
            ),
        ),
        timeout = 10.seconds,
        idempotency = RequestIdempotency.Idempotent,
        retry = RetryPolicy.once,
        followsRedirects = false,
        isConnectionProbe = true,
        server = server,
    ).data
    return OpenCodeDeviceSelfKey(
        id = payload.id,
        serverPub = payload.serverPub,
        serverPeerId = payload.serverPeerId,
        relays = payload.relays,
    )
}

internal suspend fun requestRedeemPairing(link: OpenCodePairingLink): OpenCodeServer {
    val candidates = link.redeemOrigins
    val p2pClient = dependency(P2pClient)
    if (!link.directHTTP && link.isPairToken && p2pClient.isAvailable()) {
        val enrolled = try {
            p2pClient.pair(link.code, link.relays, P2pClient.defaultDeviceName())
        } catch (error: P2pError) {
            if (candidates.isEmpty() || link.isLoopback || !error.allowsHttpFallback) {
                throw p2pPairingFailure(error)
            }
            null
        }
        if (enrolled != null) {
            val paired = OpenCodeServer(
                url = "p2p://${enrolled.serverPeerIdHex}",
                username = "opencode",
                password = "",
                name = link.name,
                reportedHostname = enrolled.serverName?.trim()?.ifEmpty { null },
                p2pPeerId = enrolled.serverPeerIdHex,
                p2pRelays = enrolled.relayURLs,
                p2pDeviceID = enrolled.deviceID,
            )
            p2pClient.register(paired)
            // The single-use pairing code is already spent; keep the enrolled server
            // even if this initial metadata probe fails.
            val info = try {
                request<ServerInfoPayload>(
                    "/api/info",
                    timeout = ServerLinkStore.p2pOnlyProbeTimeout,
                    retry = RetryPolicy.once,
                    followsRedirects = false,
                    isConnectionProbe = true,
                    server = paired,
                )
            } catch (_: OpenCodeClientError) {
                null
            }
            if (info != null) {
                OpenCodeReadCache.shared.storeServerVersion(info.version, paired.persistenceID)
                OpenCodeReadCache.shared.storeTerminalSupport(info.capabilities?.persistentPty == true, paired.persistenceID)
            }
            val hostname = paired.reportedHostname
                ?: info?.hostname?.let { OpenCodeServer.displayName(fromHostname = it) }
            return paired.copy(reportedHostname = hostname)
        }
    }
    if (candidates.isEmpty()) {
        throw OpenCodeClientError(localized(R.string.server_error_p2p_unavailable))
    }
    // Which address the phone can reach depends on its network, so every listed one is
    // tried at once. The code is single-use: at most one redemption succeeds.
    val outcome: Result<OpenCodeServer> = coroutineScope {
        val results = Channel<Result<OpenCodeServer>>(Channel.UNLIMITED)
        for (origin in candidates) {
            launch {
                // The connect route is unauthenticated; the single-use code is the credential.
                val anonymous = OpenCodeServer(url = origin, username = "opencode", password = "")
                val result = try {
                    // The server spends the code as the request arrives, so giving up early leaves
                    // only a used code. A GET, but it spends the code: never sent twice, never redirected.
                    val response = perform(
                        "/auth/connect/${link.code}", timeout = 15.seconds, idempotency = RequestIdempotency.Unsafe,
                        retry = RetryPolicy.once, followsRedirects = false, isConnectionProbe = true, server = anonymous,
                    )
                    val session = decoded(response.data, decode = PairingSessionPayload::decode)
                    Result.success(
                        OpenCodeServer(
                            url = origin,
                            username = "opencode",
                            password = session.token,
                            name = link.name ?: session.deviceName,
                            directHTTP = link.directHTTP,
                        ),
                    )
                } catch (error: OpenCodeClientError) {
                    Result.failure(error)
                }
                results.send(result)
            }
        }
        val failures = mutableListOf<OpenCodeClientError>()
        repeat(candidates.size) {
            val result = results.receive()
            if (result.isSuccess) {
                coroutineContext.cancelChildren()
                return@coroutineScope result
            }
            failures += result.exceptionOrNull() as OpenCodeClientError
        }
        Result.failure(pairingFailure(failures))
    }
    val server = outcome.getOrElse { throw it }
    // Other reachable addresses (LAN, tailnet) let the phone reconnect when it changes
    // networks. The server's own list is optional: an older server without it still pairs.
    val info = try { request<InfoPayload>("/api/info", server = server) } catch (_: OpenCodeClientError) { null }
    val reported = info?.urls ?: emptyList()
    val preferred = usableAddresses(candidates)
    val alternates = usableAddresses(candidates + reported).filter { it != server.url }
    // The machine's own name, for an unnamed server; a name the link or user gave still wins.
    val hostname = info?.hostname?.let { OpenCodeServer.displayName(fromHostname = it) }
    return server.copy(alternateURLs = alternates, preferredURLs = preferred, reportedHostname = hostname)
}

private fun p2pPairingFailure(error: P2pError): OpenCodeClientError = when (error) {
    P2pError.NotFound -> OpenCodeClientError(localized(R.string.server_error_pairing_expired), statusCode = 401)
    is P2pError.CodeUnavailable -> when (error.status) {
        PairStatus.Used, PairStatus.Closed -> OpenCodeClientError(localized(R.string.server_error_pairing_expired), statusCode = 401)
        PairStatus.Open -> OpenCodeClientError(localized(R.string.server_error_p2p_pair_failed))
    }
    is P2pError.LibraryUnavailable, is P2pError.AbiMismatch ->
        OpenCodeClientError(localized(R.string.server_error_p2p_unavailable))
    is P2pError.RelayUnavailable ->
        OpenCodeClientError(localized(R.string.server_error_p2p_relay_unavailable))
    is P2pError.InvalidCode ->
        OpenCodeClientError(localized(R.string.server_error_p2p_pair_failed), statusCode = 400)
    else ->
        OpenCodeClientError(localized(R.string.server_error_p2p_pair_failed))
}

/** Addresses without a trailing slash, loopback or anything that isn't an HTTP(S) address, deduplicated. */
private fun usableAddresses(addresses: List<String>): List<String> {
    val seen = hashSetOf<String>()
    val usable = mutableListOf<String>()
    for (address in addresses) {
        val trimmed = address.trim('/')
        if (OpenCodeServer.isLoopback(trimmed)) continue
        if (OpenCodeServer(url = trimmed, username = "", password = "").endpoint("/") == null) continue
        if (seen.add(trimmed)) usable += trimmed
    }
    return usable
}

/** The most telling reason no address redeemed the code: a server that answered beats one that couldn't be reached. */
private fun pairingFailure(failures: List<OpenCodeClientError>): OpenCodeClientError {
    val details = failures.flatMap { it.connectionFailures }
    if (failures.any { it.statusCode == 401 }) {
        return OpenCodeClientError(
            localized(R.string.server_error_pairing_expired),
            statusCode = 401, connectionFailures = details,
        )
    }
    if (failures.any { it.statusCode == 404 }) {
        return OpenCodeClientError(
            localized(R.string.server_error_pairing_unsupported),
            statusCode = 404, connectionFailures = details,
        )
    }
    val failure = failures.lastOrNull() ?: OpenCodeClientError(OpenCodeClientError.UNREACHABLE_MESSAGE)
    return failure.copy(connectionFailures = details)
}

@Serializable
private data class PushRegisterBody(
    val callbackURL: String,
    val expiresAt: Long,
    val publicKey: String,
    val platform: String,
    val name: String,
    val settings: Settings,
) {
    @Serializable
    data class Settings(val default: String)
}

@Serializable
private data class PushRegisterReply(val data: Data) {
    @Serializable
    data class Data(val publicKey: String)
}

internal suspend fun requestRegisterPushDevice(
    server: OpenCodeServer,
    deviceID: String,
    callbackURL: String,
    expiresAt: Long,
    publicKey: String,
    name: String,
    level: String,
): String {
    val reply = request<PushRegisterReply>(
        "/api/experimental/push/device/$deviceID",
        method = "PUT",
        body = encodedBody(PushRegisterBody(callbackURL, expiresAt, publicKey, "android", name, PushRegisterBody.Settings(level))),
        timeout = 3.seconds,
        retry = RetryPolicy.once,
        followsRedirects = false,
        server = server,
    )
    return reply.data.publicKey
}

internal suspend fun requestRemovePushDevice(server: OpenCodeServer, deviceID: String) {
    perform(
        "/api/experimental/push/device/$deviceID",
        method = "DELETE",
        timeout = 3.seconds,
        retry = RetryPolicy.once,
        followsRedirects = false,
        server = server,
    )
}

internal suspend fun requestOffersPush(server: OpenCodeServer): Boolean = try {
    perform("/api/experimental/push", timeout = 3.seconds, retry = RetryPolicy.once, followsRedirects = false, server = server)
    true
} catch (error: OpenCodeClientError) {
    if (error.statusCode != 404) throw error
    false
}

@Serializable
private data class PushBell(val level: String)

@Serializable
private data class PushInfoReply(val data: Data) {
    @Serializable
    data class Data(val devices: List<Device>)

    @Serializable
    data class Device(val id: String, val sessions: Map<String, PushBell>)
}

internal suspend fun requestMutedPushSessions(server: OpenCodeServer, deviceID: String): Set<String>? {
    val reply = request<PushInfoReply>("/api/experimental/push", timeout = 3.seconds, retry = RetryPolicy.once, followsRedirects = false, server = server)
    val device = reply.data.devices.firstOrNull { it.id == deviceID } ?: return null
    return device.sessions.filterValues { it.level == "none" }.keys
}

internal suspend fun requestSetPushSessionMuted(server: OpenCodeServer, deviceID: String, sessionID: String, muted: Boolean) {
    perform(
        "/api/experimental/push/device/$deviceID/session/$sessionID",
        method = if (muted) "PUT" else "DELETE",
        body = if (muted) encodedBody(PushBell("none")) else null,
        timeout = 3.seconds,
        retry = RetryPolicy.once,
        followsRedirects = false,
        server = server,
    )
}

@Serializable
private data class DefaultDirectoryPayload(val directory: String)

internal suspend fun requestDefaultDirectory(server: OpenCodeServer): String? = try {
    // No location: the server answers with the folder it was started in.
    request<DefaultDirectoryPayload>("/api/location", timeout = LOCATION_BOOT_TIMEOUT, retry = RetryPolicy.once, server = server).directory.ifEmpty { null }
} catch (error: CancellationException) {
    throw error
} catch (error: Exception) {
    null
}
