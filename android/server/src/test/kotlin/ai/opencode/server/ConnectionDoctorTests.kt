package ai.opencode.server

import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.ConnectionDiagnosis.Action
import ai.opencode.server.ConnectionDiagnosis.Cause
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

/** Ported from iOS `ConnectionDoctorTests` (minus the iOS-only ATS and Local Network cases). */
class ConnectionDoctorTests {
    @get:Rule val isolation = TestIsolationRule()

    private val wifiDevice = DeviceNetworkStatus(
        isOffline = false, isWiFi = true, isCellular = false, hasTunnel = true,
        wifiIPv4 = "192.168.1.14", wifiPrefixLength = 24, tailnetIPv4 = "100.64.0.10",
    )
    private val cellularDevice = DeviceNetworkStatus(isOffline = false, isWiFi = false, isCellular = true, hasTunnel = false)
    private val offlineDevice = DeviceNetworkStatus(isOffline = true, isWiFi = false, isCellular = false, hasTunnel = false)

    private fun input(urls: List<String>, isPairing: Boolean = false, details: List<ConnectionFailureDetail> = emptyList(), server: OpenCodeServer? = null) =
        ConnectionDoctorInput(isPairing = isPairing, candidateURLs = urls, errorMessage = "Couldn’t connect.", priorDetails = details, server = server)

    private fun probe(
        endpoint: String,
        tcp: CandidateProbe.Tcp = CandidateProbe.Tcp.notTested,
        http: CandidateProbe.Http? = null,
        status: Int? = null,
        version: String? = null,
        redirectHost: String? = null,
        dnsAddresses: List<String>? = null,
        mismatch: Boolean = false,
    ): CandidateProbe {
        val base = ConnectionDoctorEngine.passiveProbe(endpoint, null)!!
        return base.copy(
            tcp = tcp, tcpMilliseconds = if (tcp == CandidateProbe.Tcp.connected) 12 else null,
            http = http, httpStatus = status, serverVersion = version, redirectHost = redirectHost,
            dnsAddresses = dnsAddresses ?: base.dnsAddresses, hasTailnetDNSMismatch = mismatch,
        )
    }

    private fun detail(endpoint: String, host: String, urlErrorCode: Int? = null, statusCode: Int? = null) =
        ConnectionFailureDetail(endpoint = endpoint, host = host, urlErrorCode = urlErrorCode, statusCode = statusCode, addresses = emptyList())

    private fun classify(input: ConnectionDoctorInput, device: DeviceNetworkStatus, probes: List<CandidateProbe>, active: Boolean = true) =
        ConnectionDoctorEngine.classify(input, device, probes, isActiveTest = active)

    @Test
    fun passiveClassifiesOfflineCellularSubnetLoopbackAndTailscaleWithoutPackets() {
        val lan = input(listOf("http://192.168.1.42:4096"), isPairing = true)
        assertEquals(Cause.deviceOffline, classify(lan, offlineDevice, ConnectionDoctorEngine.passiveProbes(lan), active = false).cause)

        val cellular = classify(lan, cellularDevice, ConnectionDoctorEngine.passiveProbes(lan), active = false)
        assertEquals(Cause.cellularVsLAN, cellular.cause)
        assertEquals(ConnectionDoctorEngine.PAIR_REMOTE_COMMAND, cellular.command)
        assertEquals("Not reachable over mobile data", cellular.checks.last { it.title == "Port 4096" }.detail)

        val otherSubnet = wifiDevice.copy(wifiIPv4 = "10.0.2.15")
        assertEquals(Cause.differentWiFiSubnet, classify(lan, otherSubnet, ConnectionDoctorEngine.passiveProbes(lan), active = false).cause)

        val loopback = input(listOf("http://127.0.0.1:4096"), isPairing = true)
        assertEquals(Cause.loopbackAddress, classify(loopback, wifiDevice, ConnectionDoctorEngine.passiveProbes(loopback), active = false).cause)

        val tailnet = input(listOf("https://mac.tail1234.ts.net"))
        assertEquals(Cause.tailscaleInactive, classify(tailnet, cellularDevice, ConnectionDoctorEngine.passiveProbes(tailnet), active = false).cause)
        val mismatch = probe("https://mac.tail1234.ts.net", dnsAddresses = listOf("34.117.59.81"), mismatch = true)
        assertEquals(Cause.tailscaleDNSMismatch, classify(tailnet, wifiDevice, listOf(mismatch)).cause)
    }

    @Test
    fun passiveInvitesOptInActiveTestWhenSameSubnetTimedOut() {
        val url = "http://192.168.1.42:4096"
        val lan = input(listOf(url), details = listOf(detail(url, "192.168.1.42", urlErrorCode = UrlErrorCode.TIMED_OUT)))
        val diagnosis = classify(lan, wifiDevice, ConnectionDoctorEngine.passiveProbes(lan), active = false)
        assertEquals(Cause.unreachableNeedsTest, diagnosis.cause)
        assertEquals(Action.runActiveTest, diagnosis.action)
    }

    @Test
    fun activeProbesClassifyLocalNetworkRefusedFirewallRedirectTLSAndRecovery() {
        val url = "http://192.168.1.42:4096"
        val lan = input(listOf(url))
        assertEquals(Cause.portNotListening, classify(lan, wifiDevice, listOf(probe(url, CandidateProbe.Tcp.refused))).cause)
        assertEquals(Cause.firewallOrAsleep, classify(lan, wifiDevice, listOf(probe(url, CandidateProbe.Tcp.timedOut))).cause)

        val redirect = classify(lan, wifiDevice, listOf(probe(url, CandidateProbe.Tcp.connected, CandidateProbe.Http.redirected, 302, redirectHost = "login.hotel.example")))
        assertEquals(Cause.proxyOrCaptivePortal, redirect.cause)
        assertTrue(redirect.explanation, redirect.explanation.contains("login.hotel.example"))

        val https = "https://box.example:4096"
        val tls = classify(input(listOf(https)), wifiDevice, listOf(probe(https, CandidateProbe.Tcp.connected, CandidateProbe.Http.tlsError)))
        assertEquals(Cause.tlsUntrusted, tls.cause)

        val ok = classify(lan, wifiDevice, listOf(probe(url, CandidateProbe.Tcp.connected, CandidateProbe.Http.ok, 200, version = "1.2.3")))
        assertEquals(Cause.serverReachableNow, ok.cause)
        assertEquals(Action.retry, ok.action)
        assertEquals("OpenCode v1.2.3", ok.checks.last().detail)
    }

    @Test
    fun classifiesExpiredPairingCodeOutdatedServerAuthAndDNS() {
        val url = "http://192.168.1.42:4096"
        val expired = input(listOf(url), isPairing = true, details = listOf(detail(url, "192.168.1.42", statusCode = 401)))
        val pairing = classify(expired, wifiDevice, listOf(probe(url, CandidateProbe.Tcp.connected, CandidateProbe.Http.authRequired, 401)))
        assertEquals(Cause.pairingCodeExpired, pairing.cause)
        assertEquals(Action.scanNewQR, pairing.action)

        val outdated = input(listOf(url), isPairing = true, details = listOf(detail(url, "192.168.1.42", statusCode = 404)))
        assertEquals(Cause.serverOutdated, classify(outdated, wifiDevice, ConnectionDoctorEngine.passiveProbes(outdated), active = false).cause)

        val server = OpenCodeServer(url = url, username = "opencode", password = "secret")
        val auth = classify(input(listOf(url), server = server), wifiDevice, listOf(probe(url, CandidateProbe.Tcp.connected, CandidateProbe.Http.authRequired, 401)))
        assertEquals(Cause.authRejected, auth.cause)
        assertEquals(Action.editServer, auth.action)

        val name = "https://studio.example.com"
        val dns = classify(input(listOf(name)), wifiDevice, listOf(probe(name, CandidateProbe.Tcp.dnsFailed, dnsAddresses = emptyList())))
        assertEquals(Cause.dnsFailed, dns.cause)
    }

    @Test
    fun duplicateNormalizedEndpointsNeverCrash() {
        val doubled = input(listOf("http://192.168.1.42:4096", "HTTP://192.168.1.42:4096 ", "192.168.1.42:4096", "not a url ::"))
        val probes = ConnectionDoctorEngine.passiveProbes(doubled)
        assertEquals(1, probes.size)
        classify(doubled, wifiDevice, probes, active = false)
    }

    @Test
    fun httpProbeUsesServerAuthorizeAnd503NeverMisclassifiesAsAuthRejected() {
        val url = "http://192.168.1.42:4096"
        val server = OpenCodeServer(
            url = url, username = "opencode", password = "secret",
            headers = listOf(OpenCodeServer.Header("X-Proxy", "token")),
        )
        val request = ConnectionDoctorEngine.httpProbeRequest(url, server)!!
        assertEquals("$url/api/info", request.url.toString())
        assertEquals(server.basicAuthorization, request.header("Authorization"))
        assertEquals("token", request.header("X-Proxy"))

        val answer = ConnectionDoctorEngine.httpAnswer(503, null, "")
        val diagnosis = classify(input(listOf(url), server = server), wifiDevice, listOf(probe(url, CandidateProbe.Tcp.connected, answer.state, answer.status)))
        assertEquals(Cause.serverError, diagnosis.cause)
        assertEquals("Server Returned HTTP 503", diagnosis.headline)

        val unreachable = classify(input(listOf(url)), wifiDevice, listOf(probe(url, CandidateProbe.Tcp.unreachable)))
        assertEquals(Cause.firewallOrAsleep, unreachable.cause)
        assertEquals(Action.retry, unreachable.action)
    }

    @Test
    fun okAnswerReadsTheServerVersion() {
        assertEquals("1.4.0", ConnectionDoctorEngine.httpAnswer(200, null, """{"version":"1.4.0"}""").version)
        assertNull(ConnectionDoctorEngine.httpAnswer(200, null, "not json").version)
        assertEquals("login.example", ConnectionDoctorEngine.httpAnswer(302, "https://login.example/x", "").redirectHost)
    }

    @Test
    fun subnetCompareUsesThePrefixLength() {
        assertEquals(true, wifiDevice.isOnSameWiFiSubnet("192.168.1.42"))
        assertEquals(false, wifiDevice.isOnSameWiFiSubnet("192.168.2.42"))
        assertNull(cellularDevice.isOnSameWiFiSubnet("192.168.1.42"))
    }
}