package ai.opencode.server

import ai.opencode.core.dependencies.AppContext
import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.strings.localized
import ai.opencode.core.ui.ThisDevice
import ai.opencode.server.retry.NetworkRetry
import ai.opencode.server.retry.RetryPolicy
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.net.ConnectException
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NoRouteToHostException
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

/**
 * The phone's network as the connection doctor sees it: read from ConnectivityManager, no packets
 * sent. Display/share only; never log its addresses.
 */
data class DeviceNetworkStatus(
    val isOffline: Boolean,
    val isWiFi: Boolean,
    val isCellular: Boolean,
    /** A VPN is up (Tailscale or another). */
    val hasTunnel: Boolean,
    val wifiIPv4: String? = null,
    val wifiPrefixLength: Int? = null,
    /** The tunnel's Tailscale address (100.64.0.0/10), when the VPN is Tailscale. */
    val tailnetIPv4: String? = null,
) {
    val summary: String
        get() {
            if (isOffline) return localized(R.string.server_doctor_network_offline)
            val parts = mutableListOf<String>()
            if (isWiFi) {
                parts += wifiIPv4?.let { localized(R.string.server_doctor_network_wifi_address, it) } ?: localized(R.string.server_doctor_network_wifi)
            } else if (isCellular) {
                parts += localized(R.string.server_doctor_network_mobile_data)
            } else {
                parts += localized(R.string.server_doctor_network_connected)
            }
            if (tailnetIPv4 != null) {
                parts += localized(R.string.server_doctor_network_tailscale, tailnetIPv4)
            } else if (hasTunnel) {
                parts += localized(R.string.server_doctor_network_vpn)
            }
            return parts.joinToString(" · ")
        }

    /** Whether [address] is on this phone's Wi-Fi subnet; null when either isn't an IPv4 address. */
    fun isOnSameWiFiSubnet(address: String): Boolean? {
        val local = wifiIPv4?.let(::ipv4) ?: return null
        val prefix = wifiPrefixLength ?: return null
        val target = ipv4(address) ?: return null
        if (prefix !in 1..32) return null
        val mask = (0xFFFFFFFFL shl (32 - prefix)) and 0xFFFFFFFFL
        return (local and mask) == (target and mask)
    }

    private fun ipv4(text: String): Long? {
        val kind = HostAddress.of(text)?.kind as? HostAddress.Kind.IPv4 ?: return null
        var value = 0L
        for (byte in kind.bytes) value = (value shl 8) or byte.toLong()
        return value
    }
}

/** What the doctor learned about one of the server's addresses. */
data class CandidateProbe(
    val endpoint: String,
    val host: String,
    val port: Int,
    val route: ConnectionRoute,
    val isIPAddress: Boolean,
    val isTailnetName: Boolean,
    val dnsAddresses: List<String>,
    val hasTailnetDNSMismatch: Boolean = false,
    val tcp: Tcp = Tcp.notTested,
    val tcpMilliseconds: Int? = null,
    val http: Http? = null,
    val httpStatus: Int? = null,
    val serverVersion: String? = null,
    val redirectHost: String? = null,
) {
    enum class Tcp { notTested, connected, refused, unreachable, timedOut, dnsFailed, failed }

    enum class Http { ok, authRequired, notFound, redirected, tlsError, httpError, networkError }
}

/** Why connecting failed, in plain words, with the checks behind it and one fix. */
data class ConnectionDiagnosis(
    val cause: Cause,
    val headline: String,
    val explanation: String,
    val advice: String,
    /** A command to run on the computer, shown copyable. */
    val command: String?,
    val action: Action,
    val checks: List<Check>,
    val isActiveTestResult: Boolean,
    val device: DeviceNetworkStatus,
) {
    enum class CheckStatus { pass, warn, fail }

    data class Check(val title: String, val detail: String, val status: CheckStatus)

    enum class Action { runActiveTest, scanNewQR, retry, editServer }

    enum class Cause {
        deviceOffline,
        pairingCodeExpired,
        serverOutdated,
        loopbackAddress,
        proxyOrCaptivePortal,
        tlsUntrusted,
        serverError,
        authRejected,
        cellularVsLAN,
        differentWiFiSubnet,
        tailscaleDNSMismatch,
        tailscaleInactive,
        dnsFailed,
        portNotListening,
        serverReachableNow,
        unreachableNeedsTest,
        firewallOrAsleep,
        unknown,
    }

    /** For the copied error report. */
    val reportText: String
        get() {
            val lines = mutableListOf("Diagnosis: $headline (${cause.name})", explanation)
            for (check in checks) {
                val tag = when (check.status) {
                    CheckStatus.pass -> "OK"
                    CheckStatus.warn -> "WARN"
                    CheckStatus.fail -> "FAIL"
                }
                lines += "  [$tag] ${check.title}: ${check.detail}"
            }
            return lines.joinToString("\n")
        }
}

data class ConnectionDoctorInput(
    val isPairing: Boolean,
    val candidateURLs: List<String>,
    val errorMessage: String,
    val priorDetails: List<ConnectionFailureDetail> = emptyList(),
    /** Its saved password and headers go on the test's `/api/info` request. */
    val server: OpenCodeServer? = null,
)

/**
 * Explains a failed connection. [instantDiagnose] reads only the phone's network and the errors
 * already caught; [runActiveTest] is the opt-in test: DNS, a TCP connect, then `GET /api/info`.
 */
class ConnectionDoctor(
    val deviceStatus: () -> DeviceNetworkStatus,
    /** Probes one address; null when it isn't an http(s) address. */
    val probe: suspend (endpoint: String, server: OpenCodeServer?) -> CandidateProbe?,
) {
    fun instantDiagnose(input: ConnectionDoctorInput): ConnectionDiagnosis =
        ConnectionDoctorEngine.classify(input, deviceStatus(), ConnectionDoctorEngine.passiveProbes(input), isActiveTest = false)

    suspend fun runActiveTest(input: ConnectionDoctorInput): ConnectionDiagnosis {
        val device = deviceStatus()
        val targets = ConnectionDoctorEngine.uniqueEndpoints(input).take(4)
        val probes = coroutineScope {
            targets.map { target -> async { probe(target, input.server) } }.awaitAll()
        }.filterNotNull()
        return ConnectionDoctorEngine.classify(input, device, probes, isActiveTest = true)
    }

    companion object Key : DependencyKey<ConnectionDoctor> {
        override val liveValue: ConnectionDoctor by lazy {
            ConnectionDoctor(deviceStatus = ::liveDeviceStatus, probe = ConnectionDoctorEngine::activeProbe)
        }

        /** On Wi-Fi at 192.168.1.50/24; the test re-reads the errors it was given. */
        override val testValue: ConnectionDoctor = ConnectionDoctor(
            deviceStatus = { DeviceNetworkStatus(isOffline = false, isWiFi = true, isCellular = false, hasTunnel = false, wifiIPv4 = "192.168.1.50", wifiPrefixLength = 24) },
            probe = { endpoint, _ -> ConnectionDoctorEngine.passiveProbe(endpoint, null) },
        )

        private fun liveDeviceStatus(): DeviceNetworkStatus {
            val manager = runCatching { dependency(AppContext).getSystemService(ConnectivityManager::class.java) }.getOrNull()
                ?: return DeviceNetworkStatus(isOffline = false, isWiFi = false, isCellular = false, hasTunnel = false)
            val active = manager.activeNetwork
            val activeCapabilities = active?.let { manager.getNetworkCapabilities(it) }
            var wifiIPv4: String? = null
            var wifiPrefixLength: Int? = null
            var tailnetIPv4: String? = null
            var hasTunnel = false
            var hasWiFi = false
            var hasCellular = false
            @Suppress("DEPRECATION")
            for (network in manager.allNetworks) {
                val capabilities = manager.getNetworkCapabilities(network) ?: continue
                val properties = manager.getLinkProperties(network) ?: continue
                val ipv4 = properties.linkAddresses.firstOrNull { it.address is Inet4Address }
                if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                    hasTunnel = true
                    for (link in properties.linkAddresses) {
                        val address = link.address.hostAddress ?: continue
                        if (link.address is Inet4Address && ConnectionFailureDetail.isTailnetAddress(address)) tailnetIPv4 = address
                    }
                } else if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    hasWiFi = true
                    if (ipv4 != null) {
                        wifiIPv4 = ipv4.address.hostAddress
                        wifiPrefixLength = ipv4.prefixLength
                    }
                } else if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) {
                    hasCellular = true
                }
            }
            // Behind a VPN the active network is the tunnel, so the phone's own link is the one under it.
            var isWiFi = activeCapabilities?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
            var isCellular = activeCapabilities?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true
            if (activeCapabilities?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true && !isWiFi && !isCellular) {
                isWiFi = hasWiFi
                isCellular = !hasWiFi && hasCellular
            }
            return DeviceNetworkStatus(
                isOffline = activeCapabilities == null,
                isWiFi = isWiFi,
                isCellular = isCellular && !isWiFi,
                hasTunnel = hasTunnel,
                wifiIPv4 = if (isWiFi) wifiIPv4 else null,
                wifiPrefixLength = if (isWiFi) wifiPrefixLength else null,
                tailnetIPv4 = tailnetIPv4,
            )
        }
    }
}

object ConnectionDoctorEngine {
    /** `opencode pair --remote`: a link that works from any network. */
    const val PAIR_REMOTE_COMMAND = "opencode pair --remote"
    const val INSTALL_COMMAND = "curl -fsSL https://opencode.ai/v2/install | bash"

    private const val TCP_TIMEOUT_MS = 2500
    private const val HTTP_TIMEOUT_MS = 3500L

    private val json = Json { ignoreUnknownKeys = true }

    private val tlsCodes = setOf(
        UrlErrorCode.SECURE_CONNECTION_FAILED,
        UrlErrorCode.SERVER_CERTIFICATE_HAS_BAD_DATE,
        UrlErrorCode.SERVER_CERTIFICATE_UNTRUSTED,
        UrlErrorCode.SERVER_CERTIFICATE_HAS_UNKNOWN_ROOT,
        UrlErrorCode.SERVER_CERTIFICATE_NOT_YET_VALID,
    )

    /** Every address once, the server's first, then those the failure tried. */
    fun uniqueEndpoints(input: ConnectionDoctorInput): List<String> {
        val seen = mutableSetOf<String>()
        val out = mutableListOf<String>()
        for (raw in input.candidateURLs + input.priorDetails.map { it.endpoint }) {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) continue
            val key = parseEndpoint(trimmed)?.endpoint ?: trimmed.lowercase()
            if (!seen.add(key)) continue
            out += trimmed
        }
        return out
    }

    private data class Endpoint(val endpoint: String, val host: String, val port: Int)

    private fun parseEndpoint(raw: String): Endpoint? {
        val normalized = if (raw.contains("://")) raw else "http://$raw"
        val url = normalized.toHttpUrlOrNull() ?: return null
        val host = url.host
        val shown = if (host.contains(":") && !host.startsWith("[")) "[$host]" else host
        return Endpoint("${url.scheme}://$shown:${url.port}", host, url.port)
    }

    private fun isTailnetName(host: String): Boolean = host.lowercase().trim('.').endsWith(".ts.net")

    /** One address as the errors already caught describe it: no packets. */
    fun passiveProbe(raw: String, prior: ConnectionFailureDetail?): CandidateProbe? {
        val parsed = parseEndpoint(raw) ?: return null
        val isIP = HostAddress.of(parsed.host)?.isIP == true
        var http: CandidateProbe.Http? = null
        val status = prior?.statusCode
        val code = prior?.urlErrorCode
        if (status != null) {
            http = httpState(status)
        } else if (code != null && code in tlsCodes) {
            http = CandidateProbe.Http.tlsError
        }
        val tcp = when (code) {
            UrlErrorCode.CANNOT_FIND_HOST, UrlErrorCode.DNS_LOOKUP_FAILED -> CandidateProbe.Tcp.dnsFailed
            UrlErrorCode.TIMED_OUT -> CandidateProbe.Tcp.timedOut
            else -> CandidateProbe.Tcp.notTested
        }
        return CandidateProbe(
            endpoint = parsed.endpoint,
            host = parsed.host,
            port = parsed.port,
            route = ConnectionRoute.of(parsed.endpoint),
            isIPAddress = isIP,
            isTailnetName = isTailnetName(parsed.host),
            dnsAddresses = prior?.addresses ?: if (isIP) listOf(parsed.host) else emptyList(),
            hasTailnetDNSMismatch = prior?.hasTailnetDNSMismatch ?: false,
            tcp = tcp,
            http = http,
            httpStatus = status,
        )
    }

    fun passiveProbes(input: ConnectionDoctorInput): List<CandidateProbe> {
        val byEndpoint = mutableMapOf<String, ConnectionFailureDetail>()
        for (detail in input.priorDetails) {
            val key = parseEndpoint(detail.endpoint)?.endpoint ?: detail.endpoint.lowercase()
            if (key !in byEndpoint) byEndpoint[key] = detail
        }
        val probes = mutableListOf<CandidateProbe>()
        for (raw in uniqueEndpoints(input)) {
            val key = parseEndpoint(raw)?.endpoint ?: continue
            passiveProbe(raw, byEndpoint[key])?.let { probes += it }
        }
        return probes
    }

    private fun httpState(status: Int): CandidateProbe.Http = when (status) {
        in 200 until 300 -> CandidateProbe.Http.ok
        in 300 until 400 -> CandidateProbe.Http.redirected
        401, 403 -> CandidateProbe.Http.authRequired
        404 -> CandidateProbe.Http.notFound
        else -> CandidateProbe.Http.httpError
    }

    /** DNS, then a TCP connect, then `GET /api/info` when the port answered. */
    suspend fun activeProbe(raw: String, server: OpenCodeServer?): CandidateProbe? {
        val parsed = parseEndpoint(raw) ?: return null
        val isIP = HostAddress.of(parsed.host)?.isIP == true
        val tailnetName = isTailnetName(parsed.host)
        val addresses = if (isIP) listOf(parsed.host) else ConnectionFailureDetail.resolve(parsed.host)
        val mismatch = tailnetName && addresses.isNotEmpty() && addresses.none(ConnectionFailureDetail::isTailnetAddress)
        var probe = CandidateProbe(
            endpoint = parsed.endpoint,
            host = parsed.host,
            port = parsed.port,
            route = ConnectionRoute.of(parsed.endpoint),
            isIPAddress = isIP,
            isTailnetName = tailnetName,
            dnsAddresses = addresses,
            hasTailnetDNSMismatch = mismatch,
        )
        if (addresses.isEmpty()) return probe.copy(tcp = CandidateProbe.Tcp.dnsFailed)
        val (tcp, milliseconds) = probeTCP(addresses.first(), parsed.port)
        probe = probe.copy(tcp = tcp, tcpMilliseconds = milliseconds)
        if (tcp != CandidateProbe.Tcp.connected) return probe
        val answer = probeHTTP(parsed.endpoint, server)
        return probe.copy(http = answer.state, httpStatus = answer.status, serverVersion = answer.version, redirectHost = answer.redirectHost)
    }

    private suspend fun probeTCP(address: String, port: Int): Pair<CandidateProbe.Tcp, Int?> = withContext(Dispatchers.IO) {
        val start = System.nanoTime()
        try {
            Socket().use { socket -> socket.connect(InetSocketAddress(address.trim('[', ']'), port), TCP_TIMEOUT_MS) }
            CandidateProbe.Tcp.connected to maxOf(1, ((System.nanoTime() - start) / 1_000_000).toInt())
        } catch (error: SocketTimeoutException) {
            CandidateProbe.Tcp.timedOut to null
        } catch (error: NoRouteToHostException) {
            CandidateProbe.Tcp.unreachable to null
        } catch (error: ConnectException) {
            val message = error.message.orEmpty()
            val state = when {
                message.contains("ECONNREFUSED") || message.contains("refused", ignoreCase = true) -> CandidateProbe.Tcp.refused
                message.contains("EHOSTUNREACH") || message.contains("ENETUNREACH") -> CandidateProbe.Tcp.unreachable
                message.contains("ETIMEDOUT") -> CandidateProbe.Tcp.timedOut
                else -> CandidateProbe.Tcp.failed
            }
            state to null
        } catch (error: Exception) {
            CandidateProbe.Tcp.failed to null
        }
    }

    data class HttpAnswer(val state: CandidateProbe.Http, val status: Int? = null, val version: String? = null, val redirectHost: String? = null)

    /** `GET /api/info` with the server's saved password and headers. */
    fun httpProbeRequest(endpoint: String, server: OpenCodeServer?): Request? {
        val url = "$endpoint/api/info".toHttpUrlOrNull() ?: return null
        val builder = Request.Builder().url(url).header("Accept", "application/json")
        return (server?.authorize(builder) ?: builder).build()
    }

    /** An answer's status as the test reads it. */
    fun httpAnswer(status: Int, location: String?, body: String): HttpAnswer {
        val state = httpState(status)
        return when (state) {
            CandidateProbe.Http.ok -> {
                val version = runCatching { json.parseToJsonElement(body).jsonObject["version"]?.jsonPrimitive?.contentOrNull }.getOrNull()
                HttpAnswer(state, status, version = version)
            }
            CandidateProbe.Http.redirected -> HttpAnswer(state, status, redirectHost = location?.let { it.toHttpUrlOrNull()?.host ?: it })
            else -> HttpAnswer(state, status)
        }
    }

    private suspend fun probeHTTP(endpoint: String, server: OpenCodeServer?): HttpAnswer {
        val request = httpProbeRequest(endpoint, server) ?: return HttpAnswer(CandidateProbe.Http.networkError)
        val client = dependency(OpenCodeTransport).request.newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .callTimeout(HTTP_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .build()
        return try {
            NetworkRetry.policy.withValue(RetryPolicy.once) {
                suspendCancellableCoroutine { continuation ->
                    val call = client.newCall(request)
                    continuation.invokeOnCancellation { call.cancel() }
                    call.enqueue(object : Callback {
                        override fun onFailure(call: Call, e: IOException) {
                            if (continuation.isActive) continuation.resume(failureAnswer(e))
                        }

                        override fun onResponse(call: Call, response: Response) {
                            val answer = try {
                                response.use { httpAnswer(it.code, it.header("Location"), it.body.string()) }
                            } catch (error: IOException) {
                                failureAnswer(error)
                            }
                            if (continuation.isActive) continuation.resume(answer)
                        }
                    })
                }
            }
        } catch (error: IOException) {
            failureAnswer(error)
        }
    }

    private fun failureAnswer(error: Throwable): HttpAnswer {
        val code = UrlErrorCode.fromThrowable(error)
        return HttpAnswer(if (code != null && code in tlsCodes) CandidateProbe.Http.tlsError else CandidateProbe.Http.networkError)
    }

    fun classify(
        input: ConnectionDoctorInput,
        device: DeviceNetworkStatus,
        probes: List<CandidateProbe>,
        isActiveTest: Boolean,
    ): ConnectionDiagnosis {
        val isPairing = input.isPairing
        val priorStatuses = input.priorDetails.mapNotNull { it.statusCode }.toSet()
        val primary = probes.firstOrNull { it.tcp == CandidateProbe.Tcp.connected } ?: probes.firstOrNull()
        val onlyLAN = probes.isNotEmpty() && probes.all { it.route == ConnectionRoute.LocalNetwork }
        val hasTailscale = probes.any { it.route == ConnectionRoute.Tailscale || it.isTailnetName }
        val hasSavedAuth = input.server?.let { it.password.isNotEmpty() || it.headers.isNotEmpty() } ?: false
        val theServer = localized(R.string.server_doctor_the_server)
        val primaryHost = primary?.host ?: theServer

        fun make(
            cause: ConnectionDiagnosis.Cause,
            headline: String,
            explanation: String,
            advice: String,
            command: String? = null,
            action: ConnectionDiagnosis.Action,
        ) = ConnectionDiagnosis(
            cause = cause,
            headline = headline,
            explanation = explanation,
            advice = advice,
            command = command,
            action = action,
            checks = buildChecks(cause, device, primary, isPairing, priorStatuses),
            isActiveTestResult = isActiveTest,
            device = device,
        )

        val retryOrScan = if (isPairing) ConnectionDiagnosis.Action.scanNewQR else ConnectionDiagnosis.Action.retry

        if (device.isOffline) {
            return make(
                ConnectionDiagnosis.Cause.deviceOffline,
                localized(R.string.server_doctor_offline_headline),
                localized(R.string.server_doctor_offline_explanation),
                localized(R.string.server_doctor_offline_advice),
                action = ConnectionDiagnosis.Action.retry,
            )
        }
        if (isPairing && (401 in priorStatuses || input.errorMessage.lowercase().contains("expired"))) {
            val explanation = if (primary?.tcp == CandidateProbe.Tcp.connected) {
                localized(R.string.server_doctor_pairing_expired_reachable, primary.endpoint)
            } else {
                localized(R.string.server_doctor_pairing_expired_explanation)
            }
            return make(
                ConnectionDiagnosis.Cause.pairingCodeExpired,
                localized(R.string.server_doctor_pairing_expired_headline),
                explanation,
                localized(R.string.server_doctor_pairing_expired_advice),
                PAIR_REMOTE_COMMAND,
                ConnectionDiagnosis.Action.scanNewQR,
            )
        }
        if (404 in priorStatuses || probes.any { it.http == CandidateProbe.Http.notFound }) {
            return make(
                ConnectionDiagnosis.Cause.serverOutdated,
                localized(R.string.server_doctor_outdated_headline),
                localized(R.string.server_doctor_outdated_explanation, primary?.endpoint ?: theServer),
                localized(R.string.server_doctor_outdated_advice),
                INSTALL_COMMAND,
                ConnectionDiagnosis.Action.scanNewQR,
            )
        }
        if (probes.isNotEmpty() && probes.all { it.route == ConnectionRoute.Loopback }) {
            return make(
                ConnectionDiagnosis.Cause.loopbackAddress,
                localized(R.string.server_doctor_loopback_headline),
                localized(R.string.server_doctor_loopback_explanation),
                localized(R.string.server_doctor_loopback_advice),
                PAIR_REMOTE_COMMAND,
                ConnectionDiagnosis.Action.scanNewQR,
            )
        }
        probes.firstOrNull { it.http == CandidateProbe.Http.redirected }?.let { redirect ->
            return make(
                ConnectionDiagnosis.Cause.proxyOrCaptivePortal,
                localized(R.string.server_doctor_redirect_headline),
                localized(R.string.server_doctor_redirect_explanation, redirect.endpoint, redirect.redirectHost ?: localized(R.string.server_doctor_redirect_another_page)),
                localized(R.string.server_doctor_redirect_advice),
                action = ConnectionDiagnosis.Action.editServer,
            )
        }
        probes.firstOrNull { it.http == CandidateProbe.Http.tlsError }?.let { tls ->
            return make(
                ConnectionDiagnosis.Cause.tlsUntrusted,
                localized(R.string.server_doctor_tls_headline),
                localized(R.string.server_doctor_tls_explanation, tls.host),
                localized(R.string.server_doctor_tls_advice),
                PAIR_REMOTE_COMMAND,
                ConnectionDiagnosis.Action.editServer,
            )
        }
        probes.firstOrNull { it.http == CandidateProbe.Http.httpError && (it.httpStatus ?: 0) >= 500 }?.let { error ->
            val status = error.httpStatus ?: 500
            return make(
                ConnectionDiagnosis.Cause.serverError,
                localized(R.string.server_doctor_server_error_headline, status),
                localized(R.string.server_doctor_server_error_explanation, error.host, status),
                localized(R.string.server_doctor_server_error_advice),
                action = ConnectionDiagnosis.Action.retry,
            )
        }
        val refusedAuth = 401 in priorStatuses || 403 in priorStatuses ||
            (hasSavedAuth && probes.any { it.http == CandidateProbe.Http.authRequired })
        if (!isPairing && refusedAuth) {
            return make(
                ConnectionDiagnosis.Cause.authRejected,
                localized(R.string.server_doctor_auth_headline),
                localized(R.string.server_doctor_auth_explanation, primaryHost),
                localized(R.string.server_doctor_auth_advice),
                action = ConnectionDiagnosis.Action.editServer,
            )
        }
        if (device.isCellular && onlyLAN) {
            return make(
                ConnectionDiagnosis.Cause.cellularVsLAN,
                localized(R.string.server_doctor_cellular_headline),
                localized(R.string.server_doctor_cellular_explanation, primaryHost),
                localized(R.string.server_doctor_cellular_advice),
                PAIR_REMOTE_COMMAND,
                ConnectionDiagnosis.Action.scanNewQR,
            )
        }
        if (device.isWiFi && onlyLAN && primary != null && device.isOnSameWiFiSubnet(primary.host) == false) {
            return make(
                ConnectionDiagnosis.Cause.differentWiFiSubnet,
                localized(R.string.server_doctor_subnet_headline),
                localized(R.string.server_doctor_subnet_explanation, device.wifiIPv4 ?: "", primary.host),
                localized(R.string.server_doctor_subnet_advice),
                PAIR_REMOTE_COMMAND,
                ConnectionDiagnosis.Action.scanNewQR,
            )
        }
        probes.firstOrNull { it.hasTailnetDNSMismatch }?.let { mismatch ->
            return make(
                ConnectionDiagnosis.Cause.tailscaleDNSMismatch,
                localized(R.string.server_doctor_tailscale_dns_headline),
                localized(R.string.server_doctor_tailscale_dns_explanation, mismatch.host, mismatch.dnsAddresses.joinToString(", ")),
                localized(R.string.server_doctor_tailscale_dns_advice),
                action = ConnectionDiagnosis.Action.retry,
            )
        }
        if (hasTailscale && !device.hasTunnel && probes.none { it.tcp == CandidateProbe.Tcp.connected }) {
            return make(
                ConnectionDiagnosis.Cause.tailscaleInactive,
                localized(R.string.server_doctor_tailscale_off_headline),
                localized(R.string.server_doctor_tailscale_off_explanation, primaryHost, ThisDevice.name),
                localized(R.string.server_doctor_tailscale_off_advice),
                action = ConnectionDiagnosis.Action.retry,
            )
        }
        if (probes.isNotEmpty() && probes.all { it.tcp == CandidateProbe.Tcp.dnsFailed }) {
            return make(
                ConnectionDiagnosis.Cause.dnsFailed,
                localized(R.string.server_doctor_dns_headline, primaryHost),
                localized(R.string.server_doctor_dns_explanation, primaryHost),
                localized(R.string.server_doctor_dns_advice),
                action = ConnectionDiagnosis.Action.editServer,
            )
        }
        probes.firstOrNull { it.tcp == CandidateProbe.Tcp.refused }?.let { refused ->
            return make(
                ConnectionDiagnosis.Cause.portNotListening,
                localized(R.string.server_doctor_refused_headline, refused.port),
                localized(R.string.server_doctor_refused_explanation, refused.host, refused.port),
                localized(R.string.server_doctor_running_advice),
                PAIR_REMOTE_COMMAND,
                retryOrScan,
            )
        }
        probes.firstOrNull { it.http == CandidateProbe.Http.ok }?.let { ok ->
            val explanation = ok.serverVersion?.let { localized(R.string.server_doctor_reachable_explanation_version, ok.endpoint, it) }
                ?: localized(R.string.server_doctor_reachable_explanation, ok.endpoint)
            return make(
                ConnectionDiagnosis.Cause.serverReachableNow,
                localized(R.string.server_doctor_reachable_headline),
                explanation,
                localized(if (isPairing) R.string.server_doctor_reachable_advice_pair else R.string.server_doctor_reachable_advice_retry),
                action = retryOrScan,
            )
        }
        // Without packets a firewall, a sleeping computer and a closed port look alike: offer the test.
        if (!isActiveTest) {
            return make(
                ConnectionDiagnosis.Cause.unreachableNeedsTest,
                localized(R.string.server_doctor_unreachable_headline, primaryHost),
                input.errorMessage,
                localized(R.string.server_doctor_needs_test_advice),
                action = ConnectionDiagnosis.Action.runActiveTest,
            )
        }
        probes.firstOrNull { it.tcp == CandidateProbe.Tcp.timedOut || it.tcp == CandidateProbe.Tcp.unreachable }?.let { blocked ->
            val isLAN = blocked.route == ConnectionRoute.LocalNetwork
            val headline = when {
                isLAN && blocked.tcp == CandidateProbe.Tcp.unreachable -> localized(R.string.server_doctor_lan_unreachable_headline)
                isLAN -> localized(R.string.server_doctor_firewall_headline, blocked.port)
                else -> localized(R.string.server_doctor_timed_out_headline, blocked.port)
            }
            val explanation = if (isLAN) {
                localized(R.string.server_doctor_firewall_explanation, blocked.host, blocked.port)
            } else {
                localized(R.string.server_doctor_timed_out_explanation, blocked.host, blocked.port)
            }
            return make(
                ConnectionDiagnosis.Cause.firewallOrAsleep,
                headline,
                explanation,
                localized(if (isLAN) R.string.server_doctor_firewall_advice else R.string.server_doctor_timed_out_advice),
                PAIR_REMOTE_COMMAND,
                ConnectionDiagnosis.Action.retry,
            )
        }
        return make(
            ConnectionDiagnosis.Cause.unknown,
            localized(R.string.server_doctor_unreachable_headline, primaryHost),
            input.errorMessage,
            localized(R.string.server_doctor_running_advice),
            PAIR_REMOTE_COMMAND,
            ConnectionDiagnosis.Action.retry,
        )
    }

    private fun buildChecks(
        cause: ConnectionDiagnosis.Cause,
        device: DeviceNetworkStatus,
        probe: CandidateProbe?,
        isPairing: Boolean,
        priorStatuses: Set<Int>,
    ): List<ConnectionDiagnosis.Check> {
        val pass = ConnectionDiagnosis.CheckStatus.pass
        val warn = ConnectionDiagnosis.CheckStatus.warn
        val fail = ConnectionDiagnosis.CheckStatus.fail
        val checks = mutableListOf(
            ConnectionDiagnosis.Check(localized(R.string.server_doctor_check_network), device.summary, if (device.isOffline) fail else pass),
        )
        if (probe == null) return checks

        val dns = localized(R.string.server_doctor_check_dns)
        if (probe.isIPAddress) {
            checks += ConnectionDiagnosis.Check(localized(R.string.server_doctor_check_address), "${probe.host} · ${probe.route.title}", pass)
        } else if (probe.hasTailnetDNSMismatch) {
            checks += ConnectionDiagnosis.Check(dns, localized(R.string.server_doctor_check_dns_outside_tailscale, probe.dnsAddresses.joinToString(", ")), fail)
        } else if (probe.tcp == CandidateProbe.Tcp.dnsFailed) {
            checks += ConnectionDiagnosis.Check(dns, localized(R.string.server_doctor_check_dns_failed, probe.host), fail)
        } else {
            probe.dnsAddresses.firstOrNull()?.let { checks += ConnectionDiagnosis.Check(dns, it, pass) }
        }

        val port = localized(R.string.server_doctor_check_port, probe.port)
        val networkMismatch = when (cause) {
            ConnectionDiagnosis.Cause.cellularVsLAN -> localized(R.string.server_doctor_check_port_mobile_data)
            ConnectionDiagnosis.Cause.differentWiFiSubnet -> localized(R.string.server_doctor_check_port_subnet)
            ConnectionDiagnosis.Cause.tailscaleInactive -> localized(R.string.server_doctor_check_port_tailscale_off)
            else -> null
        }
        when (probe.tcp) {
            CandidateProbe.Tcp.notTested -> networkMismatch?.let { checks += ConnectionDiagnosis.Check(port, it, fail) }
            CandidateProbe.Tcp.connected -> {
                val detail = probe.tcpMilliseconds?.let { localized(R.string.server_doctor_check_port_connected_ms, it) }
                    ?: localized(R.string.server_doctor_check_port_connected)
                checks += ConnectionDiagnosis.Check(port, detail, pass)
            }
            CandidateProbe.Tcp.refused -> checks += ConnectionDiagnosis.Check(port, localized(R.string.server_doctor_check_port_refused), fail)
            CandidateProbe.Tcp.timedOut -> {
                val detail = if (cause == ConnectionDiagnosis.Cause.tailscaleInactive) null else networkMismatch
                checks += ConnectionDiagnosis.Check(port, detail ?: localized(R.string.server_doctor_check_port_no_response), fail)
            }
            CandidateProbe.Tcp.dnsFailed -> checks += ConnectionDiagnosis.Check(port, localized(R.string.server_doctor_check_port_skipped), warn)
            CandidateProbe.Tcp.unreachable, CandidateProbe.Tcp.failed ->
                checks += ConnectionDiagnosis.Check(port, localized(R.string.server_doctor_check_port_unreachable), fail)
        }

        val server = localized(R.string.server_doctor_check_server)
        when (probe.http) {
            null -> Unit
            CandidateProbe.Http.ok -> {
                val expired = 401 in priorStatuses
                val detail = when {
                    expired -> localized(R.string.server_doctor_check_server_expired)
                    probe.serverVersion != null -> localized(R.string.server_doctor_check_server_version, probe.serverVersion)
                    else -> localized(R.string.server_doctor_check_server_answered)
                }
                checks += ConnectionDiagnosis.Check(server, detail, if (expired) warn else pass)
            }
            CandidateProbe.Http.authRequired -> {
                val status = probe.httpStatus ?: 401
                checks += if (isPairing) {
                    ConnectionDiagnosis.Check(server, localized(R.string.server_doctor_check_server_pairing_used, status), warn)
                } else {
                    ConnectionDiagnosis.Check(server, localized(R.string.server_doctor_check_server_auth, status), fail)
                }
            }
            CandidateProbe.Http.notFound -> checks += ConnectionDiagnosis.Check(server, localized(R.string.server_doctor_check_server_not_found), fail)
            CandidateProbe.Http.redirected -> checks += ConnectionDiagnosis.Check(
                server,
                localized(R.string.server_doctor_check_server_redirected, probe.redirectHost ?: localized(R.string.server_doctor_redirect_another_page)),
                fail,
            )
            CandidateProbe.Http.tlsError -> checks += ConnectionDiagnosis.Check(server, localized(R.string.server_doctor_check_server_tls), fail)
            CandidateProbe.Http.httpError, CandidateProbe.Http.networkError -> {
                val detail = probe.httpStatus?.let { "HTTP $it" } ?: localized(R.string.server_doctor_check_server_no_response)
                checks += ConnectionDiagnosis.Check(server, detail, fail)
            }
        }
        return checks
    }
}