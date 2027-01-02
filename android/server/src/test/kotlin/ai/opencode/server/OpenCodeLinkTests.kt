package ai.opencode.server

import ai.opencode.core.dependencies.withDependenciesSuspending
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.p2p.P2pClient
import ai.opencode.server.p2p.P2pError
import ai.opencode.server.p2p.PairStatus
import ai.opencode.server.testing.WireFixture.Reply
import ai.opencode.server.testing.WireFixture
import kotlinx.coroutines.test.runTest
import okhttp3.Request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import kotlin.time.Duration.Companion.seconds

class OpenCodeLinkTests {
    @get:Rule val isolation = TestIsolationRule()

    private val token = "ABEiM0RVZneImaq7zN3u_w"
    private val pub = "a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0"

    @Test
    fun pairingLinkDecodesNewFormatsCaseSensitively() {
        val inputs = listOf(
            token,
            "https://opencode.ai/link#$token",
            "https://opencode.ai/link/#$token",
            "https://opencode.ai/pair#$token",
            "opencode://link#$token",
            "opencode-ios://link#$token",
            "opencode://pair#$token",
            "opencode-ios://pair#$token",
            """{"code":"$token"}""",
            """{"code":"$token","urls":[]}""",
        )
        for (input in inputs) {
            val link = OpenCodePairingLink.decode(input)
            assertNotNull(input, link)
            assertEquals(input, token, link!!.code)
            assertTrue(input, link.isPairToken)
            assertFalse(input, link.hasHTTPOrigins)
            assertFalse(input, link.isLoopback)
            assertEquals("opencode://link#$token", link.deepLinkURL)
            assertTrue(link.replacedServers(emptyList()).isEmpty())
        }

        val named = OpenCodePairingLink.decode("""{"code":"$token","name":"Studio"}""")
        assertEquals("Studio", named?.name)

        // Non-canonical trailing bits and non-22-char bare codes are rejected.
        assertNull(OpenCodePairingLink.decode("ABEiM0RVZneImaq7zN3u_B"))
        assertNull(OpenCodePairingLink.decode("""{"code":"short","urls":[]}"""))
        assertNull(OpenCodePairingLink.decode("opencode://link#short"))
        assertTrue(OpenCodePairingLink.isPairPage("https://opencode.ai/link#bad"))
        assertTrue(OpenCodePairingLink.isPairingScheme("opencode://link#bad"))
    }

    @Test
    fun serverPreservesPersistenceIdAndHandlesP2pEndpoints() {
        val http = OpenCodeServer(
            url = "http://192.168.1.5:4096",
            username = "opencode",
            password = "ocdev_secret_token",
            alternateURLs = listOf("https://box.tail1234.ts.net"),
            headers = listOf(OpenCodeServer.Header("X-Custom", "1")),
        )
        val upgraded = http.copy(
            p2pServerPub = pub,
            p2pRelays = listOf("wss://p2p.anoma.ly/ws"),
            p2pDeviceID = "dev_1",
        )
        val atP2p = upgraded.at("p2p://$pub")

        assertEquals(http.persistenceID, upgraded.persistenceID)
        assertEquals(http.persistenceID, atP2p.persistenceID)
        assertEquals("p2p://$pub", upgraded.candidateURLs.first())
        assertTrue("http://192.168.1.5:4096" in atP2p.alternateURLs)
        assertFalse(atP2p.isP2POnly)
        assertTrue(atP2p.isSecure)
        assertTrue(http.usesPairingToken)
        assertEquals(ConnectionRoute.Link, ConnectionRoute.of("p2p://$pub"))
        assertTrue(TransportSecurity.allowsInsecureHTTP("$pub.p2p"))
        assertFalse(TransportSecurity.allowsInsecureHTTP("nothex.p2p"))

        val vhost = "${pub.substring(0, 32)}.${pub.substring(32)}.p2p"
        assertTrue(TransportSecurity.allowsInsecureHTTP(vhost))
        val endpoint = atP2p.endpoint("/api/info", listOf("a" to "1"))
        assertEquals("http://$vhost/api/info?a=1", endpoint.toString())

        val p2pReq = atP2p.authorize(Request.Builder().url(endpoint!!)).build()
        assertEquals("1", p2pReq.header("X-Custom"))
        assertNull(p2pReq.header("Authorization"))

        val httpReq = http.authorize(Request.Builder().url(http.endpoint("/api/info")!!)).build()
        assertNotNull(httpReq.header("Authorization"))

        val p2pOnly = OpenCodeServer(url = "p2p://$pub", username = "opencode", password = "", p2pServerPub = pub)
        assertTrue(p2pOnly.isP2POnly)
        assertEquals("opencode|p2p://$pub", p2pOnly.persistenceID)
        assertEquals("OpenCode Server", p2pOnly.displayName)
        assertEquals("OpenCode Server", p2pOnly.friendlyName)
        assertEquals("OpenCode Link", p2pOnly.host)
        assertTrue(p2pOnly.matchesOrigin("http://$pub.p2p/api/event"))
        assertTrue(p2pOnly.supersedes(upgraded))

        val direct = upgraded.copy(directHTTP = true)
        assertNull(direct.p2pURL)
        assertEquals("http://192.168.1.5:4096", direct.candidateURLs.first())
    }

    @Test
    fun legacyHttpFallbackMatrix() = runTest {
        val fallbackErrors = listOf(
            P2pError.NotFound,
            P2pError.RelayUnavailable("down"),
            P2pError.LibraryUnavailable(),
        )
        for (err in fallbackErrors) {
            assertTrue(err.toString(), err.allowsHttpFallback)
            val fixture = WireFixture { req ->
                when (req.route) {
                    "GET /auth/connect/$token" -> Reply.Json(200, """{"token":"ocdev_fallback"}""")
                    "GET /api/info" -> Reply.Json(200, """{"version":"2.0.0","pid":1}""")
                    else -> Reply.status(404)
                }
            }
            try {
                val link = OpenCodePairingLink(origin = fixture.server.url, code = token)
                val server = withDependenciesSuspending({
                    this[P2pClient] = P2pClient(isAvailable = { true }, pair = { _, _, _ -> throw err })
                }) {
                    OpenCodeClient.liveValue.redeemPairing(link)
                }
                assertEquals("ocdev_fallback", server.password)
                assertEquals(1, fixture.requests.count { it.path == "/auth/connect/$token" })
            } finally {
                fixture.close()
            }
        }

        val noFallbackErrors = listOf(
            P2pError.CodeUnavailable(PairStatus.Used) to 401,
            P2pError.CodeUnavailable(PairStatus.Closed) to 401,
            P2pError.Signal("invalid_signature", "bad sig") to null,
            P2pError.Signal("invalid_format", "bad hex") to null,
            P2pError.PairFailed("bad mac") to null,
        )
        for ((err, expectedStatus) in noFallbackErrors) {
            assertFalse(err.toString(), err.allowsHttpFallback)
            val fixture = WireFixture { Reply.Json(200, """{"token":"should_not_be_called"}""") }
            try {
                val link = OpenCodePairingLink(origin = fixture.server.url, code = token)
                try {
                    withDependenciesSuspending({
                        this[P2pClient] = P2pClient(isAvailable = { true }, pair = { _, _, _ -> throw err })
                    }) {
                        OpenCodeClient.liveValue.redeemPairing(link)
                    }
                    fail("Expected failure for $err")
                } catch (e: OpenCodeClientError) {
                    assertEquals(err.toString(), expectedStatus, e.statusCode)
                }
                assertEquals(0, fixture.requests.size)
            } finally {
                fixture.close()
            }
        }
    }

    @Test
    fun serverInfoReadsExperimentalDevicesAndRegisterDeviceKeyUsesSelfKeyRoute() = runTest {
        val clientPub = "cd".repeat(32)
        val modern = WireFixture { req ->
            when (req.route) {
                "GET /api/info" -> Reply.Json(
                    200,
                    """{"version":"2.1.0","pid":1,"experimental":{"devices":{"management":true,"p2pPairing":true,"relays":[" wss://p2p.anoma.ly/ws ",""]}}}""",
                )
                "PUT /api/experimental/device/self/key" -> Reply.Json(
                    200,
                    """{"data":{"id":"dev_7","serverPub":"$pub","relays":["wss://p2p.anoma.ly/ws"]}}""",
                )
                else -> Reply.status(404)
            }
        }
        try {
            val info = OpenCodeClient.liveValue.serverInfo(modern.server, 10.seconds)
            assertTrue(info.p2pPairing)
            assertEquals(listOf("wss://p2p.anoma.ly/ws"), info.relays)

            val registered = OpenCodeClient.liveValue.registerDeviceKey(modern.server, clientPub, "Pixel 9", "android")
            assertEquals(OpenCodeDeviceSelfKey("dev_7", pub, listOf("wss://p2p.anoma.ly/ws")), registered)

            val putReq = modern.requests.single { it.route == "PUT /api/experimental/device/self/key" }
            assertEquals("""{"key":"$clientPub","name":"Pixel 9","platform":"android"}""", putReq.bodyText)
        } finally {
            modern.close()
        }

        val legacy = WireFixture {
            Reply.Json(
                200,
                """{"version":"2.0.0","pid":1,"relays":["wss://old.example/ws"],"capabilities":{"devices":{"p2pPairing":true,"relays":["wss://old.example/ws"]}}}""",
            )
        }
        try {
            val info = OpenCodeClient.liveValue.serverInfo(legacy.server, 10.seconds)
            assertFalse(info.p2pPairing)
            assertTrue(info.relays.isEmpty())
        } finally {
            legacy.close()
        }
    }
}
