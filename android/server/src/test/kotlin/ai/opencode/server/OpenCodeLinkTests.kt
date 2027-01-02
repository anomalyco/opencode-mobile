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
        assertEquals(emptyList<String>(), named?.relays)

        val withRelays = OpenCodePairingLink.decode(
            """{"code":"$token","relays":["wss://r1.example/ws","ws://127.0.0.1:8080/ws","wss://r1.example/ws","","https://bad.example/ws","wss://user:pass@bad.example/ws","wss://@bad.example/ws","wss://bad.example/ws#frag","wss://bad.example/a b"," wss://bad.example/ws","wss://bad.example:0/ws","wss://"]}""",
        )
        assertEquals(listOf("wss://r1.example/ws", "ws://127.0.0.1:8080/ws"), withRelays?.relays)
        assertEquals(listOf("wss://r1.example/ws", "ws://127.0.0.1:8080/ws"), withRelays?.normalizedForRedemption?.relays)

        val withUrlsAndRelays = OpenCodePairingLink.decode(
            """{"code":"$token","urls":["http://127.0.0.1:4096","http://192.168.1.5:4096"],"relays":["wss://r1.example/ws"]}""",
        )
        assertEquals("http://192.168.1.5:4096", withUrlsAndRelays?.normalizedForRedemption?.origin)
        assertEquals(listOf("wss://r1.example/ws"), withUrlsAndRelays?.normalizedForRedemption?.relays)

        val copiedPayload = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(
            """{"code":"$token","urls":["http://192.168.1.5:4096"],"relays":["wss://r1.example/ws","ws://127.0.0.1:8080/ws"]}""".toByteArray(),
        )
        val copied = OpenCodePairingLink.decodeCopied("Pair here: https://opencode.ai/pair#$copiedPayload")
        assertEquals(listOf("wss://r1.example/ws", "ws://127.0.0.1:8080/ws"), copied?.relays)
        assertEquals(listOf("wss://r1.example/ws", "ws://127.0.0.1:8080/ws"), copied?.normalizedForRedemption?.relays)

        val many = (1..20).joinToString(",") { "\"wss://r$it.example/ws\"" }
        val capped = OpenCodePairingLink.decode("""{"code":"$token","relays":[$many]}""")
        assertEquals(16, capped?.relays?.size)
        assertEquals("wss://r16.example/ws", capped?.relays?.last())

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
            p2pPeerId = pub,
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

        val p2pOnly = OpenCodeServer(url = "p2p://$pub", username = "opencode", password = "", p2pPeerId = pub)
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
            P2pError.Signal("rate_limited", "slow down"),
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
        val peerId = "b7177536620cb23186140e250877c1a57645eb8db587595d3f9621c5a3c3c153"
        val modern = WireFixture { req ->
            when (req.route) {
                "GET /api/info" -> Reply.Json(
                    200,
                    """{"version":"2.1.0","pid":1,"experimental":{"devices":{"management":true,"p2pPairing":true,"relays":[" wss://p2p.anoma.ly/ws ",""]}}}""",
                )
                "PUT /api/experimental/device/self/key" -> Reply.Json(
                    200,
                    """{"data":{"id":"dev_7","serverPub":"$pub","serverPeerId":"$peerId","relays":["wss://p2p.anoma.ly/ws"]}}""",
                )
                else -> Reply.status(404)
            }
        }
        try {
            val info = OpenCodeClient.liveValue.serverInfo(modern.server, 10.seconds)
            assertTrue(info.p2pPairing)
            assertEquals(listOf("wss://p2p.anoma.ly/ws"), info.relays)

            val registered = OpenCodeClient.liveValue.registerDeviceKey(modern.server, clientPub, "Pixel 9", "android")
            assertEquals(OpenCodeDeviceSelfKey("dev_7", pub, peerId, listOf("wss://p2p.anoma.ly/ws")), registered)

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

    @Test
    fun poolRejectsUnregisteredPeers() {
        val pool = ai.opencode.server.p2p.P2pPool()
        val seed = ByteArray(32) { 0x11 }
        val peerPub = ai.opencode.server.p2p.P2pCrypto.hexDecodeExact(pub, 32)
        assertNull(pool.relaysFor(pub))
        try {
            pool.openHttpStream(peerPub, listOf("wss://p2p.anoma.ly/ws"), seed, 1.seconds)
            fail("Expected unregistered peer to be rejected")
        } catch (e: P2pError.ConnectFailed) {
            assertTrue(e.message.orEmpty().contains("unregistered"))
        }
        pool.registerRelays(pub, emptyList())
        assertEquals(listOf(ai.opencode.server.p2p.DEFAULT_RELAY_URL), pool.relaysFor(pub))
    }

    @Test
    fun revokedAndPolicyDeniedMapTo401() {
        for (reason in listOf(
            ai.opencode.server.p2p.CloseReason.Revoked,
            ai.opencode.server.p2p.CloseReason.PolicyDenied,
            ai.opencode.server.p2p.CloseReason.IdentityMismatch,
        )) {
            val io = P2pError.Closed(reason, retryable = false).toIOException()
            assertTrue(reason.name, io is ai.opencode.server.p2p.P2pAuthRejectedException)
            val mapped = ai.opencode.server.live.transportError(io, null)
            assertEquals(reason.name, 401, mapped.statusCode)
        }
        val transient = P2pError.Closed(ai.opencode.server.p2p.CloseReason.IdleTimeout, retryable = true).toIOException()
        assertNull(ai.opencode.server.live.transportError(transient, null).statusCode)
    }

    @Test
    fun serverInfoIdentifiesIgnoresP2pCandidateForPasswordlessLan() {
        val lanUpgraded = OpenCodeServer(
            url = "http://192.168.1.20:4096",
            username = "opencode",
            password = "",
            p2pPeerId = pub,
            p2pRelays = listOf("wss://p2p.anoma.ly/ws"),
        )
        val info = ai.opencode.server.live.ServerInfoPayload(
            version = "2.1.0",
            pid = 1,
            urls = listOf("http://192.168.1.20:4096"),
        )
        assertTrue(info.identifies(lanUpgraded))
    }

    @Test
    fun repairingOverP2pPreservesHttpFallbackAndPersistenceId() {
        val upgraded = OpenCodeServer(
            url = "http://192.168.1.20:4096",
            username = "opencode",
            password = "secret",
            name = "Home Box",
            p2pPeerId = pub,
            p2pRelays = listOf("wss://old.example/ws"),
            p2pDeviceID = "dev_old",
        )
        val repaired = OpenCodeServer(
            url = "p2p://$pub",
            username = "opencode",
            password = "",
            p2pPeerId = pub,
            p2pRelays = listOf("wss://new.example/ws"),
            p2pDeviceID = "dev_new",
        ).keepingLocalSettings(listOf(upgraded))

        assertEquals(upgraded.persistenceID, repaired.persistenceID)
        assertEquals("Home Box", repaired.name)
        assertEquals("secret", repaired.password)
        assertEquals("dev_new", repaired.p2pDeviceID)
        assertEquals(listOf("wss://new.example/ws"), repaired.p2pRelays)
        assertEquals(listOf("http://192.168.1.20:4096"), repaired.alternateURLs)
    }

    @Test
    fun repairingOverHttpClearsOldP2pIdentity() {
        val upgraded = OpenCodeServer(
            url = "http://192.168.1.20:4096",
            username = "opencode",
            password = "old_secret",
            name = "Home Box",
            p2pPeerId = pub,
            p2pRelays = listOf("wss://old.example/ws"),
            p2pDeviceID = "dev_revoked",
        )
        val repaired = OpenCodeServer(
            url = "http://192.168.1.20:4096",
            username = "opencode",
            password = "ocdev_new_token",
        ).keepingLocalSettings(listOf(upgraded))

        assertEquals(upgraded.persistenceID, repaired.persistenceID)
        assertEquals("Home Box", repaired.name)
        assertEquals("ocdev_new_token", repaired.password)
        assertNull(repaired.p2pPeerId)
        assertEquals(emptyList<String>(), repaired.p2pRelays)
        assertNull(repaired.p2pDeviceID)
    }

    @Test
    fun streamThrowsAuthRejectedOnRevocation() {
        for (reason in listOf(
            ai.opencode.server.p2p.CloseReason.Revoked,
            ai.opencode.server.p2p.CloseReason.PolicyDenied,
            ai.opencode.server.p2p.CloseReason.IdentityMismatch,
        )) {
            val shared = ai.opencode.server.p2p.StreamShared()
            val stream = ai.opencode.server.p2p.P2pStream(1L, 0, shared) {}
            shared.markConnClosed(reason, retryable = false)
            try {
                stream.inputStream.read(ByteArray(16))
                fail("Expected P2pAuthRejectedException for $reason")
            } catch (e: java.io.IOException) {
                assertTrue(reason.name, e is ai.opencode.server.p2p.P2pAuthRejectedException)
                assertEquals(UrlErrorCode.USER_AUTHENTICATION_REQUIRED, UrlErrorCode.fromThrowable(e))
            }
        }
    }

    @Test
    fun upgradeBackoffRecordCancelledPreservesBackoff() {
        var now = 1_000L
        val backoff = ai.opencode.server.p2p.UpgradeBackoff { now }
        backoff.recordFailure("s1")
        assertFalse(backoff.shouldAttempt("s1"))
        backoff.recordInFlight("s1")
        backoff.recordCancelled("s1")
        // Still backed off (5 minutes), not wiped.
        assertFalse(backoff.shouldAttempt("s1"))
        now += 5 * 60 * 1000L
        assertTrue(backoff.shouldAttempt("s1"))
    }

    @Test
    fun streamReturnsEofBeforeSubsequentConnCloseError() {
        val shared = ai.opencode.server.p2p.StreamShared()
        val stream = ai.opencode.server.p2p.P2pStream(1L, 0, shared) {}
        shared.markRemoteEof()
        shared.markConnClosed(ai.opencode.server.p2p.CloseReason.RemoteClose, retryable = false)
        assertNull(stream.readFrame(1.seconds))
        assertEquals(-1, stream.inputStream.read(ByteArray(16)))
    }

    @Test
    fun redeemPairingKeepsEnrolledServerWhenInitialInfoProbeFails() = runTest {
        val link = OpenCodePairingLink(origin = "", code = token, name = "Studio", relays = listOf("wss://custom.example/ws"))
        var passedRelays: List<String>? = null
        val peerId = "b7177536620cb23186140e250877c1a57645eb8db587595d3f9621c5a3c3c153"
        val enrolled = ai.opencode.server.p2p.EnrolledServer(
            serverPeerId = ai.opencode.server.p2p.P2pCrypto.hexDecodeExact(peerId, 32),
            serverPeerIdHex = peerId,
            serverPub = ai.opencode.server.p2p.P2pCrypto.hexDecodeExact(pub, 32),
            serverPubHex = pub,
            deviceID = "dev_99",
            assignedName = "Pixel",
            relayURLs = listOf("wss://p2p.anoma.ly/ws"),
            serverName = "studio-box",
            ext = null,
        )
        val failingClient = okhttp3.OkHttpClient.Builder()
            .addInterceptor { throw java.io.IOException("probe failed") }
            .build()
        val server = withDependenciesSuspending({
            this[OpenCodeTransport] = OpenCodeTransport(failingClient, failingClient, failingClient, failingClient)
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { _, relays, _ -> passedRelays = relays; enrolled },
                register = {},
            )
        }) {
            OpenCodeClient.liveValue.redeemPairing(link)
        }
        assertEquals("p2p://$peerId", server.url)
        assertEquals(peerId, server.p2pPeerId)
        assertEquals("dev_99", server.p2pDeviceID)
        assertEquals("studio-box", server.reportedHostname)
        assertEquals(listOf("wss://custom.example/ws"), passedRelays)
    }

    @Test
    fun serverLinkDoesNotFallBackToHttpWhenP2pRejectsAuth() = runTest {
        val httpURL = "http://192.168.1.20:4096"
        val p2pURL = "p2p://$pub"
        val server = OpenCodeServer(
            url = httpURL,
            username = "opencode",
            password = "secret",
            p2pPeerId = pub,
            p2pRelays = listOf("wss://p2p.anoma.ly/ws"),
        )

        val revokedError = ai.opencode.server.live.transportError(
            P2pError.Closed(ai.opencode.server.p2p.CloseReason.Revoked, retryable = false).toIOException(),
            null,
        )
        val policyDeniedError = ai.opencode.server.live.transportError(
            P2pError.Closed(ai.opencode.server.p2p.CloseReason.PolicyDenied, retryable = false).toIOException(),
            null,
        )
        val urlAuthError = OpenCodeClientError(
            message = "rejected",
            urlErrorCode = UrlErrorCode.USER_AUTHENTICATION_REQUIRED,
        )
        val causeError = OpenCodeClientError(
            message = "rejected",
            cause = P2pError.Closed(ai.opencode.server.p2p.CloseReason.IdentityMismatch, retryable = false).toIOException(),
        )

        withDependenciesSuspending({
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { _, _, _ -> error("unused") },
                register = {},
            )
        }) {
            for (authError in listOf(revokedError, policyDeniedError, urlAuthError, causeError)) {
                val probed = mutableListOf<String>()
                val store = ServerLinkStore(health = { candidate ->
                    probed += candidate.url
                    if (candidate.isP2PURL) throw authError
                })
                try {
                    store.probe(server)
                    fail("Expected auth rejection for $authError")
                } catch (e: OpenCodeClientError) {
                    assertEquals(authError.statusCode, e.statusCode)
                    assertEquals(authError.urlErrorCode, e.urlErrorCode)
                }
                assertEquals(listOf(p2pURL), probed)

                val routed = store.route(server)
                assertEquals(p2pURL, routed.url)
                assertFalse(httpURL in probed)
            }

            // Network/timeout errors still fall back to HTTP.
            val probed = mutableListOf<String>()
            val store = ServerLinkStore(health = { candidate ->
                probed += candidate.url
                if (candidate.isP2PURL) {
                    throw OpenCodeClientError.unreachable(ai.opencode.server.retry.TransportFailure.TimedOut)
                }
            })
            val winner = store.probe(server)
            assertEquals(httpURL, winner.url)
            assertEquals(listOf(p2pURL, httpURL), probed)
        }
    }
}
